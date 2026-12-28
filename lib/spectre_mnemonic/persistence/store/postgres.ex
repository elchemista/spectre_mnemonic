defmodule SpectreMnemonic.Persistence.Store.Postgres do
  @moduledoc """
  PostgreSQL event log backed by the host application's Ecto Repo.
  Use `store: :postgres, store_opts: [repo: MyApp.Repo]` on an Engine.
  """
  @behaviour SpectreMnemonic.Persistence.Store.Adapter
  alias SpectreMnemonic.Persistence.RecordBuilder
  alias SpectreMnemonic.Persistence.SafeTerm
  alias SpectreMnemonic.Persistence.Store.{Contract, Record}
  alias SpectreMnemonic.Persistence.Store.Postgres.Setup
  alias SpectreMnemonic.StoreError
  @page 500
  @max_bytes 64 * 1024 * 1024
  @columns "seq,scope_key,family,record_id,digest,envelope"

  @impl true
  def capabilities(_),
    do: [:append, :replay, :replay_fold, :event_log, :lookup, :erase_partition, :verify_erasure]

  @impl true
  def contract(_) do
    %Contract{
      adapter: __MODULE__,
      idempotency_key: :dedupe_key,
      operation_id: :optional,
      batch_commit: :framed_markers,
      commit_revision: :record,
      conflict_detection: :digest,
      replay_fold: true,
      erase_semantics: :physical,
      health_check: true,
      retry_classification: true,
      conformant?: true
    }
  end

  @impl true
  def classify_retry(%StoreError{retryable?: true}), do: :retryable
  def classify_retry(_), do: :permanent
  @impl true
  def health(opts), do: Setup.health(opts)

  @impl true
  def put(%Record{} = r, opts) do
    with {:ok, n} <- Setup.validate(opts),
         :ok <- identity(r, opts) do
      # Only the primary owns the journal. The erasure fence handles replicas.
      if opts[:replica?], do: write_record(r, n, opts), else: store_record(r, n, opts)
    end
  end

  # The journal lists exact scoped source IDs. Committing the replacement
  # moment and retiring the source envelopes share one PostgreSQL transaction.
  defp store_record(
         %Record{
           family: :moments,
           payload: %{kind: :group_summary},
           metadata: %{replacement_job_id: id}
         } = r,
         n,
         opts
       ) do
    repo = opts[:repo]

    repo.transaction(
      fn ->
        with {:ok, %{id: ^id, payload: %{action: :replace} = job}} <-
               get(:retention_jobs, id, Keyword.put(opts, :scope, r.scope)),
             {:ok, seq} <- write_record(r, n, opts),
             :ok <- retire_sources(r, job, n, opts) do
          seq
        else
          {:error, e} -> repo.rollback(e)
          _ -> repo.rollback(:invalid_replacement_job)
        end
      end,
      log: false
    )
  rescue
    e -> Setup.failure(e)
  catch
    :exit, _ -> Setup.failure(nil)
  end

  defp store_record(r, n, opts), do: write_record(r, n, opts)

  defp write_record(r, n, opts) do
    write(
      r,
      Atom.to_string(r.family),
      r.dedupe_key || r.id,
      RecordBuilder.payload_id(r.payload),
      n,
      opts
    )
  end

  defp retire_sources(r, job, n, opts) do
    sql = """
    DELETE FROM #{n.records} WHERE storage_id=$1 AND namespace=$2 AND scope_key=$3
      AND ((family <> 'smem' AND record_id=ANY($4::bytea[]))
        OR (family = 'smem' AND record_id=ANY($5::bytea[])))
    """

    args = base(opts) ++ [scope(r.scope), job.record_ids, job.event_ids]
    with {:ok, _} <- Setup.query(opts, sql, args), do: :ok
  end

  def append_event(event, opts) do
    with {:ok, n} <- Setup.validate(opts) do
      write(event, "smem", "smem:" <> SpectreMnemonic.Identity.uuid7(), event.id, n, opts)
    end
  end

  defp write(r, family, key, payload_id, n, opts) do
    raw = :erlang.term_to_binary(r, [:deterministic, :compressed])
    digest = :crypto.hash(:sha256, raw)

    if bounded?(raw) do
      data = <<1, raw::binary>>

      params =
        base(opts) ++
          [
            scope(r.scope),
            family,
            r.id,
            payload_id,
            Map.get(r, :operation_id),
            Map.get(r, :batch_id),
            key,
            digest,
            data,
            r.inserted_at,
            Map.get(r.metadata, :expires_at),
            Map.get(r.metadata, :memory_group)
          ]

      sql = """
      INSERT INTO #{n.records} AS r (storage_id,namespace,scope_key,family,record_id,payload_id,operation_id,batch_id,
        dedupe_key,digest,envelope,inserted_at,expires_at,group_key)
      VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14)
      ON CONFLICT (storage_id,namespace,scope_key,dedupe_key) DO UPDATE SET digest = r.digest
      WHERE r.digest = EXCLUDED.digest RETURNING seq
      """

      case Setup.query(opts, sql, params) do
        {:ok, %{rows: [[seq]]}} -> {:ok, seq}
        {:ok, %{rows: []}} -> {:error, {:operation_id_conflict, Map.get(r, :operation_id)}}
        error -> error
      end
    else
      {:error, :postgres_envelope_too_large}
    end
  end

  @impl true
  def replay(opts), do: collect(opts, false)
  def knowledge_frames(opts), do: collect(opts, true)

  defp collect(opts, events?) do
    with {:ok, n} <- Setup.validate(opts),
         {:ok, frames} <- fold(n, opts, events?, 0, [], fn item, acc -> {:cont, [item | acc]} end) do
      {:ok, Enum.reverse(frames)}
    end
  end

  @impl true
  def replay_fold(opts, acc, fun) do
    with {:ok, n} <- Setup.validate(opts), do: fold(n, opts, false, 0, acc, fun)
  end

  defp fold(n, opts, events?, cursor, acc, fun) do
    op = if events?, do: "=", else: "<>"

    {clause, args} =
      if Keyword.has_key?(opts, :retention_scope),
        do: {"AND scope_key=$4", [scope(opts[:retention_scope])]},
        else: {"", []}

    sql =
      "SELECT #{@columns} FROM #{n.records} WHERE storage_id=$1 AND namespace=$2 AND family #{op} 'smem' AND seq>$3 #{clause} ORDER BY seq LIMIT #{@page}"

    with {:ok, %{rows: rows}} <- Setup.query(opts, sql, base(opts) ++ [cursor] ++ args) do
      result =
        Enum.reduce_while(rows, {:ok, acc}, fn row, {:ok, current} ->
          step(row, opts, current, fun)
        end)

      case result do
        {:done, a} -> {:ok, a}
        {:ok, a} when length(rows) == @page -> fold(n, opts, events?, hd(List.last(rows)), a, fun)
        other -> other
      end
    end
  end

  defp step(row, opts, current, fun) do
    with {:ok, frame} <- decode(row, opts), {:cont, next} <- fun.(frame, current) do
      {:cont, {:ok, next}}
    else
      {:halt, a} -> {:halt, {:done, a}}
      {:error, _} = error -> {:halt, error}
    end
  end

  @impl true
  def get(family, id, opts) do
    with {:ok, n} <- Setup.validate(opts),
         {:ok, %{rows: rows}} <-
           Setup.query(
             opts,
             """
             SELECT #{@columns} FROM #{n.records} WHERE storage_id=$1 AND namespace=$2 AND scope_key=$3 AND family=$4
               AND (payload_id=$5 OR record_id=$5) AND (expires_at IS NULL OR expires_at>now())
               AND (batch_id IS NULL OR EXISTS (SELECT 1 FROM #{n.records} c WHERE c.storage_id=$1 AND c.namespace=$2 AND c.scope_key=$3
               AND c.family='batch_commits' AND c.payload_id=#{n.records}.batch_id))
               ORDER BY seq DESC LIMIT 1
             """,
             base(opts) ++ [scope(opts[:scope]), Atom.to_string(family), id]
           ) do
      lookup(rows, opts)
    end
  end

  defp lookup([], _), do: {:error, :not_found}

  defp lookup([row], opts) do
    with {:ok, {_, _, r}} <- decode(row, opts), do: {:ok, r}
  end

  @impl true
  def erase_partition(ns, sc, _, opts) do
    with {:ok, n} <- Setup.validate(opts),
         {:ok, _} <-
           Setup.query(
             opts,
             "DELETE FROM #{n.records} WHERE storage_id=$1 AND namespace=$2 AND scope_key=$3 AND family NOT IN ('erasure_markers','smem')",
             [opts[:storage_id], ns, scope(sc)]
           ) do
      {:ok, :postgres}
    end
  end

  @impl true
  def verify_erased(ns, sc, _, opts) do
    with {:ok, n} <- Setup.validate(opts),
         {:ok, %{rows: rows}} <-
           Setup.query(
             opts,
             "SELECT 1 FROM #{n.records} WHERE storage_id=$1 AND namespace=$2 AND scope_key=$3 AND family NOT IN ('erasure_markers','smem') LIMIT 1",
             [opts[:storage_id], ns, scope(sc)]
           ) do
      if rows == [], do: :ok, else: {:error, :records_remaining}
    end
  end

  @impl true
  def erase_records(ns, sc, ids, opts) do
    params = [opts[:storage_id], ns, scope(sc), MapSet.to_list(ids)]

    where =
      "storage_id=$1 AND namespace=$2 AND scope_key=$3 AND record_id=ANY($4::bytea[]) AND family <> 'smem'"

    with {:ok, n} <- Setup.validate(opts),
         {:ok, _} <- Setup.query(opts, "DELETE FROM #{n.records} WHERE " <> where, params),
         {:ok, %{rows: rows}} <-
           Setup.query(opts, "SELECT 1 FROM #{n.records} WHERE " <> where <> " LIMIT 1", params) do
      if rows == [], do: :ok, else: {:error, :records_remaining}
    end
  end

  def replace_events(sc, events, opts) do
    repo = opts[:repo]

    with {:ok, n} <- Setup.validate(opts) do
      repo.transaction(fn -> replace_in_transaction(sc, events, n, opts) end, log: false)
    end
  rescue
    _ -> Setup.failure(nil)
  end

  defp replace_in_transaction(sc, events, n, opts) do
    sql =
      "DELETE FROM #{n.records} WHERE storage_id=$1 AND namespace=$2 AND scope_key=$3 AND family='smem'"

    with {:ok, _} <- Setup.query(opts, sql, base(opts) ++ [scope(sc)]),
         {:ok, _} <- SpectreMnemonic.Result.collect_ok(events, &append_event(&1, opts)) do
      length(events)
    else
      {:error, e} -> opts[:repo].rollback(e)
    end
  end

  defp identity(r, opts) do
    if r.namespace == opts[:namespace] and
         Map.get(r, :storage_id, opts[:storage_id]) == opts[:storage_id],
       do: :ok,
       else: {:error, :postgres_identity_mismatch}
  end

  defp bounded?(<<131, 80, size::32, _::binary>> = raw),
    do: size <= @max_bytes and byte_size(raw) <= @max_bytes

  defp bounded?(raw), do: byte_size(raw) <= @max_bytes

  defp decode([seq, sk, family, id, digest, <<1, raw::binary>>], opts) do
    with true <- bounded?(raw) and :crypto.hash(:sha256, raw) == digest,
         %{id: ^id, scope: sc, inserted_at: %DateTime{} = time} = r <- SafeTerm.decode!(raw),
         true <- scope(sc) == sk,
         :ok <- identity(r, opts),
         true <-
           (family == "smem" and not is_struct(r)) or
             (is_struct(r, Record) and r.schema_version == 2 and
                Atom.to_string(r.family) == family) do
      {:ok, {seq, DateTime.to_unix(time, :millisecond), r}}
    else
      _ -> {:error, :invalid_postgres_envelope}
    end
  rescue
    _ -> {:error, :invalid_postgres_envelope}
  end

  defp decode(_, _), do: {:error, :invalid_postgres_envelope}

  defp scope(value), do: :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))
  defp base(opts), do: [Keyword.fetch!(opts, :storage_id), Keyword.fetch!(opts, :namespace)]
end
