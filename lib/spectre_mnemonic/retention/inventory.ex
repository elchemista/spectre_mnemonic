defmodule SpectreMnemonic.Retention.Inventory do
  @moduledoc false
  alias SpectreMnemonic.Active.Focus
  alias SpectreMnemonic.Engine.Storage
  alias SpectreMnemonic.Knowledge.SMEM
  alias SpectreMnemonic.Persistence.{Config, RecordBuilder, Replay}
  alias SpectreMnemonic.Persistence.Store.Record
  alias SpectreMnemonic.Retention.Expiry

  # Read the physical log, including evicted, hidden and uncommitted records.
  # A visible-only replay cannot verify erasure of an interrupted batch.
  def load(opts) do
    stores = Keyword.fetch!(Config.effective(opts), :stores)

    with :ok <- supported(stores),
         {:ok, logs} <- SpectreMnemonic.Result.collect_ok(stores, &records(&1, opts)),
         {:ok, events} <- SMEM.replay(opts) do
      records = logs |> List.flatten() |> Enum.uniq_by(& &1.id)
      hot = Focus.moments(Keyword.put(opts, :retention_scan, true))

      revision =
        digest(
          {Enum.sort(Enum.map(records, & &1.id)), Enum.sort(Enum.map(events, & &1.id)),
           Enum.sort(Enum.map(hot, & &1.id))}
        )

      {:ok, %{records: records, events: events, stores: stores, hot: hot, revision: revision}}
    end
  end

  defp supported(stores) do
    case Enum.find(stores, &(not Storage.supports_retention?(&1.adapter))) do
      nil -> :ok
      store -> {:error, {:selective_erasure_unsupported, store.id}}
    end
  end

  defp records(store, opts) do
    with {:ok, frames} <-
           store.adapter.replay(Keyword.put(store.opts, :retention_scope, opts[:scope])) do
      {:ok,
       for(
         frame <- frames,
         %Record{} = record <- [frame_record(frame)],
         record.namespace == opts[:namespace] and record.scope == opts[:scope],
         record.family not in [:erasure_markers, :tombstones],
         do: record
       )}
    end
  end

  defp frame_record({_, _, r}), do: r
  defp frame_record(r), do: r

  def digest(data),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(data, [:deterministic]))
      |> Base.url_encode64(padding: false)

  def group(%{family: :retention_jobs, payload: %{group: key}}), do: key
  def group(%{metadata: %{memory_group: group}}), do: group
  def group(_), do: nil

  def roots(inv, group) do
    inv.records
    |> Replay.committed_batches()
    |> Enum.filter(&(&1.family == :moments and group(&1) == group))
    |> Enum.map(& &1.payload)
    |> Enum.filter(fn m ->
      is_map(m) and Map.get(m, :kind) != :group_summary and
        get_in(m.metadata, [:intake_role]) in [nil, :root] and is_binary(Map.get(m, :text))
    end)
    |> Enum.sort_by(& &1.inserted_at, DateTime)
  end

  def select(inv, selector) do
    all = inv.records
    selected = Enum.filter(all, &matches?(&1, selector))
    hot = Enum.filter(inv.hot, &matches?(&1, selector))
    ids = MapSet.new(hot, & &1.id)
    ids = if match?({:memory, _}, selector), do: MapSet.put(ids, elem(selector, 1)), else: ids
    {records, ids} = expand(all, selected, ids)
    hot = Enum.filter(inv.hot, &(MapSet.member?(ids, &1.id) or references?(&1, ids)))
    events = Enum.filter(inv.events, &(matches?(&1, selector) or references?(&1, ids)))

    %{
      records: records,
      ids: MapSet.union(ids, MapSet.new(hot, & &1.id)),
      events: events,
      hot: hot
    }
  end

  defp matches?(_, :partition), do: true
  defp matches?(r, {:group, g}), do: group(r) == g
  defp matches?(r, {:expired, now}), do: Expiry.expired?(r, now)

  defp matches?(%Record{} = r, {:memory, id}),
    do: r.id == id or RecordBuilder.payload_id(r.payload) == id

  defp matches?(r, {:memory, id}), do: r.id == id
  defp matches?(_, _), do: false

  defp expand(all, selected, ids) do
    ids =
      Enum.reduce(selected, ids, fn r, set ->
        payload = r.payload
        values = [r.id, RecordBuilder.payload_id(payload), Map.get(payload, :signal_id)]
        Enum.reduce(Enum.reject(values, &is_nil/1), set, &MapSet.put(&2, &1))
      end)

    # A reference to another order must only remove the edge. Expanding
    # backwards from that edge to its whole batch would erase the other order.
    batches =
      for r <- selected,
          r.family in [:moments, :signals],
          r.batch_id != nil,
          into: MapSet.new(),
          do: r.batch_id

    more =
      Enum.filter(all, fn r ->
        MapSet.member?(ids, r.id) or MapSet.member?(batches, r.batch_id) or
          (r.family in [:batch_begins, :batch_commits] and MapSet.member?(batches, r.payload.id)) or
          MapSet.member?(ids, RecordBuilder.payload_id(r.payload)) or references?(r.payload, ids)
      end)

    if length(more) > length(selected), do: expand(all, more, ids), else: {more, ids}
  end

  defp references?(%{record: %Record{} = source}, ids), do: MapSet.member?(ids, source.id)

  defp references?(payload, ids) when is_map(payload) do
    meta = Map.get(payload, :metadata) || %{}
    provenance = Map.get(meta, :provenance) || %{}

    [payload, meta, provenance]
    |> Enum.any?(fn data ->
      is_map(data) and
        Enum.any?(
          [
            :source_id,
            :target_id,
            :memory_id,
            :signal_id,
            :root_memory_id,
            :source_ids,
            :moment_ids,
            :record_id
          ],
          fn k ->
            Enum.any?(List.wrap(Map.get(data, k)), &MapSet.member?(ids, &1))
          end
        )
    end)
  end

  defp references?(_, _), do: false

  def report(inv, target) do
    %{
      revision: inv.revision,
      families: Enum.frequencies_by(target.records, & &1.family),
      records: length(target.records),
      knowledge_events: length(target.events),
      hot: length(target.hot),
      stores: Enum.map(inv.stores, & &1.id)
    }
  end
end
