defmodule SpectreMnemonic.Persistence.Repair do
  @moduledoc false

  alias SpectreMnemonic.Persistence.Config
  alias SpectreMnemonic.Persistence.RecordBuilder
  alias SpectreMnemonic.Persistence.RepairJob
  alias SpectreMnemonic.Persistence.RepairQueue
  alias SpectreMnemonic.Persistence.Store.Record
  alias SpectreMnemonic.Persistence.Writer

  @type store :: Config.store()
  @type write_result :: Writer.write_result()

  @spec dispatch([store()], [store()], Record.t(), keyword()) :: [write_result()]
  # Recovery commands are local to the primary. They are replayed against
  # all configured stores, and must never be recreated by a delayed replica.
  def dispatch(_, _, %Record{family: :retention_jobs}, _), do: []

  def dispatch(replicas, primary_stores, record, opts) do
    Enum.map(replicas, &dispatch_store(&1, primary_stores, record, opts))
  end

  defp dispatch_store(store, primary_stores, record, opts) do
    job = build_job(record, store)
    persist_job(job, primary_stores, opts)
    RepairQueue.dispatch(job)
    %{store: store.id, role: store.role, result: :pending}
  end

  defp build_job(record, store) do
    now = DateTime.utc_now()

    %RepairJob{
      id: "repair:#{record.commit_id}:#{store.id}",
      commit_id: record.commit_id,
      target_store: store.id,
      record: record,
      store: store,
      inserted_at: now,
      updated_at: now
    }
  end

  defp persist_job(job, primary_stores, opts) do
    payload = %{
      id: job.id,
      commit_id: job.commit_id,
      target_store: job.target_store,
      attempts: job.attempts,
      status: job.status,
      record: job.record,
      inserted_at: job.inserted_at
    }

    repair_opts =
      opts
      |> Keyword.delete(:batch_id)
      |> Keyword.delete(:operation_id)
      |> Keyword.put(:dedupe_key, job.id)
      |> Keyword.put(:source_event_id, job.id)

    repair_record = RecordBuilder.build(:repair_jobs, :put, payload, repair_opts)
    Enum.each(primary_stores, &Writer.write(&1, repair_record))
    :ok
  end
end
