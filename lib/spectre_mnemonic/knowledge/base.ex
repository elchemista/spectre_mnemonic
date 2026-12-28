defmodule SpectreMnemonic.Knowledge.Base do
  @moduledoc """
  Budgeted progressive knowledge loader backed by `knowledge.smem`.
  """

  alias SpectreMnemonic.Governance
  alias SpectreMnemonic.Identity
  alias SpectreMnemonic.Knowledge.Projection
  alias SpectreMnemonic.Knowledge.Record
  alias SpectreMnemonic.Knowledge.SMEM
  alias SpectreMnemonic.QueryContext
  alias SpectreMnemonic.Recall.Lexical
  alias SpectreMnemonic.Retention.Expiry
  alias SpectreMnemonic.SearchResult

  @default_config [
    enabled: true,
    max_loaded_bytes: 16_000,
    max_latest_ingestions: 20,
    max_skills: 20,
    max_facts: 20,
    max_procedures: 20
  ]

  @priority %{
    summary: 100,
    skill: 90,
    procedure: 80,
    fact: 70,
    latest_ingestion: 60,
    compaction_marker: 10
  }

  @packet_types [:skill, :procedure, :fact, :latest_ingestion]
  @budget_keys [
    :max_loaded_bytes,
    :max_latest_ingestions,
    :max_skills,
    :max_facts,
    :max_procedures
  ]

  @doc "Returns the effective knowledge config."
  @spec config(keyword()) :: keyword()
  def config(opts \\ []) do
    configured =
      :spectre_mnemonic
      |> Application.get_env(:knowledge, [])
      |> normalize_keyword_config()

    local = opts |> Keyword.get(:knowledge, []) |> normalize_keyword_config()

    @default_config
    |> Keyword.merge(configured)
    |> Keyword.merge(local)
    |> Keyword.merge(
      Keyword.take(
        opts,
        Keyword.keys(@default_config) ++
          [
            :data_root,
            :namespace,
            :scope,
            :persistent_memory,
            :engine_ref,
            :storage_id,
            :ttl,
            :group,
            :retention,
            :retention_deadline
          ]
      )
    )
    |> normalize_config_values()
  end

  @spec normalize_config_values(keyword()) :: keyword()
  defp normalize_config_values(config) do
    config =
      if is_boolean(Keyword.get(config, :enabled)),
        do: config,
        else: Keyword.put(config, :enabled, Keyword.fetch!(@default_config, :enabled))

    Enum.reduce(@budget_keys, config, fn key, config ->
      case Keyword.get(config, key) do
        value when is_integer(value) and value >= 0 -> config
        _invalid -> Keyword.put(config, key, Keyword.fetch!(@default_config, key))
      end
    end)
  end

  @spec normalize_keyword_config(term()) :: keyword()
  defp normalize_keyword_config(config) when is_map(config), do: Map.to_list(config)

  defp normalize_keyword_config(config) when is_list(config) do
    if Keyword.keyword?(config), do: config, else: []
  end

  defp normalize_keyword_config(_config), do: []

  @doc "Appends one compact knowledge event."
  @spec append(map(), keyword()) :: {:ok, pos_integer()} | {:error, term()}
  def append(event, opts \\ []), do: SMEM.append(event, opts)

  @doc "Replays compact knowledge events."
  @spec events(keyword()) :: {:ok, [map()]} | {:error, term()}
  def events(opts \\ []) do
    with {:ok, opts} <- Identity.put_namespace(opts),
         cfg = config(opts),
         {:ok, events} <- projected_events(cfg) do
      {:ok, visible_events(events, cfg)}
    end
  end

  @doc "Loads a compact, budgeted knowledge packet."
  @spec load(keyword()) :: {:ok, Record.t()} | {:error, term()}
  def load(opts \\ []) do
    with {:ok, opts} <- Identity.put_namespace(opts) do
      cfg = config(opts)
      load_with_config(cfg)
    end
  end

  @spec load_with_config(keyword()) :: {:ok, Record.t()} | {:error, term()}
  defp load_with_config(cfg) do
    if enabled?(cfg), do: load_enabled(cfg), else: {:ok, empty_packet(%{disabled?: true}, cfg)}
  end

  @spec load_enabled(keyword()) :: {:ok, Record.t()} | {:error, term()}
  defp load_enabled(cfg) do
    with {:ok, events} <- projected_events(cfg) do
      {:ok, build_packet(visible_events(events, cfg), cfg)}
    end
  end

  @doc "Searches `knowledge.smem` without loading a full knowledge packet."
  @spec search(term(), keyword()) :: {:ok, [SearchResult.t()]} | {:error, term()}
  def search(cue, opts \\ []) do
    with {:ok, opts} <- Identity.put_namespace(opts) do
      cfg = config(opts)
      if enabled?(cfg), do: search_enabled(cue, opts, cfg), else: {:ok, []}
    end
  end

  @spec search_enabled(term(), keyword(), keyword()) ::
          {:ok, [SearchResult.t()]} | {:error, term()}
  defp search_enabled(cue, opts, cfg) do
    query = cue_text(cue)
    query_terms = query |> terms() |> MapSet.new()

    with {:ok, events} <- projected_candidates(MapSet.to_list(query_terms), cfg) do
      limit = search_limit(opts)

      results =
        events
        |> Enum.map(&SMEM.normalize_event(&1, cfg))
        |> Enum.filter(&(Expiry.visible?(&1, cfg) and visible_event?(&1, cfg)))
        |> Enum.map(&score_event(&1, query_terms, query))
        |> Enum.filter(&(&1.score > 0))
        |> Enum.sort_by(&search_sort_key/1)
        |> Enum.take(limit)

      {:ok, results}
    end
  end

  @spec projected_events(keyword()) :: {:ok, [map()]} | {:error, term()}
  defp projected_events(cfg) do
    case Projection.events(cfg) do
      {:ok, events, _metadata} -> {:ok, events}
      {:error, _reason} -> SMEM.replay(cfg)
    end
  end

  @spec projected_candidates([binary()], keyword()) :: {:ok, [map()]} | {:error, term()}
  defp projected_candidates(terms, cfg) do
    case Projection.candidates(terms, cfg) do
      {:ok, events, _metadata} -> {:ok, events}
      {:error, _reason} -> SMEM.replay(cfg)
    end
  end

  @spec search_limit(keyword()) :: non_neg_integer()
  defp search_limit(opts) do
    case Keyword.get(opts, :limit, 10) do
      limit when is_integer(limit) and limit >= 0 -> limit
      _invalid -> 10
    end
  end

  @doc "Builds a packet from already-loaded events."
  @spec build_packet([map()], keyword()) :: Record.t()
  def build_packet(events, cfg \\ []) do
    # Compact knowledge is the stuff I am willing to put back in context
    # without doing a dramatic database pilgrimage. Budget first, poetry later.
    # Future annoyance: priority is still static and probably too confident.
    cfg = config(cfg)
    max_bytes = Keyword.fetch!(cfg, :max_loaded_bytes)

    events =
      events
      |> Enum.map(&SMEM.normalize_event(&1, cfg))
      |> Enum.filter(&(Expiry.visible?(&1, cfg) and visible_event?(&1, cfg)))
      |> rank_events()

    {summary, used_bytes} = select_summary(events, max_bytes)
    remaining = max(max_bytes - used_bytes, 0)

    selected = select_packet_events(events, cfg, used_bytes, remaining)

    %Record{
      id: "knowledge_loaded",
      namespace: Identity.namespace!(cfg),
      scope: Keyword.get(cfg, :scope),
      source_id: "knowledge.smem",
      text: summary || "",
      summary: summary,
      skills: Map.get(selected.events, :skill, []),
      procedures: Map.get(selected.events, :procedure, []),
      facts: Map.get(selected.events, :fact, []),
      latest_ingestions: Map.get(selected.events, :latest_ingestion, []),
      usage: usage(events),
      metadata: %{
        source: :knowledge_smem,
        namespace: Identity.namespace!(cfg),
        scope: Keyword.get(cfg, :scope),
        loaded_events: length(events),
        loaded_bytes: selected.bytes,
        max_loaded_bytes: max_bytes
      },
      inserted_at: DateTime.utc_now()
    }
  end

  @doc false
  @spec visible_events([map()], keyword()) :: [map()]
  def visible_events(events, opts) do
    cfg = config(opts)

    events
    |> Enum.map(&SMEM.normalize_event(&1, cfg))
    |> Enum.filter(&(Expiry.visible?(&1, cfg) and visible_event?(&1, cfg)))
  end

  @spec visible_event?(map(), keyword()) :: boolean()
  defp visible_event?(event, opts) do
    state_opts = Keyword.put(opts, :scope, Map.get(event, :scope))

    event
    |> governed_source_ids()
    |> Enum.all?(&Governance.search_visible?(&1, state_opts))
  end

  @spec governed_source_ids(map()) :: [binary()]
  defp governed_source_ids(event) do
    metadata = Map.get(event, :metadata, %{})
    provenance = if is_map(metadata), do: Map.get(metadata, :provenance, %{}), else: %{}

    ([Map.get(event, :source_id), Map.get(event, :memory_id)] ++
       if(is_map(provenance), do: List.wrap(Map.get(provenance, :source_ids)), else: []))
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  @spec empty_packet(map(), keyword()) :: Record.t()
  defp empty_packet(metadata, cfg) do
    %Record{
      id: "knowledge_empty",
      namespace: Identity.namespace!(cfg),
      scope: Keyword.get(cfg, :scope),
      source_id: "knowledge.smem",
      text: "",
      summary: nil,
      metadata:
        Map.merge(
          %{
            source: :knowledge_smem,
            namespace: Identity.namespace!(cfg),
            scope: Keyword.get(cfg, :scope)
          },
          metadata
        ),
      inserted_at: DateTime.utc_now()
    }
  end

  @spec enabled?(keyword()) :: boolean()
  defp enabled?(cfg), do: Keyword.get(cfg, :enabled, true)

  @spec select_packet_events([map()], keyword(), non_neg_integer(), non_neg_integer()) :: map()
  defp select_packet_events(events, cfg, used_bytes, remaining) do
    Enum.reduce(@packet_types, %{bytes: used_bytes, events: %{}}, fn type, selected ->
      select_packet_type(type, events, cfg, selected, used_bytes, remaining)
    end)
  end

  @spec select_packet_type(
          atom(),
          [map()],
          keyword(),
          map(),
          non_neg_integer(),
          non_neg_integer()
        ) ::
          map()
  defp select_packet_type(type, events, cfg, selected, used_bytes, remaining) do
    limit = limit_for(type, cfg)
    candidates = Enum.filter(events, &(&1.type == type))
    budget = max(remaining - (selected.bytes - used_bytes), 0)
    {items, bytes} = take_budgeted(candidates, limit, budget)

    %{selected | bytes: selected.bytes + bytes, events: Map.put(selected.events, type, items)}
  end

  @spec rank_events([map()]) :: [map()]
  defp rank_events(events) do
    Enum.sort_by(events, fn event ->
      {-priority(event), -usage_count(event), -attention(event), -timestamp(event), event.id}
    end)
  end

  @spec select_summary([map()], non_neg_integer()) :: {binary() | nil, non_neg_integer()}
  defp select_summary(events, max_bytes) do
    events
    |> Enum.filter(&(&1.type == :summary))
    |> take_budgeted(1, max_bytes)
    |> selected_summary()
  end

  @spec selected_summary({[map()], non_neg_integer()}) :: {binary() | nil, non_neg_integer()}
  defp selected_summary({[], _bytes}), do: {nil, 0}
  defp selected_summary({[event], bytes}), do: {event.summary || event.text, bytes}

  @spec take_budgeted([map()], non_neg_integer(), non_neg_integer()) ::
          {[map()], non_neg_integer()}
  defp take_budgeted(events, limit, budget) do
    events
    |> Enum.reduce_while({[], 0, 0}, fn event, {acc, used, count} ->
      encoded = :erlang.term_to_binary(event)
      size = byte_size(encoded)

      cond do
        count >= limit ->
          {:halt, {acc, used, count}}

        used + size > budget ->
          {:halt, {acc, used, count}}

        true ->
          {:cont, {[event | acc], used + size, count + 1}}
      end
    end)
    |> budget_result()
  end

  @spec budget_result({[map()], non_neg_integer(), non_neg_integer()}) ::
          {[map()], non_neg_integer()}
  defp budget_result({selected, used, _count}), do: {Enum.reverse(selected), used}

  @spec limit_for(atom(), keyword()) :: non_neg_integer()
  defp limit_for(:skill, cfg), do: Keyword.fetch!(cfg, :max_skills)
  defp limit_for(:latest_ingestion, cfg), do: Keyword.fetch!(cfg, :max_latest_ingestions)
  defp limit_for(:fact, cfg), do: Keyword.fetch!(cfg, :max_facts)
  defp limit_for(:procedure, cfg), do: Keyword.fetch!(cfg, :max_procedures)
  defp limit_for(_type, _cfg), do: 0

  @spec priority(map()) :: integer()
  defp priority(event), do: Map.get(@priority, event.type, 0)

  @spec usage_count(map()) :: non_neg_integer()
  defp usage_count(%{usage: %{count: count}}) when is_integer(count), do: max(count, 0)
  defp usage_count(%{usage: %{"count" => count}}) when is_integer(count), do: max(count, 0)
  defp usage_count(_event), do: 0

  @spec attention(map()) :: number()
  defp attention(%{metadata: %{attention: attention}}) when is_number(attention), do: attention

  defp attention(%{metadata: %{"attention" => attention}}) when is_number(attention),
    do: attention

  defp attention(%{metadata: %{confidence: confidence}}) when is_number(confidence),
    do: confidence

  defp attention(%{metadata: %{"confidence" => confidence}}) when is_number(confidence),
    do: confidence

  defp attention(_event), do: 0

  @spec timestamp(map()) :: integer()
  defp timestamp(%{inserted_at: %DateTime{} = inserted_at}),
    do: DateTime.to_unix(inserted_at, :microsecond)

  defp timestamp(_event), do: 0

  @spec usage([map()]) :: map()
  defp usage(events) do
    %{
      total_events: length(events),
      used_events: Enum.count(events, &(usage_count(&1) > 0))
    }
  end

  @spec score_event(map(), MapSet.t(binary()), binary()) :: SearchResult.t()
  defp score_event(event, query_terms, query) do
    text = event_text(event)
    event_terms = text |> terms() |> MapSet.new()
    overlap = MapSet.size(MapSet.intersection(query_terms, event_terms))

    phrase_bonus = phrase_bonus(text, query)
    type_bonus = div(priority(event), 25)
    usage_bonus = min(usage_count(event), 5)
    attention_bonus = event |> attention() |> min(5) |> trunc()
    score = overlap * 3 + phrase_bonus + type_bonus + usage_bonus + attention_bonus

    %SearchResult{
      source: :knowledge_smem,
      namespace: event.namespace,
      scope: event.scope,
      family: :knowledge,
      id: event.id,
      type: event.type,
      score: score,
      event: event,
      text: text,
      record: event,
      inserted_at: event.inserted_at,
      metadata: %{namespace: event.namespace, scope: event.scope}
    }
  end

  @spec search_sort_key(SearchResult.t()) :: {integer(), integer(), binary()}
  defp search_sort_key(result), do: {-result.score, -timestamp(result.event), result.event.id}

  @spec phrase_bonus(binary(), binary()) :: non_neg_integer()
  defp phrase_bonus(_text, ""), do: 0

  defp phrase_bonus(text, query) do
    if String.contains?(String.downcase(text), query), do: 4, else: 0
  end

  @spec event_text(map()) :: binary()
  defp event_text(event) do
    [
      event.summary,
      event.name,
      event.text,
      inspect(event.steps, limit: 20),
      inspect(event.value, limit: 20),
      inspect(event.metadata, limit: 20)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
    |> String.trim()
  end

  @spec cue_text(term()) :: binary()
  defp cue_text(%QueryContext{text: text}), do: String.downcase(String.trim(text))
  defp cue_text(cue) when is_binary(cue), do: String.downcase(String.trim(cue))
  defp cue_text(cue), do: cue |> inspect(limit: 50) |> cue_text()

  @spec terms(binary()) :: [binary()]
  defp terms(text), do: Lexical.keywords(text, 3)
end
