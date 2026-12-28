defmodule SpectreMnemonic.Persistence.Store.Memory do
  @moduledoc "Engine-local volatile event log. All tables die with the hot store."
  @behaviour SpectreMnemonic.Persistence.Store.Adapter
  alias SpectreMnemonic.Active.ETS
  alias SpectreMnemonic.Persistence.Store.Contract

  @impl true
  def capabilities(_), do: [:append, :replay, :erase_partition, :verify_erasure]
  @impl true
  def contract(_),
    do: %Contract{
      adapter: __MODULE__,
      batch_commit: :framed_markers,
      erase_semantics: :physical,
      conformant?: true
    }

  @impl true
  def put(record, opts), do: insert(records(opts), record)
  @impl true
  def replay(opts), do: {:ok, ETS.tab2list(records(opts))}
  @impl true
  def erase_partition(ns, scope, _, opts) do
    drop(
      records(opts),
      &(&1.namespace == ns and &1.scope == scope and &1.family != :erasure_markers)
    )

    {:ok, :memory}
  end

  @impl true
  def verify_erased(ns, scope, _, opts) do
    if Enum.any?(ETS.tab2list(records(opts)), fn {_, _, r} ->
         r.namespace == ns and r.scope == scope and r.family != :erasure_markers
       end), do: {:error, :records_remaining}, else: :ok
  end

  @impl true
  def erase_records(ns, scope, ids, opts) do
    drop(
      records(opts),
      &(&1.namespace == ns and &1.scope == scope and MapSet.member?(ids, &1.id))
    )

    :ok
  end

  def knowledge_frames(opts), do: {:ok, ETS.tab2list(knowledge(opts))}
  def append_event(event, opts), do: insert(knowledge(opts), event)

  def replace_events(scope, events, opts) do
    drop(knowledge(opts), &(&1.scope == scope))
    Enum.each(events, &append_event(&1, opts))
    {:ok, length(events)}
  end

  defp drop(table, filter) do
    for {seq, _, record} <- ETS.tab2list(table), filter.(record), do: ETS.delete(table, seq)
  end

  defp insert(table, record) do
    seq = System.unique_integer([:positive, :monotonic])
    ETS.insert(table, {seq, System.system_time(:millisecond), record})
    {:ok, seq}
  end

  defp records(opts), do: ETS.table(opts[:engine_ref], :mnemonic_volatile_records)
  defp knowledge(opts), do: ETS.table(opts[:engine_ref], :mnemonic_volatile_knowledge)
end
