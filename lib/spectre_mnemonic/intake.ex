defmodule SpectreMnemonic.Intake do
  @moduledoc """
  Unified intake pipeline behind `SpectreMnemonic.remember/2`.

  Intake accepts already-parsed information, keeps JSON-looking strings as text,
  creates active memory moments, and wires those moments into a graph.

  The pipeline is active-first:

    1. Normalize the caller input into `%SpectreMnemonic.Intake.Memory{}`.
    2. Attach recent stream/task context so plugs can route or enrich memory.
    3. Run configured plugs.
    4. Record a root moment, chunks, summaries, categories, extracted facts, and
       graph associations.
    5. Return a `%SpectreMnemonic.Intake.Packet{}` describing all created data.

  The module keeps external input handling at the boundary. Downstream code sees
  internal structs and metadata rather than arbitrary webhook, JSON, or tool
  payload shapes.
  """

  require Logger

  alias SpectreMnemonic.Active.BatchVisibility
  alias SpectreMnemonic.Active.Focus
  alias SpectreMnemonic.Embedding.Vector
  alias SpectreMnemonic.Engine.Limits
  alias SpectreMnemonic.Engine.PartitionExecutor
  alias SpectreMnemonic.Graph.Resolver
  alias SpectreMnemonic.Identity
  alias SpectreMnemonic.Intake.Extraction
  alias SpectreMnemonic.Intake.Memory
  alias SpectreMnemonic.Intake.Packet
  alias SpectreMnemonic.Intake.PlugPipeline
  alias SpectreMnemonic.Memory.Association
  alias SpectreMnemonic.Memory.Moment
  alias SpectreMnemonic.Memory.Scope
  alias SpectreMnemonic.Memory.Secret
  alias SpectreMnemonic.Memory.Signal
  alias SpectreMnemonic.Memory.Temporal
  alias SpectreMnemonic.Persistence.Manager
  alias SpectreMnemonic.Recall.Lexical
  alias SpectreMnemonic.Redaction
  alias SpectreMnemonic.Result

  @default_chunk_words 180
  @default_overlap_words 40
  @default_summary_words 36
  @default_similarity_threshold 0.18
  @default_cross_memory_similarity_threshold 0.24
  @default_max_related_edges 40
  @default_max_cross_memory_edges 20
  @default_max_extracted_nodes 64

  @input_kind_by_string %{
    "chat" => :chat,
    "code" => :code,
    "event" => :event,
    "note" => :note,
    "prompt" => :prompt,
    "structured_event" => :structured_event,
    "task" => :task,
    "text" => :text
  }

  @type envelope :: Memory.t()

  @doc """
  Runs unified active-first memory intake.

  `remember/2` is the richer ingestion path. It is best for documents, task
  descriptions, chat transcripts, structured maps, and any input where summaries,
  categories, or entity timeline extraction are useful.

  Options worth knowing:

    * `:kind` - overrides inferred input kind.
    * `:task_id` - associates all root memory with a task.
    * `:stream` - groups memory with an activity lane.
    * `:persist?` - immediately writes created moments through persistence.
    * `:embedding` or `:vector` - attaches a caller-computed embedding to the
      root moment.
    * `:extract_entities?` - enables or disables extraction.
    * `:mission` - stores mission metadata; add
      `SpectreMnemonic.Intake.MissionPolicy` as a plug to make it affect
      retention.
    * `:plugs` - per-call plug modules or `{module, opts}` tuples.

  ## Examples

      iex> SpectreMnemonic.Intake.remember("The API token expires on Monday")
      {:ok, %SpectreMnemonic.Intake.Packet{}}

      iex> SpectreMnemonic.Intake.remember(
      ...>   %{title: "Onboarding", text: "Always ask for timezone before scheduling."},
      ...>   stream: :support,
      ...>   tags: [:process]
      ...> )
      {:ok, %SpectreMnemonic.Intake.Packet{}}
  """
  @spec remember(term(), keyword()) :: {:ok, Packet.t()} | {:error, term()}
  def remember(input, opts \\ []) do
    with :ok <- validate_remember_options(opts),
         :ok <- Limits.validate_input(input, opts),
         {:ok, opts} <- Identity.put_namespace(opts),
         opts <- put_operation_identity(opts),
         {:ok, memory} <- normalize(input, opts),
         memory <- attach_recent_moments(memory, opts),
         {:ok, memory} <- run_plugs(memory, opts) do
      PartitionExecutor.trans(
        PartitionExecutor.key(opts),
        fn -> dispatch_batch(memory, opts) end,
        opts
      )
    else
      {:halt, %Memory{} = memory} ->
        opts = put_operation_identity(opts)

        PartitionExecutor.trans(
          PartitionExecutor.key(opts),
          fn -> dispatch_batch(memory, opts) end,
          opts
        )

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec dispatch_batch(Memory.t(), keyword()) :: {:ok, Packet.t()} | {:error, term()}
  defp dispatch_batch(memory, opts) do
    opts = batch_options(memory, opts)

    BatchVisibility.with_batch(Keyword.fetch!(opts, :batch_id), fn ->
      with :ok <- begin_batch(opts),
           {:ok, packet} <- dispatch_memory(memory, opts),
           :ok <- commit_batch(opts),
           :ok <- BatchVisibility.publish(opts) do
        enforce_bounds(packet, opts)
        {:ok, packet}
      end
    end)
  end

  defp enforce_bounds(%Packet{root: root}, opts) when not is_nil(root),
    do: Focus.enforce_hot_bounds(root, opts)

  defp enforce_bounds(_packet, _opts), do: :ok

  @spec batch_options(Memory.t(), keyword()) :: keyword()
  defp batch_options(%Memory{result: nil, secret?: true}, opts),
    do: Keyword.put_new(opts, :persist?, true)

  defp batch_options(_memory, opts), do: opts

  @spec put_operation_identity(keyword()) :: keyword()
  defp put_operation_identity(opts) do
    operation_id =
      case Keyword.get(opts, :operation_id) do
        value when is_binary(value) and value != "" -> value
        _missing -> Identity.uuid7()
      end

    batch_id = Keyword.get(opts, :batch_id) || batch_id(operation_id)

    opts
    |> Keyword.put(:operation_id, operation_id)
    |> Keyword.put(:batch_id, batch_id)
  end

  @spec batch_id(binary()) :: binary()
  defp batch_id(operation_id) do
    digest = :crypto.hash(:sha256, operation_id)
    "batch_" <> Base.url_encode64(digest, padding: false)
  end

  @spec begin_batch(keyword()) :: :ok | {:error, term()}
  defp begin_batch(opts), do: write_batch_marker(:batch_begins, opts)

  @spec commit_batch(keyword()) :: :ok | {:error, term()}
  defp commit_batch(opts), do: write_batch_marker(:batch_commits, opts)

  @spec write_batch_marker(:batch_begins | :batch_commits, keyword()) ::
          :ok | {:error, term()}
  defp write_batch_marker(family, opts) do
    if Keyword.get(opts, :persist?, false) do
      batch_id = Keyword.fetch!(opts, :batch_id)
      operation_id = Keyword.fetch!(opts, :operation_id)

      marker_opts =
        opts
        |> Keyword.delete(:batch_id)
        |> Keyword.put(:operation_id, "#{operation_id}:#{family}")
        |> Keyword.put(:dedupe_key, "#{family}:#{batch_id}")
        |> Keyword.put(:source_event_id, batch_id)

      case Manager.append(
             family,
             %{id: batch_id, batch_id: batch_id, operation_id: operation_id},
             marker_opts
           ) do
        {:ok, _receipt} -> :ok
        {:error, _reason} = error -> error
      end
    else
      :ok
    end
  end

  @spec dispatch_memory(Memory.t(), keyword()) :: {:ok, Packet.t()} | {:error, term()}
  defp dispatch_memory(%Memory{result: nil, secret?: true} = memory, opts),
    do: remember_secret(memory, opts)

  defp dispatch_memory(%Memory{result: nil} = memory, opts), do: remember_public(memory, opts)

  defp dispatch_memory(%Memory{result: result} = memory, _opts),
    do: normalize_result(result, memory)

  @spec remember_public(Memory.t(), keyword()) :: {:ok, Packet.t()} | {:error, term()}
  defp remember_public(%Memory{} = memory, opts) do
    # Intake is where messy caller input becomes boring internal memory. Root,
    # chunks, summaries, categories, facts: separate roles, separate records.
    # Future cleanup: this function still does a lot of traffic control.
    with {:ok, root_result} <- record_root(memory, opts),
         {:ok, chunk_results} <- record_chunks(memory, root_result.moment, opts),
         {:ok, summary_results} <-
           record_summaries(memory, root_result.moment, chunk_results, opts),
         {:ok, category_results} <-
           record_categories(memory, root_result.moment, chunk_results, summary_results, opts),
         {:ok, extraction_results, extraction_associations} <-
           record_extraction(memory, root_result.moment, opts),
         {:ok, associations} <-
           link_graph(
             root_result.moment,
             chunk_results,
             summary_results,
             category_results,
             opts
           ) do
      results =
        [
          [root_result],
          chunk_results,
          summary_results,
          category_results,
          extraction_results
        ]
        |> List.flatten()

      {:ok,
       %Packet{
         root: root_result.moment,
         events:
           results |> Enum.map(& &1.signal) |> Enum.reject(&is_nil/1) |> Enum.uniq_by(& &1.id),
         moments: results |> Enum.map(& &1.moment) |> Enum.uniq_by(& &1.id),
         chunks: Enum.map(chunk_results, & &1.moment),
         summaries: Enum.map(summary_results, & &1.moment),
         categories: Enum.map(category_results, & &1.moment),
         associations: List.flatten([associations, extraction_associations]),
         warnings: memory.warnings,
         errors: memory.errors,
         persistence: persistence_status(opts)
       }}
    else
      {:error, reason} ->
        rollback_intake(memory, opts)
        {:error, reason}
    end
  end

  @spec remember_secret(Memory.t(), keyword()) :: {:ok, Packet.t()} | {:error, term()}
  defp remember_secret(%Memory{} = memory, opts) do
    with {:ok, result} <-
           SpectreMnemonic.signal(
             memory.text,
             opts
             |> Keyword.put(:secret?, true)
             |> Keyword.put(:label, memory.label || "secret")
             |> Keyword.put(:metadata, memory.metadata)
             |> Keyword.put(:stream, memory.stream)
             |> Keyword.put(:task_id, memory.task_id)
             |> Keyword.put(:scope, memory.scope)
             |> Keyword.put(:occurred_at, memory.occurred_at)
             |> Keyword.put(:observed_at, memory.observed_at)
             |> Keyword.put(:last_verified_at, memory.last_verified_at)
             |> Keyword.put(:valid_from, memory.valid_from)
             |> Keyword.put(:valid_until, memory.valid_until)
             |> Keyword.put_new(:kind, :secret)
             |> Keyword.put_new(:persist?, true)
           ) do
      {:ok,
       %Packet{
         root: result.moment,
         events: [result.signal],
         moments: [result.moment],
         chunks: [],
         summaries: [],
         categories: [],
         associations: [],
         warnings: memory.warnings,
         errors: memory.errors,
         persistence: persistence_status(Keyword.put_new(opts, :persist?, true))
       }}
    end
  end

  @spec normalize(term(), keyword()) :: {:ok, Memory.t()} | {:error, :empty_memory}
  defp normalize(input, opts) do
    # Keep JSON-looking strings as text and normalize at the edge. I do not want
    # random webhook shapes leaking into the rest of the system wearing a badge.
    source_text = text_projection(input)
    text = Redaction.apply(source_text, opts)

    if String.trim(source_text) == "" do
      {:error, :empty_memory}
    else
      kind =
        opts
        |> Keyword.get(:kind, input_kind(input) || infer_kind(input, text))
        |> normalize_kind(input, text)

      now = DateTime.utc_now()
      temporal = Temporal.from_opts(opts, now)
      mission = Keyword.get(opts, :mission)
      extraction_mode = Keyword.get(opts, :extraction_mode)

      metadata =
        input_metadata(input)
        |> Map.merge(Map.new(Keyword.get(opts, :metadata, %{})))
        |> Redaction.apply_term(opts)
        |> Identity.put_context(opts)
        |> Map.put(:intake_run_id, Keyword.fetch!(opts, :batch_id))
        |> maybe_put(:mission, mission)
        |> maybe_put(:extraction_mode, extraction_mode)
        |> Temporal.put_metadata(temporal)

      {:ok,
       %Memory{
         input: input,
         source_text: source_text,
         namespace: Identity.namespace!(opts),
         text: text,
         kind: kind,
         stream: Keyword.get(opts, :stream) || infer_stream(kind),
         task_id: Keyword.get(opts, :task_id) || metadata_value(input, :task_id),
         scope: Keyword.get(opts, :scope),
         mission: mission,
         extraction_mode: extraction_mode,
         occurred_at: temporal.occurred_at,
         observed_at: temporal.observed_at,
         last_verified_at: temporal.last_verified_at,
         valid_from: temporal.valid_from,
         valid_until: temporal.valid_until,
         metadata: metadata,
         tags:
           opts
           |> Keyword.get(:tags, metadata_value(input, :tags) || [])
           |> List.wrap()
           |> Redaction.apply_term(opts),
         title:
           (Keyword.get(opts, :title) || title_for(input, text, kind))
           |> to_string()
           |> Redaction.apply(opts),
         secret?: false,
         label: nil
       }}
    end
  end

  @spec run_plugs(Memory.t(), keyword()) ::
          {:ok, Memory.t()} | {:halt, Memory.t()} | {:error, term()}
  defp run_plugs(%Memory{} = memory, opts), do: PlugPipeline.run(memory, opts)

  @spec attach_recent_moments(Memory.t(), keyword()) :: Memory.t()
  defp attach_recent_moments(%Memory{} = memory, opts) do
    recent = Focus.recent_moments(memory.stream, memory.task_id, 12, opts)
    %{memory | recent_moments: recent}
  end

  @spec normalize_result(term(), Memory.t()) :: {:ok, Packet.t()} | {:error, term()}
  defp normalize_result({:ok, result}, memory), do: normalize_result(result, memory)
  defp normalize_result(%Packet{} = packet, _memory), do: {:ok, packet}

  defp normalize_result(%Moment{} = moment, memory) do
    {:ok,
     %Packet{
       root: moment,
       moments: [moment],
       warnings: memory.warnings,
       errors: memory.errors,
       persistence: %{mode: :plug, durable?: false}
     }}
  end

  defp normalize_result(%Secret{} = secret, memory) do
    {:ok,
     %Packet{
       root: secret,
       moments: [secret],
       warnings: memory.warnings,
       errors: memory.errors,
       persistence: %{mode: :plug, durable?: false}
     }}
  end

  defp normalize_result(%Signal{} = signal, memory) do
    {:ok,
     %Packet{
       events: [signal],
       warnings: memory.warnings,
       errors: memory.errors,
       persistence: %{mode: :plug, durable?: false}
     }}
  end

  defp normalize_result(other, _memory), do: {:error, {:invalid_plug_result, other}}

  @spec record_root(envelope(), keyword()) ::
          {:ok, %{signal: Signal.t(), moment: Moment.t() | Secret.t()}} | {:error, term()}
  defp record_root(envelope, opts) do
    SpectreMnemonic.signal(
      root_text(envelope),
      memory_context_opts(envelope, opts)
      |> Keyword.merge(Keyword.take(opts, [:embedding, :vector, :signature_bits]))
      |> Keyword.merge(
        stream: envelope.stream,
        kind: envelope.kind,
        task_id: envelope.task_id,
        attention: mission_attention(envelope, Keyword.get(opts, :root_attention, 2.0)),
        persist?: Keyword.get(opts, :persist?, false),
        metadata:
          envelope.metadata
          |> Map.merge(%{
            intake_role: :root,
            title: envelope.title,
            original_kind: envelope.kind,
            source:
              Redaction.apply_term(
                Keyword.get(opts, :source) || Map.get(envelope.metadata, :source),
                opts
              ),
            tags: envelope.tags,
            text_bytes: byte_size(envelope.text)
          })
      )
    )
  end

  @spec record_chunks(envelope(), Moment.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  defp record_chunks(envelope, root, opts) do
    envelope.text
    |> chunk_text(chunk_words(opts), overlap_words(opts))
    |> Enum.take(Keyword.get(opts, :max_chunks_per_intake, 256))
    |> Result.collect_ok(fn chunk ->
      metadata =
        envelope.metadata
        |> Map.merge(%{
          intake_role: :chunk,
          root_memory_id: root.id,
          source_task_id: envelope.task_id,
          chunk_index: chunk.index,
          word_count: chunk.token_count,
          source_start_byte: chunk.start_byte,
          source_end_byte: chunk.end_byte,
          categories: categories_for(chunk.text)
        })

      signal_opts =
        memory_context_opts(envelope, opts)
        |> Keyword.merge(
          stream: envelope.stream,
          kind: :memory_chunk,
          task_id: nil,
          attention: mission_attention(envelope, Keyword.get(opts, :chunk_attention, 1.0)),
          persist?: Keyword.get(opts, :persist?, false),
          metadata: metadata
        )

      signal_memory(chunk.text, signal_opts)
    end)
  end

  @spec record_summaries(envelope(), Moment.t(), [map()], keyword()) ::
          {:ok, [map()]} | {:error, term()}
  defp record_summaries(envelope, root, chunk_results, opts) do
    if Keyword.get(opts, :summaries?, true) and chunk_results != [] do
      do_record_summaries(envelope, root, chunk_results, opts)
    else
      {:ok, []}
    end
  end

  @spec do_record_summaries(envelope(), Moment.t(), [map()], keyword()) ::
          {:ok, [map()]} | {:error, term()}
  defp do_record_summaries(envelope, root, chunk_results, opts) do
    with {:ok, summaries} <- record_chunk_summaries(chunk_results, root, envelope, opts),
         combined <- Enum.map_join(summaries, "\n", & &1.moment.text),
         {:ok, root_summary} <- record_summary(:root, combined, root, envelope, opts) do
      {:ok, List.flatten([summaries, [root_summary]])}
    end
  end

  @spec record_chunk_summaries([map()], Moment.t(), envelope(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  defp record_chunk_summaries(chunk_results, root, envelope, opts) do
    Result.collect_ok(chunk_results, fn %{moment: chunk} ->
      record_chunk_summary(chunk, root, envelope, opts)
    end)
  end

  @spec signal_memory(binary(), keyword()) :: {:ok, map()} | {:error, term()}
  defp signal_memory(text, opts), do: SpectreMnemonic.signal(text, opts)

  @spec record_chunk_summary(Moment.t(), Moment.t(), envelope(), keyword()) ::
          {:ok, map()} | {:error, term()}
  defp record_chunk_summary(chunk, root, envelope, opts) do
    record_summary(:chunk, chunk.text, root, envelope, opts,
      chunk_memory_id: chunk.id,
      chunk_index: chunk.metadata.chunk_index
    )
  end

  @spec record_summary(atom(), binary(), Moment.t(), envelope(), keyword(), keyword()) ::
          {:ok, map()} | {:error, term()}
  defp record_summary(scope, text, root, envelope, opts, metadata_opts \\ []) do
    metadata = %{
      intake_role: :summary,
      summary_scope: scope,
      root_memory_id: root.id,
      source_task_id: envelope.task_id,
      title: envelope.title
    }

    summary = summarize(scope, text, opts)

    SpectreMnemonic.signal(
      summary.text,
      memory_context_opts(envelope, opts)
      |> Keyword.merge(
        stream: envelope.stream,
        kind: :memory_summary,
        task_id: nil,
        attention: mission_attention(envelope, Keyword.get(opts, :summary_attention, 0.75)),
        persist?: Keyword.get(opts, :persist?, false),
        metadata:
          envelope.metadata
          |> Map.merge(metadata)
          |> Map.merge(Map.new(metadata_opts))
          |> Map.merge(%{
            key_points: summary.key_points,
            entities: summary.entities,
            categories: summary.categories,
            relations: summary.relations,
            confidence: summary.confidence,
            summary_provider: summary.metadata
          })
      )
    )
  end

  @spec record_categories(envelope(), Moment.t(), [map()], [map()], keyword()) ::
          {:ok, [map()]} | {:error, term()}
  defp record_categories(envelope, root, chunk_results, summary_results, opts) do
    if Keyword.get(opts, :categories?, true) do
      do_record_categories(envelope, root, chunk_results, summary_results, opts)
    else
      {:ok, []}
    end
  end

  @spec do_record_categories(envelope(), Moment.t(), [map()], [map()], keyword()) ::
          {:ok, [map()]} | {:error, term()}
  defp do_record_categories(envelope, root, chunk_results, summary_results, opts) do
    labels =
      [chunk_results, summary_results]
      |> List.flatten()
      |> Enum.flat_map(&Map.get(&1.moment.metadata, :categories, []))
      |> Enum.concat(categories_for(envelope.text))
      |> Enum.concat([envelope.kind])
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    Result.collect_ok(labels, fn label ->
      record_category(label, envelope, root, opts)
    end)
  end

  @spec record_category(term(), envelope(), Moment.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  defp record_category(label, envelope, _root, opts) do
    case existing_category(label, opts) do
      %Moment{} = category ->
        {:ok, %{signal: nil, moment: category, reused?: true}}

      nil ->
        signal_opts =
          memory_context_opts(envelope, opts)
          |> Keyword.merge(
            stream: envelope.stream,
            kind: :memory_category,
            task_id: nil,
            attention: mission_attention(envelope, Keyword.get(opts, :category_attention, 0.5)),
            persist?: Keyword.get(opts, :persist?, false),
            metadata:
              envelope.metadata
              |> Map.merge(%{
                intake_role: :category,
                source_task_id: envelope.task_id,
                category: label
              })
          )

        signal_memory("Category: #{label}", signal_opts)
    end
  end

  @spec existing_category(term(), keyword()) :: Moment.t() | nil
  defp existing_category(label, opts) do
    Enum.find(Focus.moments(opts), fn
      %Moment{kind: :memory_category, metadata: metadata} ->
        Map.get(metadata, :category) == label

      _other ->
        false
    end)
  end

  @spec record_extraction(envelope(), Moment.t(), keyword()) ::
          {:ok, [map()], [Association.t()]} | {:error, term()}
  defp record_extraction(envelope, root, opts) do
    if extract_entities?(opts) do
      # Extraction is useful, but it is still just another intake product.
      # Convert it to normal moments fast so the rest of the app does not need
      # to care which adapter had opinions today.
      with {:ok, graph} <-
             Extraction.extract(envelope.source_text, extraction_opts(envelope, opts)),
           graph <-
             cap_extraction_graph(
               graph,
               Keyword.get(opts, :max_extracted_nodes, @default_max_extracted_nodes)
             ),
           {:ok, results} <- record_extraction_nodes(graph, root, envelope, opts),
           {:ok, associations} <- link_extraction_graph(graph, root, results, opts) do
        {:ok, results, associations}
      end
    else
      {:ok, [], []}
    end
  end

  @spec extract_entities?(keyword()) :: boolean()
  defp extract_entities?(opts), do: Keyword.get(opts, :extract_entities?, true)

  @spec extraction_opts(envelope(), keyword()) :: keyword()
  defp extraction_opts(envelope, opts) do
    opts
    |> Keyword.put(:input, envelope.input)
    |> Keyword.put(:stream, envelope.stream)
    |> Keyword.put(:task_id, envelope.task_id)
    |> Keyword.put(:scope, envelope.scope)
    |> Keyword.put(:mission, envelope.mission)
    |> Keyword.put(:extraction_mode, envelope.extraction_mode)
  end

  @spec mission_attention(envelope(), number()) :: float()
  defp mission_attention(envelope, base) when is_number(base) do
    multiplier =
      case Map.get(envelope.metadata, :mission_priority, 1.0) do
        priority when is_number(priority) -> priority |> max(0.0) |> min(4.0)
        _invalid -> 1.0
      end

    base * multiplier * 1.0
  end

  @spec record_extraction_nodes(map(), Moment.t(), envelope(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  defp record_extraction_nodes(graph, root, envelope, opts) do
    graph
    |> extraction_items()
    |> Result.collect_ok(fn {local_id, text, kind, metadata, attention} ->
      metadata =
        envelope.metadata
        |> Map.merge(metadata)
        |> Map.merge(%{
          intake_role: :extracted_fact,
          root_memory_id: root.id,
          source_task_id: envelope.task_id,
          extraction_local_id: local_id,
          extraction_provider: Map.get(graph.metadata, :provider)
        })
        |> Redaction.apply_term(opts)

      signal_opts =
        memory_context_opts(envelope, opts)
        |> Keyword.merge(
          stream: envelope.stream,
          kind: kind,
          task_id: nil,
          attention:
            mission_attention(envelope, Keyword.get(opts, :extraction_attention, attention)),
          persist?: Keyword.get(opts, :persist?, false),
          metadata: metadata
        )

      record_extraction_node(local_id, text, kind, metadata, attention, signal_opts, opts)
    end)
  end

  @spec record_extraction_node(binary(), binary(), atom(), map(), number(), keyword(), keyword()) ::
          {:ok, map()} | {:error, term()}
  defp record_extraction_node(
         local_id,
         _text,
         :memory_entity,
         metadata,
         _attention,
         signal_opts,
         opts
       ) do
    canonical = Map.get(metadata, :canonical)
    aliases = Map.get(metadata, :aliases, [])

    case Resolver.resolve(canonical, aliases, opts) do
      {:ok, moment} ->
        {:ok,
         %{
           signal: Resolver.signal_for(moment),
           moment: moment,
           extraction_local_id: local_id,
           reused?: true
         }}

      :miss ->
        text = "Entity: #{canonical}"

        with {:ok, result} <- signal_memory(text, signal_opts),
             :ok <- Resolver.register(result.moment) do
          {:ok, Map.put(result, :extraction_local_id, local_id)}
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp record_extraction_node(local_id, text, _kind, _metadata, _attention, signal_opts, _opts) do
    with {:ok, result} <- signal_memory(text, signal_opts) do
      {:ok, Map.put(result, :extraction_local_id, local_id)}
    end
  end

  @spec extraction_items(map()) :: [{binary(), binary(), atom(), map(), number()}]
  defp extraction_items(graph) do
    [
      entity_items(graph.entities),
      event_items(graph.events),
      time_items(graph.times),
      value_items(graph.values)
    ]
    |> List.flatten()
  end

  @spec entity_items([map()]) :: [{binary(), binary(), atom(), map(), number()}]
  defp entity_items(entities) do
    Enum.map(entities, fn entity ->
      metadata = %{
        extraction_role: :entity,
        canonical: entity.canonical,
        aliases: entity.aliases,
        entity_type: entity.type,
        language: entity.language,
        confidence: entity.confidence,
        categories: [:entity]
      }

      {entity.id, "Entity: #{entity.name}", :memory_entity, metadata, 0.8}
    end)
  end

  @spec event_items([map()]) :: [{binary(), binary(), atom(), map(), number()}]
  defp event_items(events) do
    Enum.map(events, fn event ->
      metadata = %{
        extraction_role: :event,
        action: event.action,
        actor: event.actor,
        acted_on: event.acted_on,
        time: event.time,
        values: Map.get(event, :values, []),
        source_span: event.source_span,
        language: event.language,
        confidence: event.confidence,
        categories: [:event]
      }

      {event.id, "Event: #{event.text}", :memory_event, metadata, 0.8}
    end)
  end

  @spec time_items([map()]) :: [{binary(), binary(), atom(), map(), number()}]
  defp time_items(times) do
    Enum.map(times, fn time ->
      metadata = %{
        extraction_role: :time,
        time_kind: time.kind,
        normalized_value: time.value,
        confidence: time.confidence,
        categories: [:time]
      }

      {time.id, "Time: #{time.value}", :memory_time, metadata, 0.8}
    end)
  end

  @spec value_items([map()]) :: [{binary(), binary(), atom(), map(), number()}]
  defp value_items(values) do
    Enum.map(values, fn value ->
      metadata = %{
        extraction_role: :value,
        value_kind: value.kind,
        value: stored_value(value),
        display: value.display,
        entity: value.entity,
        sensitive?: value.sensitive?,
        raw_value?: value.raw_value?,
        confidence: value.confidence,
        categories: [:value]
      }

      {value.id, "Value: #{value.kind} #{value.display}", :memory_value, metadata, 0.8}
    end)
  end

  @spec stored_value(map()) :: binary() | nil
  defp stored_value(%{sensitive?: true, raw_value?: false}), do: nil
  defp stored_value(%{value: value}), do: value

  @spec link_extraction_graph(map(), Moment.t(), [map()], keyword()) ::
          {:ok, [Association.t()]} | {:error, term()}
  defp link_extraction_graph(graph, root, results, opts) do
    node_by_local_id =
      Map.new(results, fn result ->
        local_id =
          Map.get(result, :extraction_local_id, result.moment.metadata.extraction_local_id)

        {local_id, result.moment}
      end)

    graph
    |> extraction_edge_plan(root, node_by_local_id, opts)
    |> Enum.uniq_by(fn {source, relation, target, _edge_opts} ->
      {source.id, relation, target.id}
    end)
    |> link_edges(opts)
  end

  @spec extraction_edge_plan(map(), Moment.t(), map(), keyword()) :: [
          {Moment.t(), atom(), Moment.t(), keyword()}
        ]
  defp extraction_edge_plan(graph, root, node_by_local_id, opts) do
    [
      observed_edges(root, Map.values(node_by_local_id)),
      mention_edges(root, graph.entities, node_by_local_id),
      relation_edges(graph.relations, node_by_local_id),
      event_field_edges(graph.events, node_by_local_id),
      value_entity_edges(graph.values, node_by_local_id),
      same_entity_edges(graph.entities, node_by_local_id, opts)
    ]
    |> List.flatten()
  end

  @spec link_edges([{Moment.t(), atom(), Moment.t(), keyword()}], keyword()) ::
          {:ok, [Association.t()]} | {:error, term()}
  defp link_edges(planned_edges, opts) do
    persist? = Keyword.get(opts, :persist?, false)

    planned_edges
    |> Enum.take(Keyword.get(opts, :max_associations_per_intake, 1_024))
    |> Result.collect_ok(fn {source, relation, target, edge_opts} ->
      link_opts =
        opts
        |> Keyword.take([
          :engine_ref,
          :engine_internal?,
          :group,
          :retention_deadline,
          :ttl,
          :engine_namespace,
          :storage_id,
          :namespace,
          :scope,
          :persist?,
          :data_root,
          :batch_id
        ])
        |> Keyword.merge(edge_opts)
        |> Keyword.put_new(:persist?, persist?)
        |> Keyword.update(:metadata, %{}, &Redaction.apply_term(&1, opts))

      link_memory(source, relation, target, link_opts)
    end)
  end

  @spec link_memory(Moment.t(), atom(), Moment.t(), keyword()) ::
          {:ok, Association.t()} | {:error, term()}
  defp link_memory(source, relation, target, opts) do
    SpectreMnemonic.link(source.id, relation, target.id, opts)
  end

  @spec observed_edges(Moment.t(), [Moment.t()]) :: [{Moment.t(), atom(), Moment.t(), keyword()}]
  defp observed_edges(root, moments) do
    Enum.map(moments, &{&1, :observed_in, root, [weight: 0.6]})
  end

  @spec mention_edges(Moment.t(), [map()], map()) :: [{Moment.t(), atom(), Moment.t(), keyword()}]
  defp mention_edges(root, entities, node_by_local_id) do
    entities
    |> Enum.flat_map(fn entity ->
      case Map.get(node_by_local_id, entity.id) do
        nil -> []
        moment -> [{root, :mentions_entity, moment, [weight: entity.confidence]}]
      end
    end)
  end

  @spec relation_edges([map()], map()) :: [{Moment.t(), atom(), Moment.t(), keyword()}]
  defp relation_edges(relations, node_by_local_id) do
    relations
    |> Enum.flat_map(fn relation ->
      with source when not is_nil(source) <- Map.get(node_by_local_id, relation.source),
           target when not is_nil(target) <- Map.get(node_by_local_id, relation.target) do
        [
          {source, relation.relation, target,
           [weight: relation.weight, metadata: relation.metadata]}
        ]
      else
        _missing -> []
      end
    end)
  end

  @spec event_field_edges([map()], map()) :: [{Moment.t(), atom(), Moment.t(), keyword()}]
  defp event_field_edges(events, node_by_local_id) do
    Enum.flat_map(events, fn event ->
      event_moment = Map.get(node_by_local_id, event.id)

      [
        {event_moment, :actor, Map.get(node_by_local_id, event.actor), [weight: 1.0]},
        {event_moment, :acted_on, Map.get(node_by_local_id, event.acted_on), [weight: 0.9]},
        {event_moment, :happened_at, Map.get(node_by_local_id, event.time), [weight: 0.9]}
      ]
      |> Enum.reject(fn {source, _relation, target, _opts} ->
        is_nil(source) or is_nil(target)
      end)
    end)
  end

  @spec value_entity_edges([map()], map()) :: [{Moment.t(), atom(), Moment.t(), keyword()}]
  defp value_entity_edges(values, node_by_local_id) do
    values
    |> Enum.flat_map(fn value ->
      with entity when not is_nil(entity) <- Map.get(node_by_local_id, value.entity),
           value_moment when not is_nil(value_moment) <- Map.get(node_by_local_id, value.id) do
        [{entity, :has_value, value_moment, [weight: value.confidence]}]
      else
        _missing -> []
      end
    end)
  end

  @spec same_entity_edges([map()], map(), keyword()) :: [
          {Moment.t(), atom(), Moment.t(), keyword()}
        ]
  defp same_entity_edges(entities, node_by_local_id, opts) do
    current_ids = MapSet.new(Enum.map(node_by_local_id, fn {_local_id, moment} -> moment.id end))

    Enum.flat_map(entities, fn entity ->
      case Map.get(node_by_local_id, entity.id) do
        nil -> []
        current -> same_entity_edges_for(current, entity, current_ids, opts)
      end
    end)
  end

  @spec same_entity_edges_for(Moment.t(), map(), MapSet.t(binary()), keyword()) ::
          [{Moment.t(), atom(), Moment.t(), keyword()}]
  defp same_entity_edges_for(current, entity, current_ids, opts) do
    Focus.moments(opts)
    |> Enum.filter(&(&1.kind == :memory_entity))
    |> Enum.reject(&MapSet.member?(current_ids, &1.id))
    |> Enum.filter(&(Map.get(&1.metadata, :canonical) == entity.canonical))
    |> Enum.map(&{current, :same_entity, &1, [weight: 1.0]})
  end

  @spec link_graph(Moment.t(), [map()], [map()], [map()], keyword()) ::
          {:ok, [Association.t()]} | {:error, term()}
  defp link_graph(root, chunk_results, summary_results, category_results, opts) do
    # Associations are the cheap structure that makes recall less forgetful.
    # The graph is plain data, not a secret agent framework hiding under a coat.
    chunks = Enum.map(chunk_results, & &1.moment)
    summaries = Enum.map(summary_results, & &1.moment)
    categories = Enum.map(category_results, & &1.moment)

    category_by_label = Map.new(categories, &{&1.metadata.category, &1})

    root
    |> intake_edge_plan(chunks, summaries, categories, category_by_label, opts)
    |> link_edges(opts)
  end

  @spec intake_edge_plan(Moment.t(), [Moment.t()], [Moment.t()], [Moment.t()], map(), keyword()) ::
          [{Moment.t(), atom(), Moment.t(), keyword()}]
  defp intake_edge_plan(root, chunks, summaries, categories, category_by_label, opts) do
    [
      Enum.map(chunks, &{root, :contains_chunk, &1, []}),
      Enum.map(summaries, &{root, :has_summary, &1, []}),
      Enum.map(categories, &{root, :has_category, &1, []}),
      chunk_summary_edges(chunks, summaries),
      sequence_edges(chunks, :next_chunk, :previous_chunk),
      category_edges(List.flatten([chunks, summaries]), category_by_label),
      related_chunk_edges(chunks, opts),
      cross_memory_edges(root, chunks, summaries, categories, opts)
    ]
    |> List.flatten()
  end

  @spec chunk_summary_edges([Moment.t()], [Moment.t()]) :: [
          {Moment.t(), atom(), Moment.t(), keyword()}
        ]
  defp chunk_summary_edges(chunks, summaries) do
    summaries
    |> Enum.filter(&(&1.metadata.summary_scope == :chunk))
    |> Enum.flat_map(fn summary ->
      case Enum.find(chunks, &(&1.id == summary.metadata.chunk_memory_id)) do
        nil -> []
        chunk -> [{chunk, :has_summary, summary, []}, {summary, :summarizes, chunk, []}]
      end
    end)
  end

  @spec sequence_edges([Moment.t()], atom(), atom()) :: [
          {Moment.t(), atom(), Moment.t(), keyword()}
        ]
  defp sequence_edges(items, forward, backward) do
    items
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.flat_map(fn [left, right] ->
      [{left, forward, right, []}, {right, backward, left, []}]
    end)
  end

  @spec category_edges([Moment.t()], map()) :: [{Moment.t(), atom(), Moment.t(), keyword()}]
  defp category_edges(moments, category_by_label) do
    Enum.flat_map(moments, &moment_category_edges(&1, category_by_label))
  end

  @spec moment_category_edges(Moment.t(), map()) :: [{Moment.t(), atom(), Moment.t(), keyword()}]
  defp moment_category_edges(moment, category_by_label) do
    moment.metadata
    |> Map.get(:categories, [])
    |> Enum.flat_map(&category_edge(moment, &1, category_by_label))
  end

  @spec category_edge(Moment.t(), term(), map()) :: [{Moment.t(), atom(), Moment.t(), keyword()}]
  defp category_edge(moment, label, category_by_label) do
    case Map.get(category_by_label, label) do
      nil -> []
      category -> [{moment, :categorized_as, category, [weight: 0.8]}]
    end
  end

  @spec related_chunk_edges([Moment.t()], keyword()) :: [
          {Moment.t(), atom(), Moment.t(), keyword()}
        ]
  defp related_chunk_edges(chunks, opts) do
    threshold = Keyword.get(opts, :similarity_threshold, @default_similarity_threshold)
    max_edges = Keyword.get(opts, :max_related_edges, @default_max_related_edges)

    for {left, left_index} <- Enum.with_index(chunks),
        {right, right_index} <- Enum.with_index(chunks),
        left_index < right_index,
        score = keyword_similarity(left, right),
        score >= threshold do
      {left, :related_chunk, right, [weight: score, metadata: %{similarity: score}]}
    end
    |> Enum.sort_by(fn {_left, _relation, _right, edge_opts} ->
      -Keyword.fetch!(edge_opts, :weight)
    end)
    |> Enum.take(max_edges)
  end

  @spec cross_memory_edges(Moment.t(), [Moment.t()], [Moment.t()], [Moment.t()], keyword()) :: [
          {Moment.t(), atom(), Moment.t(), keyword()}
        ]
  defp cross_memory_edges(root, chunks, summaries, categories, opts) do
    if Keyword.get(opts, :cross_memory?, true) do
      threshold =
        Keyword.get(
          opts,
          :cross_memory_similarity_threshold,
          @default_cross_memory_similarity_threshold
        )

      max_edges = Keyword.get(opts, :max_cross_memory_edges, @default_max_cross_memory_edges)

      current_ids =
        [[root], chunks, summaries, categories]
        |> List.flatten()
        |> Enum.map(& &1.id)
        |> MapSet.new()

      existing_edges = existing_cross_memory_edges(current_ids, opts)
      anchors = [root | chunks] |> Enum.filter(&linkable_memory?/1)

      Focus.moments(opts)
      |> Enum.reject(&(MapSet.member?(current_ids, &1.id) or not linkable_memory?(&1)))
      |> Enum.filter(&same_scope?(root, &1, opts))
      |> cross_memory_candidates(anchors, threshold, existing_edges)
      |> Enum.sort_by(fn {_source, _target, score} -> -score end)
      |> Enum.take(max_edges)
      |> Enum.map(fn {source, target, score} ->
        metadata = %{similarity: score, relationship_scope: :cross_memory}
        {source, :related_memory, target, [weight: score, metadata: metadata]}
      end)
    else
      []
    end
  end

  @spec existing_cross_memory_edges(MapSet.t(binary()), keyword()) :: MapSet.t()
  defp existing_cross_memory_edges(current_ids, opts) do
    current_ids
    |> Focus.associations_for_ids(opts)
    |> Enum.filter(&(&1.relation == :related_memory))
    |> Enum.reduce(MapSet.new(), fn assoc, acc ->
      acc
      |> MapSet.put({assoc.source_id, assoc.target_id})
      |> MapSet.put({assoc.target_id, assoc.source_id})
    end)
  end

  @spec cross_memory_candidates([Moment.t()], [Moment.t()], float(), MapSet.t()) :: [
          {Moment.t(), Moment.t(), float()}
        ]
  defp cross_memory_candidates(candidates, anchors, threshold, existing_edges) do
    for source <- anchors,
        target <- candidates,
        not MapSet.member?(existing_edges, {source.id, target.id}),
        score = relationship_score(source, target),
        score >= threshold do
      {source, target, score}
    end
  end

  @spec linkable_memory?(Moment.t()) :: boolean()
  defp linkable_memory?(%{kind: :memory_category}), do: false
  defp linkable_memory?(_moment), do: true

  @spec same_scope?(Moment.t(), Moment.t(), keyword()) :: boolean()
  defp same_scope?(left, right, _opts), do: Scope.partition(left) == Scope.partition(right)

  @spec relationship_score(Moment.t(), Moment.t()) :: float()
  defp relationship_score(left, right) do
    keyword_score = keyword_similarity(left, right)
    entity_score = set_similarity(left.entities, right.entities)
    semantic_score = semantic_similarity(left, right)
    category_score = metadata_category_similarity(left, right)
    task_bonus = if left.task_id && left.task_id == right.task_id, do: 0.12, else: 0.0

    min(
      1.0,
      max(max(keyword_score, entity_score), semantic_score) + category_score * 0.25 + task_bonus
    )
  end

  @spec semantic_similarity(Moment.t(), Moment.t()) :: float()
  defp semantic_similarity(%{vector: left}, %{vector: right})
       when is_binary(left) and is_binary(right),
       do: max(0.0, Vector.cosine(left, right))

  defp semantic_similarity(_left, _right), do: 0.0

  @spec memory_context_opts(Memory.t(), keyword()) :: keyword()
  defp memory_context_opts(envelope, opts) do
    opts
    |> Keyword.take([
      :engine_ref,
      :engine_internal?,
      :group,
      :retention_deadline,
      :ttl,
      :engine_namespace,
      :storage_id,
      :namespace,
      :batch_id
    ])
    |> Keyword.merge(
      scope: envelope.scope,
      occurred_at: envelope.occurred_at,
      observed_at: envelope.observed_at,
      last_verified_at: envelope.last_verified_at,
      valid_from: envelope.valid_from,
      valid_until: envelope.valid_until
    )
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end

  @spec maybe_put(map(), atom(), term()) :: map()
  defp maybe_put(metadata, _key, nil), do: metadata
  defp maybe_put(metadata, key, value), do: Map.put_new(metadata, key, value)

  @spec metadata_category_similarity(Moment.t(), Moment.t()) :: float()
  defp metadata_category_similarity(left, right) do
    left_categories = Map.get(left.metadata, :categories, [])
    right_categories = Map.get(right.metadata, :categories, [])
    set_similarity(left_categories, right_categories)
  end

  @spec text_projection(term()) :: binary()
  defp text_projection(input) when is_binary(input), do: input

  defp text_projection(input) when is_map(input) do
    case metadata_value(input, :text) || metadata_value(input, :content) do
      text when is_binary(text) -> text
      _missing -> inspect_projection(input)
    end
  end

  defp text_projection(input), do: inspect_projection(input)

  @spec inspect_projection(term()) :: binary()
  defp inspect_projection(input) do
    inspect(input, pretty: true, limit: :infinity, printable_limit: :infinity, width: 120)
  end

  @spec input_kind(term()) :: atom() | nil
  defp input_kind(input) when is_map(input),
    do: metadata_value(input, :kind) || metadata_value(input, :type)

  defp input_kind(_input), do: nil

  @spec infer_kind(term(), binary()) :: atom()
  defp infer_kind(input, _text) when is_map(input) or is_list(input), do: :structured_event

  defp infer_kind(_input, text) do
    cond do
      json_looking?(text) ->
        :text

      code_like?(text) ->
        :code

      Regex.match?(~r/(?:^|\R)\s*(?:#+\s*)?(todo|task|action item|next step)\b/iu, text) ->
        :task

      Regex.match?(~r/\b(user|assistant|system):/i, text) ->
        :chat

      true ->
        :text
    end
  end

  @spec infer_stream(atom()) :: atom()
  defp infer_stream(:task), do: :planning
  defp infer_stream(:chat), do: :chat
  defp infer_stream(:code), do: :code_learning
  defp infer_stream(:prompt), do: :chat
  defp infer_stream(_kind), do: :memory

  @spec input_metadata(term()) :: map()
  defp input_metadata(input) when is_map(input) do
    case metadata_value(input, :metadata) do
      metadata when is_map(metadata) -> metadata
      _other -> %{}
    end
  end

  defp input_metadata(_input), do: %{}

  @spec metadata_value(term(), atom()) :: term()
  defp metadata_value(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end

  defp metadata_value(_input, _key), do: nil

  @spec title_for(term(), binary(), atom()) :: binary()
  defp title_for(input, text, kind) when is_map(input) do
    metadata_value(input, :title) || metadata_value(input, :name) || title_for(nil, text, kind)
  end

  defp title_for(_input, text, kind) do
    text
    |> String.split(~r/\R/u, trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.find(&(&1 != ""))
    |> case do
      nil -> "#{kind} memory"
      line -> String.slice(line, 0, 90)
    end
  end

  @spec root_text(envelope()) :: binary()
  defp root_text(envelope), do: envelope.text

  @spec chunk_text(binary(), pos_integer(), non_neg_integer()) :: [map()]
  defp chunk_text(text, chunk_size, overlap) do
    tokens = word_spans(text)

    if length(tokens) <= chunk_size do
      []
    else
      step = max(1, chunk_size - overlap)
      chunk_spans(text, tokens, chunk_size, step, 0, [])
    end
  end

  @spec chunk_spans(
          binary(),
          [{non_neg_integer(), pos_integer()}],
          pos_integer(),
          pos_integer(),
          non_neg_integer(),
          [map()]
        ) :: [map()]
  defp chunk_spans(text, tokens, chunk_size, step, start_index, acc) do
    token_count = length(tokens)
    last? = start_index + chunk_size >= token_count
    {token_start, _length} = Enum.at(tokens, start_index)
    start_byte = if start_index == 0, do: 0, else: token_start

    end_byte =
      if last? do
        byte_size(text)
      else
        {next_start, _length} = Enum.at(tokens, start_index + chunk_size)
        next_start
      end

    chunk = %{
      index: length(acc) + 1,
      start_byte: start_byte,
      end_byte: end_byte,
      token_count: min(chunk_size, token_count - start_index),
      text: binary_part(text, start_byte, end_byte - start_byte)
    }

    if last? do
      Enum.reverse([chunk | acc])
    else
      chunk_spans(text, tokens, chunk_size, step, start_index + step, [chunk | acc])
    end
  end

  @spec word_spans(binary()) :: [{non_neg_integer(), pos_integer()}]
  defp word_spans(text) do
    ~r/[\p{L}\p{N}_'-]+/u
    |> Regex.scan(text, return: :index, capture: :first)
    |> List.flatten()
  end

  @spec categories_for(binary()) :: [atom()]
  defp categories_for(text) do
    case categories(text) do
      [] -> [:note]
      categories -> categories
    end
  end

  @spec summarize(atom(), binary(), keyword()) :: map()
  defp summarize(scope, text, opts) do
    words = words(text)
    limit = opts |> Keyword.get(:summary_words, @default_summary_words) |> max(1)

    %{
      scope: scope,
      text: words |> Enum.take(limit) |> Enum.join(" "),
      key_points: key_points(text),
      entities: entities(text),
      categories: categories(text),
      relations: [],
      confidence: if(words == [], do: 0.0, else: 0.35),
      metadata: %{provider: :deterministic}
    }
  end

  @spec key_points(binary()) :: [binary()]
  defp key_points(text) do
    text
    |> String.split(~r/(?<=[.!?])\s+/u, trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.take(3)
  end

  @spec categories(binary()) :: [atom()]
  defp categories(text) do
    tokens = MapSet.new(words(text) |> Enum.map(&String.downcase/1))

    category_rules()
    |> Enum.filter(fn {_label, rule_words} ->
      Enum.any?(rule_words, &MapSet.member?(tokens, &1))
    end)
    |> Enum.map(fn {label, _rule_words} -> label end)
  end

  @spec category_rules :: [{atom(), [binary()]}]
  defp category_rules do
    [
      decision: ~w(decision decide decided choose chosen tradeoff because therefore),
      task: ~w(task todo action next must should implement build fix verify deadline),
      research: ~w(research evidence study source finding observed analysis hypothesis),
      error: ~w(error failure failed exception bug issue risk problem blocked),
      tool: ~w(tool command api endpoint script adapter integration function module),
      event: ~w(event happened meeting call update status timeline milestone),
      concept: ~w(concept definition means architecture design pattern model system)
    ]
  end

  @spec entities(binary()) :: [binary()]
  defp entities(text), do: Lexical.entities(text)

  @spec keyword_similarity(Moment.t(), Moment.t()) :: float()
  defp keyword_similarity(left, right) do
    set_similarity(left.keywords, right.keywords)
  end

  @spec set_similarity([term()], [term()]) :: float()
  defp set_similarity(left, right) do
    left_items = MapSet.new(left)
    right_items = MapSet.new(right)
    union = MapSet.size(MapSet.union(left_items, right_items))

    if union == 0 do
      0.0
    else
      MapSet.size(MapSet.intersection(left_items, right_items)) / union
    end
  end

  @spec code_like?(binary()) :: boolean()
  defp code_like?(text) do
    Regex.match?(~r/\b(defmodule|def |defp |function|class|import|const|let|var)\b/, text) or
      Regex.match?(~r/[{};]\s*$/, String.trim(text))
  end

  @spec json_looking?(binary()) :: boolean()
  defp json_looking?(text) do
    trimmed = String.trim(text)

    (String.starts_with?(trimmed, "{") and String.ends_with?(trimmed, "}")) or
      (String.starts_with?(trimmed, "[") and String.ends_with?(trimmed, "]"))
  end

  @spec chunk_words(keyword()) :: pos_integer()
  defp chunk_words(opts), do: opts |> Keyword.get(:chunk_words, @default_chunk_words) |> max(1)

  @spec overlap_words(keyword()) :: non_neg_integer()
  defp overlap_words(opts),
    do: opts |> Keyword.get(:overlap_words, @default_overlap_words) |> max(0)

  @spec validate_remember_options(term()) :: :ok | {:error, term()}
  defp validate_remember_options(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      validators = [
        {:chunk_words, &positive_integer?/1},
        {:overlap_words, &non_negative_integer?/1},
        {:summary_words, &positive_integer?/1},
        {:max_related_edges, &non_negative_integer?/1},
        {:max_cross_memory_edges, &non_negative_integer?/1},
        {:max_extracted_nodes, &non_negative_integer?/1},
        {:similarity_threshold, &bounded_ratio?/1},
        {:cross_memory_similarity_threshold, &bounded_ratio?/1},
        {:extract_entities?, &is_boolean/1},
        {:summaries?, &is_boolean/1},
        {:categories?, &is_boolean/1},
        {:cross_memory?, &is_boolean/1},
        {:persist?, &is_boolean/1},
        {:metadata, &map_or_keyword?/1},
        {:root_attention, &is_number/1},
        {:chunk_attention, &is_number/1},
        {:summary_attention, &is_number/1},
        {:category_attention, &is_number/1},
        {:extraction_attention, &is_number/1},
        {:sensitive_numbers, &(&1 in [:classify, :raw, :skip])}
      ]

      Enum.reduce_while(validators, :ok, &validate_remember_option(&1, &2, opts))
    else
      {:error, {:invalid_remember_options, opts}}
    end
  end

  defp validate_remember_options(opts), do: {:error, {:invalid_remember_options, opts}}

  @spec validate_remember_option({atom(), (term() -> boolean())}, :ok, keyword()) ::
          {:cont, :ok} | {:halt, {:error, term()}}
  defp validate_remember_option({key, validator}, :ok, opts) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> validate_remember_option_value(key, value, validator)
      :error -> {:cont, :ok}
    end
  end

  @spec validate_remember_option_value(atom(), term(), (term() -> boolean())) ::
          {:cont, :ok} | {:halt, {:error, term()}}
  defp validate_remember_option_value(key, value, validator) do
    if validator.(value),
      do: {:cont, :ok},
      else: {:halt, {:error, {:invalid_remember_option, key, value}}}
  end

  @spec positive_integer?(term()) :: boolean()
  defp positive_integer?(value), do: is_integer(value) and value > 0

  @spec non_negative_integer?(term()) :: boolean()
  defp non_negative_integer?(value), do: is_integer(value) and value >= 0

  @spec bounded_ratio?(term()) :: boolean()
  defp bounded_ratio?(value), do: is_number(value) and value >= 0 and value <= 1

  @spec map_or_keyword?(term()) :: boolean()
  defp map_or_keyword?(value) when is_map(value), do: true
  defp map_or_keyword?(value) when is_list(value), do: Keyword.keyword?(value)
  defp map_or_keyword?(_value), do: false

  @spec words(binary()) :: [binary()]
  defp words(text) do
    Regex.scan(~r/[\p{L}\p{N}_'-]+/u, text)
    |> List.flatten()
  end

  @spec normalize_kind(term(), term(), binary()) :: atom()
  defp normalize_kind(kind, _input, _text)
       when is_atom(kind) and kind not in [nil, true, false],
       do: kind

  defp normalize_kind(kind, input, text) when is_binary(kind) do
    Map.get(@input_kind_by_string, String.downcase(String.trim(kind)), infer_kind(input, text))
  end

  defp normalize_kind(_kind, input, text), do: infer_kind(input, text)

  @spec cap_extraction_graph(map(), non_neg_integer()) :: map()
  defp cap_extraction_graph(graph, limit) do
    {sections, _remaining} =
      Enum.map_reduce([:entities, :events, :times, :values], limit, fn section, remaining ->
        selected = graph |> Map.get(section, []) |> Enum.take(remaining)
        {{section, selected}, max(remaining - length(selected), 0)}
      end)

    graph =
      Enum.reduce(sections, graph, fn {section, values}, acc -> Map.put(acc, section, values) end)

    selected_ids =
      sections
      |> Enum.flat_map(fn {_section, values} -> Enum.map(values, &Map.get(&1, :id)) end)
      |> MapSet.new()

    Map.update(graph, :relations, [], fn relations ->
      Enum.filter(relations, fn relation ->
        MapSet.member?(selected_ids, relation.source) and
          MapSet.member?(selected_ids, relation.target)
      end)
    end)
  end

  @spec rollback_intake(Memory.t(), keyword()) :: :ok
  defp rollback_intake(memory, opts) do
    run_id = Map.get(memory.metadata, :intake_run_id)

    case Focus.rollback_intake(run_id, opts) do
      {:ok, _count} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "intake rollback failed intake_run_id=#{inspect(run_id)} reason=#{inspect(reason)}"
        )

        :ok
    end
  end

  @spec persistence_status(keyword()) :: map()
  defp persistence_status(opts) do
    if Keyword.get(opts, :persist?, false) do
      %{mode: :immediate, durable?: true}
    else
      %{mode: :active, durable?: false}
    end
  end
end
