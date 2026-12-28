defmodule SpectreMnemonic.Retention.Expiry do
  @moduledoc false
  alias SpectreMnemonic.Active.ETS

  def prepare(opts) do
    ttl = Keyword.get(opts, :ttl, :infinity)
    now = DateTime.utc_now()

    cond do
      ttl != :infinity and not (is_integer(ttl) and ttl > 0) ->
        {:error, :invalid_ttl}

      Keyword.has_key?(opts, :group) and not valid_group?(opts[:group]) ->
        {:error, :invalid_memory_group}

      true ->
        deadline = if ttl != :infinity, do: DateTime.add(now, ttl, :millisecond)

        {:ok,
         Keyword.put(opts, :retention_deadline, earliest([opts[:retention_deadline], deadline]))}
    end
  end

  def valid_group?(s), do: is_binary(s) and byte_size(s) in 1..256 and String.trim(s) != ""

  def stamp(meta, opts) do
    meta = Map.drop(meta, [:memory_group, :expires_at])
    meta = if is_binary(opts[:group]), do: Map.put(meta, :memory_group, opts[:group]), else: meta

    if opts[:retention_deadline],
      do: Map.put(meta, :expires_at, opts[:retention_deadline]),
      else: meta
  end

  def envelope(meta, family, payload, opts) do
    if family in [:tombstones, :erasure_markers, :retention_jobs] do
      Map.drop(meta, [:memory_group, :expires_at])
    else
      previous = if is_map(payload), do: Map.get(payload, :metadata) || %{}, else: %{}
      deadline = earliest([opts[:retention_deadline], previous[:expires_at]])
      group = opts[:group] || previous[:memory_group]
      stamp(meta, retention_deadline: deadline, group: group)
    end
  end

  def earliest(times),
    do: times |> Enum.filter(&is_struct(&1, DateTime)) |> Enum.min(DateTime, fn -> nil end)

  def inherit(opts, sources) do
    times = Enum.map(sources, fn source -> Map.get(source, :metadata, %{})[:expires_at] end)
    Keyword.put(opts, :retention_deadline, earliest([opts[:retention_deadline] | times]))
  end

  def visible?(item, opts) do
    Keyword.get(opts, :retention_scan, false) or not expired?(item, DateTime.utc_now())
  end

  def expired?(%{metadata: %{expires_at: %DateTime{} = at}}, now),
    do: DateTime.compare(at, now) != :gt

  def expired?(_, _), do: false

  def track(item, opts) do
    time =
      case item do
        %{family: :retention_jobs, payload: %{due_at: t}} -> t
        %{metadata: %{expires_at: t}} -> t
        _ -> nil
      end

    if is_struct(time, DateTime) and opts[:engine_ref] != nil do
      key = {{item.namespace, item.scope}, DateTime.to_unix(time, :microsecond)}
      ETS.insert(table(opts), {key, true})
    end

    :ok
  end

  def due?(opts, now) do
    part = {opts[:namespace], opts[:scope]}

    case ETS.next(table(opts), {part, -1}) do
      {^part, us} -> us <= DateTime.to_unix(now, :microsecond)
      _ -> false
    end
  end

  def clear(opts, now) do
    part = {opts[:namespace], opts[:scope]}
    tab = table(opts)
    limit = DateTime.to_unix(now, :microsecond)
    clear_due(tab, part, limit)
  end

  def clear_partition(opts) do
    clear_due(table(opts), {opts[:namespace], opts[:scope]}, :infinity)
  end

  defp clear_due(tab, part, limit) do
    case ETS.next(tab, {part, -1}) do
      {^part, us} = key when limit == :infinity or us <= limit ->
        ETS.delete(tab, key)
        clear_due(tab, part, limit)

      _ ->
        :ok
    end
  end

  def table(opts), do: ETS.table(opts[:engine_ref], :mnemonic_deadlines)
end
