defmodule SpectreMnemonic do
  @moduledoc """
  Public facade for the Spectre Mnemonic memory engine.

  This module is the standalone API. Implementation details live under
  `SpectreMnemonic.*` so the outside surface can stay small and stable.

  Spectre Mnemonic is not a database of everything.
  Spectre Mnemonic is a living focus that slowly becomes organized memory.

  This is the direct memory API. In a Spectre core 0.4 AgentServer, install
  `Spectre.Mnemonic` in the Stack and use its generated `mnemonic/3` helper.
  Explicit tools require the named Stack runtime and authenticated partition;
  a governed remember operation is executed only after host GAM admission.
  """

  alias SpectreMnemonic.Active.Focus
  alias SpectreMnemonic.Active.Router
  alias SpectreMnemonic.Atlas
  alias SpectreMnemonic.Engine.Context, as: EngineContext
  alias SpectreMnemonic.Erasure
  alias SpectreMnemonic.Export
  alias SpectreMnemonic.Governance
  alias SpectreMnemonic.Graph.Resolver
  alias SpectreMnemonic.Intake
  alias SpectreMnemonic.Knowledge.Base
  alias SpectreMnemonic.Knowledge.Compact
  alias SpectreMnemonic.Knowledge.Consolidator
  alias SpectreMnemonic.Knowledge.Learning
  alias SpectreMnemonic.Knowledge.Record
  alias SpectreMnemonic.Memory.ActionRecipe
  alias SpectreMnemonic.Memory.Artifact
  alias SpectreMnemonic.Memory.Association
  alias SpectreMnemonic.Memory.Scope
  alias SpectreMnemonic.Memory.Secret
  alias SpectreMnemonic.MentalModels
  alias SpectreMnemonic.Observations
  alias SpectreMnemonic.Recall.Engine
  alias SpectreMnemonic.Recall.Packet
  alias SpectreMnemonic.Reflection
  alias SpectreMnemonic.Retention.Expiry
  alias SpectreMnemonic.SearchResult
  alias SpectreMnemonic.Secrets
  alias SpectreMnemonic.Telemetry

  @doc """
  Records a new signal and routes it into a stream.

  Use `signal/2` for small, immediate pieces of working memory: a chat turn,
  tool result, user preference, task status, or any event that should become
  searchable right away. The router chooses a stream, stores the raw signal, and
  creates a moment that recall can rank later.

  `input` can be text, a map, or any Erlang term. Common options:

    * `:stream` - explicit stream name
    * `:task_id` - task identifier used for status and routing
    * `:kind` - signal kind, such as `:chat`, `:research`, or `:tool`
    * `:metadata` - extra context stored with the signal
    * `:embedding` or `:vector` - a caller-computed dense vector; it takes
      priority over configured embedding providers
    * `:action_recipe` - English-like Action Language text or map stored as data

  ## Examples

      iex> SpectreMnemonic.signal("User prefers compact summaries", stream: :chat)
      {:ok, %{signal: %SpectreMnemonic.Memory.Signal{}, moment: %SpectreMnemonic.Memory.Moment{}}}

      iex> SpectreMnemonic.signal("Deploy finished", task_id: "deploy-42", kind: :tool)
      {:ok, %{signal: _signal, moment: moment}}
      iex> moment.task_id
      "deploy-42"
  """
  @spec signal(input :: term(), opts :: keyword()) ::
          {:ok, Focus.record_result()}
          | {:error, term()}
  def signal(input, opts \\ []) do
    Telemetry.span([:signal], Telemetry.metadata(opts), fn ->
      EngineContext.with(opts, &Router.signal(input, &1))
    end)
  end

  @doc """
  Remembers any already-parsed information through the unified intake layer.

  Use `remember/2` when the input deserves richer structure than one signal. It
  accepts text, prompts, chat, tasks, code strings, maps, lists, and JSON-looking
  strings as plain text. Intake builds a root moment, optional chunks, summaries,
  categories, entity timeline nodes, graph links, and a return packet describing
  what was created.

  Entity timeline extraction is on by default for public memory. Pass
  `extract_entities?: false` to skip it, `entity_extraction_adapter: MyAdapter`
  to add model-backed extraction, or `sensitive_numbers: :raw | :skip` to
  change the default classified/redacted handling for phone-like numbers.

  Durable promotion is intentionally separate: use `persist?: true` for an
  immediate durable write, or let `consolidate/1` promote important active memory
  later.

  Pass `embedding: vector`, `embedding: %{vector: vector, metadata: map}`, or
  `vector: vector` to attach a caller-computed embedding to the root moment.
  Derived chunks continue to use their own text/provider embeddings.

  ## Examples

      iex> {:ok, packet} = SpectreMnemonic.remember("Ana owns the Stripe rollout task")
      iex> packet.root.kind
      :text

      iex> SpectreMnemonic.remember(
      ...>   %{title: "Fix flaky CI", text: "Retry only transient download failures"},
      ...>   kind: :task,
      ...>   task_id: "ci-17",
      ...>   tags: [:ci, :reliability]
      ...> )
      {:ok, %SpectreMnemonic.Intake.Packet{}}
  """
  @spec remember(input :: term(), opts :: keyword()) ::
          {:ok, Intake.Packet.t()} | {:error, term()}
  def remember(input, opts \\ []) do
    Telemetry.span([:remember], Telemetry.metadata(opts), fn ->
      EngineContext.with(opts, &Intake.remember(input, &1))
    end)
  end

  @doc """
  Recalls nearby active memory for a cue.

  The first implementation searches active ETS records with keyword, entity,
  hamming, vector, and graph hints when available.

  Recall returns a `%SpectreMnemonic.Recall.Packet{}` rather than a final prose
  answer. That keeps the library useful for agents, tools, and applications that
  want to inspect sources, actions, observations, and mental models separately.

  ## Examples

      iex> SpectreMnemonic.signal("The migration task is blocked by missing credentials")
      iex> {:ok, packet} = SpectreMnemonic.recall("why is the migration blocked?")
      iex> Enum.map(packet.moments, & &1.text)
      ["The migration task is blocked by missing credentials"]
  """
  @spec recall(cue :: term(), opts :: keyword()) ::
          {:ok, Packet.t()} | {:error, term()}
  def recall(cue, opts \\ []) do
    Telemetry.span([:recall], Telemetry.metadata(opts), fn ->
      EngineContext.with(opts, &Engine.recall(cue, &1))
    end)
  end

  @doc "Returns content-free health information for one Engine."
  @spec health(
          pid()
          | atom()
          | {:via, module(), term()}
          | SpectreMnemonic.Engine.Ref.t()
        ) :: {:ok, map()} | {:error, term()}
  def health(engine), do: SpectreMnemonic.Engine.health(engine)

  @doc """
  Reveals a locked secret returned by recall.

  Applications provide authorization through `:authorization_adapter` or
  `:secret_authorization_adapter` config. The same `:secret_key`,
  `:secret_key_fun`, or custom crypto adapter used for storage must be available
  to decrypt the secret.

  This function is deliberately explicit. Recall can return locked secret
  placeholders, but plaintext is only recovered when the configured authorization
  adapter approves the reveal request.

  ## Example

      iex> {:ok, secret} = SpectreMnemonic.reveal(locked_secret, actor: "operator")
      iex> secret.locked?
      false
  """
  @spec reveal(Secret.t(), keyword()) :: {:ok, Secret.t()} | {:error, term()}
  def reveal(secret, opts \\ []) do
    EngineContext.with(opts, &Secrets.reveal(secret, &1))
  end

  @doc """
  Searches active memory and durable stores.

  Active results come from recall and durable results come from stores that
  advertise `:search`, `:vector_search`, or `:fulltext_search`.

  Use `search/2` when you want a flat list of results across hot memory and
  durable memory. Use `recall/2` when you want the richer active-memory packet.

  ## Example

      iex> {:ok, results} = SpectreMnemonic.search("deployment checklist", limit: 5)
      iex> Enum.all?(results, &Map.has_key?(&1, :source))
      true
  """
  @spec search(cue :: term(), opts :: keyword()) ::
          {:ok, [SearchResult.t()]} | {:error, term()}
  def search(cue, opts \\ []) do
    EngineContext.with(opts, &do_search(cue, &1))
  end

  @spec do_search(term(), keyword()) :: {:ok, [SearchResult.t()]} | {:error, term()}
  defp do_search(cue, opts) do
    # Search is the flat "give me candidates" door. Recall is richer, durable
    # search is wider, and this function glues them without pretending it wrote
    # the final answer. The model can do prose. The runtime brings receipts.
    with {:ok, packet} <- recall(cue, opts) do
      active_results =
        packet.moments
        |> Enum.filter(fn moment ->
          Governance.search_visible?(
            moment.id,
            Keyword.put(opts, :scope, Scope.scope(moment))
          )
        end)
        |> Enum.with_index()
        |> Enum.map(fn {moment, index} ->
          rank = index + 1

          %SearchResult{
            source: :active,
            namespace: moment.namespace,
            scope: moment.scope,
            family: :moments,
            id: moment.id,
            rank: rank,
            score: reciprocal_rank_score(rank),
            scores: %{active_rank: rank},
            record: moment,
            inserted_at: moment.inserted_at
          }
        end)

      durable_results =
        packet.search_results
        |> Enum.with_index(1)
        |> Enum.map(fn {result, fallback_rank} ->
          normalize_search_rank(result, fallback_rank)
        end)

      results =
        (active_results ++ durable_results)
        |> Enum.reduce(%{}, &merge_search_result/2)
        |> Map.values()
        |> Enum.filter(&Expiry.visible?(&1.record, opts))
        |> Enum.sort_by(&{-&1.score, search_source_priority(&1.source), search_recency(&1)})
        |> Enum.take(Keyword.get(opts, :limit, 10))
        |> Enum.with_index(1)
        |> Enum.map(fn {result, index} -> %{result | rank: index} end)

      {:ok, results}
    end
  end

  @spec normalize_search_rank(SearchResult.t(), pos_integer()) :: SearchResult.t()
  defp normalize_search_rank(%SearchResult{} = result, fallback_rank) do
    rank = if is_integer(result.rank) and result.rank > 0, do: result.rank, else: fallback_rank
    raw_score = result.score

    %{
      result
      | rank: rank,
        score: reciprocal_rank_score(rank),
        scores: Map.put(result.scores, :persistent_raw, raw_score)
    }
  end

  @spec merge_search_result(SearchResult.t(), map()) :: map()
  defp merge_search_result(result, acc) do
    key = search_identity(result)

    Map.update(acc, key, result, fn existing ->
      preferred = if existing.source == :active, do: existing, else: result
      sources = Enum.uniq([existing.source, result.source])

      %{
        preferred
        | score: max(existing.score, result.score),
          rank: min(existing.rank || 1, result.rank || 1),
          scores: Map.merge(existing.scores, result.scores),
          metadata: Map.put(Map.merge(existing.metadata, result.metadata), :sources, sources)
      }
    end)
  end

  @spec search_identity(SearchResult.t()) :: term()
  defp search_identity(result) do
    {result.namespace, result.scope, result.family, result.id || result.record_id}
  end

  @spec reciprocal_rank_score(pos_integer()) :: float()
  defp reciprocal_rank_score(rank), do: 1.0 / (60 + rank)

  @spec search_source_priority(atom() | nil) :: non_neg_integer()
  defp search_source_priority(:active), do: 0
  defp search_source_priority(_source), do: 1

  @spec search_recency(SearchResult.t()) :: integer()
  defp search_recency(%SearchResult{inserted_at: %DateTime{} = inserted_at}),
    do: -DateTime.to_unix(inserted_at, :microsecond)

  defp search_recency(_result), do: 0

  @doc """
  Consolidates evidence-grounded observations from existing memory.

  Observations are derived beliefs with source evidence, confidence, trend, and
  lifecycle state. They are stored through the same append-only persistence
  manager used by the rest of the library.

  ## Example

      iex> {:ok, observations} = SpectreMnemonic.consolidate_observations()
      iex> Enum.all?(observations, &match?(%SpectreMnemonic.Memory.Observation{}, &1))
      true
  """
  @spec consolidate_observations(keyword()) ::
          {:ok, [SpectreMnemonic.Memory.Observation.t()]} | {:error, term()}
  def consolidate_observations(opts \\ []) do
    EngineContext.with(opts, &Observations.consolidate/1)
  end

  @doc """
  Searches consolidated observations.

  Observations are useful for questions such as "what does the system currently
  believe about this project?" because each result carries source ids,
  confidence, proof counts, and contradiction counts.

  ## Example

      iex> SpectreMnemonic.search_observations("release risk", limit: 3)
      {:ok, _observations}
  """
  @spec search_observations(term(), keyword()) ::
          {:ok, [SpectreMnemonic.Memory.Observation.t() | map()]} | {:error, term()}
  def search_observations(cue, opts \\ []) do
    EngineContext.with(opts, &Observations.search(cue, &1))
  end

  @doc """
  Verifies an observation with optional supporting or weakening evidence.

  Pass `:relation` as `:supports`, `:weakens`, or `:contradicts`. The observation
  keeps the evidence trail and recomputes state from proof and contradiction
  counts.

  ## Example

      iex> SpectreMnemonic.verify_observation(observation, relation: :supports, source_id: "mom_1")
      {:ok, %SpectreMnemonic.Memory.Observation{}}
  """
  @spec verify_observation(binary() | SpectreMnemonic.Memory.Observation.t(), keyword()) ::
          {:ok, SpectreMnemonic.Memory.Observation.t()} | {:error, term()}
  def verify_observation(observation_or_id, opts \\ []) do
    EngineContext.with(opts, &Observations.verify(observation_or_id, &1))
  end

  @doc """
  Stores a curated mental model for stable recurring memory queries.

  Mental models are durable, reusable reasoning aids. They are separate from raw
  moments so an application can pin stable strategy, preference, or domain
  knowledge without relying on recency.

  ## Example

      iex> SpectreMnemonic.put_mental_model(%{
      ...>   name: "Incident review",
      ...>   statement: "Always separate detection, mitigation, and prevention."
      ...> })
      {:ok, %SpectreMnemonic.Memory.MentalModel{}}
  """
  @spec put_mental_model(term(), keyword()) ::
          {:ok, SpectreMnemonic.Memory.MentalModel.t()} | {:error, term()}
  def put_mental_model(input, opts \\ []) do
    EngineContext.with(opts, &MentalModels.put(input, &1))
  end

  @doc """
  Searches curated mental models.

  ## Example

      iex> SpectreMnemonic.search_mental_models("incident prevention")
      {:ok, _models}
  """
  @spec search_mental_models(term(), keyword()) ::
          {:ok, [SpectreMnemonic.Memory.MentalModel.t() | map()]} | {:error, term()}
  def search_mental_models(cue, opts \\ []) do
    EngineContext.with(opts, &MentalModels.search(cue, &1))
  end

  @doc """
  Reflects over memory without requiring an LLM.

  Returns a structured evidence packet ordered as mental models, ranked
  observations, then raw recall. Observation evidence is ranked as decisions,
  preferences, project state, patterns, then facts. Reflection never generates
  prose; response generation belongs to the calling Spectre layer.

  `:max_tokens` is forwarded to recall as a best-effort packet budget. Recall
  may include one oversized primary evidence item when excluding it would make
  the packet empty.

  Use reflection when a caller wants a prepared, source-linked evidence bundle.

  ## Example

      iex> {:ok, reflection} = SpectreMnemonic.reflect("What should I remember about billing?")
      iex> reflection.query
      "What should I remember about billing?"
  """
  @spec reflect(term(), keyword()) ::
          {:ok, SpectreMnemonic.Reflection.Packet.t()} | {:error, term()}
  def reflect(query, opts \\ []) do
    EngineContext.with(opts, &Reflection.reflect(query, &1))
  end

  @doc """
  Loads compact progressive knowledge from `knowledge.smem`.

  The loader is budgeted: it returns a compact `%SpectreMnemonic.Knowledge.Record{}`
  packet instead of hydrating the whole event log into active ETS memory.

  ## Example

      iex> {:ok, knowledge} = SpectreMnemonic.knowledge()
      iex> knowledge.skills
      []
  """
  @spec knowledge(keyword()) :: {:ok, Record.t()}
  def knowledge(opts \\ []) do
    EngineContext.with(opts, &Base.load/1)
  end

  @doc """
  Alias for `knowledge/1`.

  ## Example

      iex> SpectreMnemonic.load_knowledge()
      {:ok, %SpectreMnemonic.Knowledge.Record{}}
  """
  @spec load_knowledge(keyword()) :: {:ok, Record.t()}
  def load_knowledge(opts \\ []) do
    knowledge(opts)
  end

  @doc """
  Searches compact progressive knowledge in `knowledge.smem`.

  This is a targeted read path: it returns scored event matches and does not
  hydrate the full event log into active ETS memory.

  ## Example

      iex> SpectreMnemonic.search_knowledge("retry policy", limit: 5)
      {:ok, _matches}
  """
  @spec search_knowledge(cue :: term(), opts :: keyword()) :: {:ok, [map()]}
  def search_knowledge(cue, opts \\ []) do
    EngineContext.with(opts, &Base.search(cue, &1))
  end

  @doc """
  Learns a reusable skill directly into compact progressive knowledge.

  Text input is normalized into a `:skill` event using the first non-empty line
  as the name and bullet or numbered lines as steps. Structured maps or keyword
  lists may provide `:name`, `:steps`, `:rules`, `:examples`, `:text`, and
  `:metadata`.

  ## Examples

      iex> SpectreMnemonic.learn("Debug CI\\n- Read failing job logs\\n- Re-run only failed jobs")
      {:ok, %{event: %{type: :skill}, seq: _seq}}

      iex> SpectreMnemonic.learn(%{name: "Triage bug", steps: ["reproduce", "minimize", "fix"]})
      {:ok, %{event: _event, seq: _seq}}
  """
  @spec learn(input :: term(), opts :: keyword()) ::
          {:ok, %{event: map(), seq: pos_integer()}} | {:error, term()}
  def learn(input, opts \\ []) do
    EngineContext.with(opts, &Learning.learn(input, &1))
  end

  @doc """
  Compacts active memory and existing `knowledge.smem` events.

  Applications can configure `:compact_adapter` or pass one in opts to use an
  LLM or custom strategy. Without an adapter, a deterministic compact strategy
  writes a concise event set.

  ## Example

      iex> SpectreMnemonic.compact_knowledge(limit: 50)
      {:ok, %{events: _events, count: _count}}
  """
  @spec compact_knowledge(keyword()) ::
          {:ok, %{events: [map()], count: non_neg_integer()}} | {:error, term()}
  def compact_knowledge(opts \\ []) do
    EngineContext.with(opts, &Compact.compact_knowledge/1)
  end

  @doc """
  Returns status for a stream name or task id.

  ## Example

      iex> SpectreMnemonic.signal("Working on search", task_id: "search-1")
      iex> SpectreMnemonic.status("search-1")
      {:ok, %{status: :active}}
  """
  @spec status(stream_or_task_id :: term(), keyword()) :: {:ok, map()} | {:error, term()}
  def status(stream_or_task_id, opts \\ []) do
    EngineContext.with(opts, &Focus.status(stream_or_task_id, &1))
  end

  @doc """
  Writes important active memory to disk.

  V1 keeps consolidation deliberately simple: selected moments are appended as
  `:knowledge` records, and a consolidation job record marks the run.

  ## Example

      iex> SpectreMnemonic.consolidate(min_attention: 0.5)
      {:ok, [%SpectreMnemonic.Knowledge.Record{} | _]}
  """
  @spec consolidate(opts :: keyword()) ::
          {:ok, [Record.t()]} | {:error, term()}
  def consolidate(opts \\ []) do
    EngineContext.with(opts, &Consolidator.consolidate/1)
  end

  @doc """
  Creates an association between two memory ids.

  Links are graph edges between existing active records. Recall uses them to pull
  nearby moments, artifacts, and action recipes into the same packet.

  ## Example

      iex> SpectreMnemonic.link("mom_a", :supports, "mom_b")
      {:ok, %SpectreMnemonic.Memory.Association{}}
  """
  @spec link(binary(), atom(), binary(), keyword()) :: {:ok, Association.t()} | {:error, term()}
  def link(source_id, relation, target_id, opts \\ []) do
    EngineContext.with(opts, &Focus.link(source_id, relation, target_id, &1))
  end

  @doc """
  Resolves two active entity ids as the same partition-local entity.

  The merge is append-only: it writes a `:same_as` association and redirects
  future exact canonical/alias resolution to the winner. Existing history is
  not rewritten.
  """
  @spec merge_entities(binary(), binary(), keyword()) ::
          {:ok, Association.t()} | {:error, term()}
  def merge_entities(winner_id, loser_id, opts \\ []) do
    EngineContext.with(opts, &Resolver.merge_entities(winner_id, loser_id, &1))
  end

  @doc "Reverses one append-only entity merge by tombstoning its `:same_as` edge."
  @spec unmerge_entities(binary(), binary(), keyword()) :: :ok | {:error, term()}
  def unmerge_entities(winner_id, loser_id, opts \\ []) do
    EngineContext.with(opts, &Resolver.unmerge_entities(winner_id, loser_id, &1))
  end

  @doc "Returns the deterministic mind-map projection for one partition."
  @spec atlas(keyword()) :: {:ok, Atlas.t()} | {:error, term()}
  def atlas(opts \\ []) do
    EngineContext.with(opts, &do_atlas/1)
  end

  @spec do_atlas(keyword()) :: {:ok, Atlas.t()} | {:error, term()}
  defp do_atlas(opts) do
    if Keyword.get(opts, :recluster, false) do
      with {:ok, _clusters} <- Atlas.materialize(opts), do: Atlas.build(opts)
    else
      Atlas.build(opts)
    end
  end

  @doc "Preview a partition erasure. Does not delete the partition."
  @spec plan_erase_partition(keyword()) :: {:ok, map()} | {:error, term()}
  def plan_erase_partition(opts), do: SpectreMnemonic.Retention.run(:preview, opts)

  @doc "Physically erase one {:group, key} or {:memory, id}. Supports dry_run and if_revision."
  @spec erase({:group | :memory, binary()}, keyword()) :: {:ok, map()} | {:error, term()}
  def erase(selector, opts), do: SpectreMnemonic.Retention.run({:erase, selector}, opts)

  @doc "Publish a verified summary of a memory group. Use originals: :replace to retire source details."
  @spec summarize({:group, binary()}, keyword()) :: {:ok, map()} | {:error, term()}
  def summarize(selector, opts), do: SpectreMnemonic.Retention.run({:summarize, selector}, opts)

  @doc "Schedule a group summary relative to the confirmed closure timestamp."
  @spec close_group(binary(), keyword()) :: {:ok, DateTime.t()} | {:error, term()}
  def close_group(group, opts), do: SpectreMnemonic.Retention.run({:close, group}, opts)

  @doc "Cancel a pending group summary."
  @spec reopen_group(binary(), keyword()) :: {:ok, :open} | {:error, term()}
  def reopen_group(group, opts), do: SpectreMnemonic.Retention.run({:reopen, group}, opts)

  @doc "Evict recoverable moments from the active partition."
  @spec evict(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def evict(opts), do: SpectreMnemonic.Retention.run(:evict, opts)

  @doc "Physically erases one explicitly named namespace/scope partition."
  @spec erase_partition(keyword()) ::
          {:ok, SpectreMnemonic.Erasure.Report.t()} | {:error, term()}
  def erase_partition(opts) do
    cond do
      Keyword.has_key?(opts, :dry_run) ->
        {:error, :use_plan_erase_partition}

      Keyword.has_key?(opts, :engine) or Keyword.has_key?(opts, :namespace) ->
        EngineContext.with(opts, &Erasure.erase_partition/1)

      true ->
        Erasure.erase_partition(opts)
    end
  end

  @doc "Forgets active records in one partition whose validity window expired."
  @spec sweep_expired(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def sweep_expired(opts \\ []), do: EngineContext.with(opts, &Erasure.sweep_expired/1)

  @doc "Writes one partition as a verified `.mnemonic` file."
  @spec export(Path.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def export(path, opts \\ []), do: EngineContext.with(opts, &Export.write(path, &1))

  @doc """
  Stores an artifact reference or binary payload.

  Pass `:action_recipe` to attach inert Action Language data to the artifact.
  The recipe is stored as data only; it is never executed by the memory layer.

  ## Examples

      iex> SpectreMnemonic.artifact("/tmp/report.txt", kind: :file)
      {:ok, %SpectreMnemonic.Memory.Artifact{}}

      iex> SpectreMnemonic.artifact("raw bytes", action_recipe: "Open the report and summarize it")
      {:ok, %{artifact: %SpectreMnemonic.Memory.Artifact{}, action_recipe: %SpectreMnemonic.Memory.ActionRecipe{}}}
  """
  @spec artifact(path_or_binary :: term(), opts :: keyword()) ::
          {:ok,
           Artifact.t()
           | %{
               artifact: Artifact.t(),
               action_recipe: ActionRecipe.t()
             }}
          | {:error, term()}
  def artifact(path_or_binary, opts \\ []) do
    EngineContext.with(opts, &Focus.artifact(path_or_binary, &1))
  end

  @doc """
  Forgets matching records from active memory.

  Supported selectors are ids, `{:stream, stream}`, `{:task, task_id}`, and
  predicate functions that receive a moment.

  Forgetting active memory also writes governance events so durable search can
  hide forgotten records by default.

  ## Examples

      iex> SpectreMnemonic.forget("mom_123")
      {:ok, 1}

      iex> SpectreMnemonic.forget({:task, "deploy-42"})
      {:ok, _count}
  """
  @spec forget(Focus.selector(), keyword()) :: {:ok, non_neg_integer()}
  def forget(selector, opts \\ []) do
    EngineContext.with(opts, &Focus.forget(selector, &1))
  end
end
