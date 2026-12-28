defmodule SpectreMnemonic.Engine.Storage do
  @moduledoc false
  alias SpectreMnemonic.Persistence.Store.{File, Memory, Postgres}
  alias SpectreMnemonic.Result

  @policy_keys [:summarize_after, :summarizer, :originals, :interval_ms, :batch_size]

  @runtime_keys ~w(namespace storage_id storage store store_opts ttl retention data_root persistent_memory stores embedding limits secret_crypto scheduler projection_shards brute_force_threshold)a

  def runtime_keys, do: @runtime_keys

  def validate_keys(opts) do
    if Keyword.keyword?(opts) do
      case Keyword.keys(opts) -- (@runtime_keys ++ [:ref, :name, :legacy?]) do
        [] -> :ok
        unknown -> {:error, {:unknown_engine_options, unknown}}
      end
    else
      {:error, :invalid_engine_options}
    end
  end

  def normalize(opts, ref, id, namespace) do
    mode = Keyword.get(opts, :storage, :persistent)
    ttl = Keyword.get(opts, :ttl, :infinity)
    policy = Keyword.get(opts, :retention, [])
    persistent = configured_memory(opts, mode)

    stores =
      if is_map(persistent) or Keyword.keyword?(persistent),
        do: opts[:stores] || persistent[:stores],
        else: :invalid

    ctx = [storage_id: id, namespace: namespace, engine_ref: ref]

    with :ok <- validate_moment_limit(opts[:limits]),
         :ok <- validate_mode(mode, opts, stores),
         :ok <- validate_policy(ttl, policy),
         {:ok, list} <- configured(mode, opts, stores),
         {:ok, resolved} <- resolve(list, ctx, ttl != :infinity or policy != []) do
      opts = Keyword.merge(opts, storage: mode, ttl: ttl, retention: policy)
      {:ok, if(resolved, do: Keyword.put(opts, :stores, resolved), else: opts)}
    end
  end

  defp configured_memory(opts, mode) do
    if mode == :memory or opts[:store] do
      Keyword.get(opts, :persistent_memory, [])
    else
      Keyword.get(
        opts,
        :persistent_memory,
        Application.get_env(:spectre_mnemonic, :persistent_memory, [])
      )
    end
  end

  defp validate_moment_limit(nil), do: :ok

  defp validate_moment_limit(limits) do
    if (is_map(limits) or Keyword.keyword?(limits)) and
         positive?(Map.get(Map.new(limits), :max_moments_per_scope, 1)),
       do: :ok,
       else: {:error, :invalid_limits}
  end

  defp validate_mode(:memory, opts, stores) do
    if opts[:store] || stores || opts[:store_opts],
      do: {:error, :memory_storage_conflicts_with_store},
      else: :ok
  end

  defp validate_mode(:persistent, opts, stores) do
    cond do
      opts[:store] && stores ->
        {:error, :conflicting_store_and_stores}

      opts[:store_opts] && !opts[:store] ->
        {:error, :store_required}

      not (Keyword.keyword?(opts[:store_opts] || []) or is_map(opts[:store_opts])) ->
        {:error, :invalid_store_opts}

      true ->
        :ok
    end
  end

  defp validate_mode(mode, _, _), do: {:error, {:invalid_storage, mode}}

  defp configured(:memory, _, _), do: {:ok, [[id: :memory, adapter: Memory, role: :primary]]}

  defp configured(_, opts, stores) do
    case opts[:store] do
      nil -> {:ok, stores}
      store -> single(adapter(store), opts[:store_opts] || [])
    end
  end

  defp adapter(:postgres), do: Postgres
  defp adapter(:file), do: File
  defp adapter(module), do: module

  defp single(adapter, opts) do
    if is_atom(adapter) and String.starts_with?(Atom.to_string(adapter), "Elixir.") do
      {:ok, [[id: :primary, adapter: adapter, role: :primary, opts: opts]]}
    else
      {:error, {:unknown_store, adapter, [:file, :postgres]}}
    end
  end

  defp resolve(nil, _, _), do: {:ok, nil}

  defp resolve(stores, ctx, managed?) when is_list(stores) and stores != [] do
    if Enum.all?(stores, &valid_store?/1) do
      stores = Enum.map(stores, &Enum.to_list/1)

      stores =
        if Enum.any?(stores, &(&1[:role] == :primary)),
          do: stores,
          else: [Keyword.put(hd(stores), :role, :primary) | tl(stores)]

      Result.collect_ok(stores, &resolve_store(&1, ctx, managed?))
    else
      {:error, :invalid_stores}
    end
  end

  defp resolve(_, _, _), do: {:error, :invalid_stores}

  defp valid_store?(store) do
    (is_map(store) or Keyword.keyword?(store)) and not is_nil(store[:id]) and
      is_atom(store[:adapter]) and not is_nil(store[:adapter]) and
      (is_map(store[:opts]) or Keyword.keyword?(store[:opts] || []))
  end

  defp resolve_store(store, ctx, managed?) do
    adapter = store[:adapter]
    opts = Keyword.merge(Enum.to_list(store[:opts] || []), ctx)

    cond do
      managed? and not supports_retention?(adapter) ->
        {:error, {:selective_erasure_unsupported, adapter}}

      adapter == Postgres ->
        opts = Keyword.put(opts, :replica?, store[:role] != :primary)
        with {:ok, _} <- Postgres.health(opts), do: {:ok, Keyword.put(store, :opts, opts)}

      adapter == Memory ->
        {:ok, Keyword.put(store, :opts, opts)}

      true ->
        {:ok, store}
    end
  end

  def supports_retention?(adapter) do
    is_atom(adapter) and Code.ensure_loaded?(adapter) and
      function_exported?(adapter, :erase_records, 4) and function_exported?(adapter, :replay, 1)
  end

  defp positive?(n), do: is_integer(n) and n > 0

  defp validate_policy(ttl, opts) do
    cond do
      ttl != :infinity and not positive?(ttl) ->
        {:error, {:invalid_ttl, ttl}}

      not Keyword.keyword?(opts) or Keyword.keys(opts) -- @policy_keys != [] ->
        {:error, :invalid_retention}

      valid_schedule?(opts) and valid_summarizer?(opts[:summarizer]) ->
        :ok

      true ->
        {:error, :invalid_retention}
    end
  end

  defp valid_schedule?(opts) do
    positive?(Keyword.get(opts, :interval_ms, 60_000)) and
      positive?(Keyword.get(opts, :batch_size, 500)) and
      Keyword.get(opts, :originals, :keep) in [:keep, :replace] and
      (not Keyword.has_key?(opts, :summarize_after) or
         (positive?(opts[:summarize_after]) and not is_nil(opts[:summarizer])))
  end

  defp valid_summarizer?(nil), do: true

  defp valid_summarizer?({:fields, fields}) when is_list(fields) and fields != [],
    do: Enum.all?(fields, &is_atom/1)

  defp valid_summarizer?(adapter) when is_atom(adapter),
    do: Code.ensure_loaded?(adapter) and function_exported?(adapter, :compact, 2)

  defp valid_summarizer?(_), do: false
end
