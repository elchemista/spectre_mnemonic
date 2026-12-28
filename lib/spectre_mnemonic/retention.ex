defmodule SpectreMnemonic.Retention do
  @moduledoc false
  alias SpectreMnemonic.Active.Focus
  alias SpectreMnemonic.Durable.Index
  alias SpectreMnemonic.Engine.{Context, PartitionExecutor}
  alias SpectreMnemonic.FailureInjection
  alias SpectreMnemonic.Knowledge.SMEM
  alias SpectreMnemonic.Memory.Temporal
  alias SpectreMnemonic.Persistence.{Manager, PrimaryWriter}
  alias SpectreMnemonic.Persistence.RepairQueue
  alias SpectreMnemonic.Retention.{Expiry, Inventory}

  def run(action, opts) do
    cond do
      not Keyword.keyword?(opts) or opts[:scope] in [nil, :all, :_, false, ""] ->
        {:error, :explicit_scope_required}

      is_nil(opts[:engine]) and is_nil(opts[:namespace]) ->
        {:error, :explicit_engine_required}

      not is_boolean(Keyword.get(opts, :dry_run, false)) ->
        {:error, :invalid_dry_run}

      true ->
        Context.with(opts, &request(action, &1))
    end
  end

  defp request(action, opts) do
    locked(opts, fn ->
      with {:ok, inv} <- Inventory.load(opts), :ok <- check_revision(inv, opts) do
        perform(action, inv, opts)
      end
    end)
  end

  @doc false
  def check_partition_revision(opts) do
    if Keyword.has_key?(opts, :if_revision) do
      with {:ok, inv} <- Inventory.load(opts), do: check_revision(inv, opts)
    else
      :ok
    end
  end

  defp check_revision(inv, opts) do
    if Keyword.has_key?(opts, :if_revision) and opts[:if_revision] != inv.revision,
      do: {:error, :stale_plan},
      else: :ok
  end

  defp locked(opts, fun), do: PartitionExecutor.trans(PartitionExecutor.key(opts), fun, opts)

  defp perform(:preview, inv, _opts),
    do: {:ok, Inventory.report(inv, Inventory.select(inv, :partition))}

  defp perform(:evict, _inv, opts) do
    if opts[:storage] == :memory,
      do: {:error, :volatile_storage},
      else: Focus.evict_persisted(opts)
  end

  defp perform({:erase, {kind, id} = selector}, inv, opts)
       when kind in [:memory, :group] and is_binary(id) and byte_size(id) > 0 do
    target = Inventory.select(inv, selector)
    report = Inventory.report(inv, target)

    if opts[:dry_run] do
      {:ok, report}
    else
      with :ok <- purge(inv, target, opts), do: {:ok, Map.put(report, :verified?, true)}
    end
  end

  defp perform({:summarize, {:group, group}}, inv, opts) when is_binary(group) do
    summarize(inv, group, opts)
  end

  defp perform({action, group}, inv, opts)
       when action in [:close, :reopen] and is_binary(group) do
    existing = scheduled(inv, group)

    interval = opts[:retention][:summarize_after]
    closed = Keyword.get(opts, :closed_at, DateTime.utc_now())

    cond do
      not Expiry.valid_group?(group) ->
        {:error, :invalid_memory_group}

      action == :reopen ->
        with :ok <- delete(inv, MapSet.new(existing, & &1.id), opts), do: {:ok, :open}

      not is_struct(closed, DateTime) ->
        {:error, :invalid_closed_at}

      is_nil(interval) ->
        {:error, :summary_schedule_required}

      existing != [] ->
        {:ok, hd(existing).payload.due_at}

      Inventory.roots(inv, group) == [] ->
        {:error, :group_not_found}

      true ->
        due = DateTime.add(closed, interval, :millisecond)

        with {:ok, _} <- journal(%{action: :summary, group: group, due_at: due}, opts),
             do: {:ok, due}
    end
  end

  defp perform(_, _, _), do: {:error, :invalid_retention_selector}

  defp scheduled(inv, group) do
    Enum.filter(
      inv.records,
      &(&1.family == :retention_jobs and &1.payload.action == :summary and
          &1.payload.group == group)
    )
  end

  def ensure_fresh(opts) do
    now = DateTime.utc_now()

    if Expiry.due?(opts, now) do
      locked(opts, fn -> maintain_if_due(opts, now) end)
    else
      :ok
    end
  end

  defp maintain_if_due(opts, now) do
    if Expiry.due?(opts, now), do: maintain(opts, now), else: :ok
  end

  defp maintain(opts, now) do
    with {:ok, inv} <- Inventory.load(opts),
         :ok <- resume(inv, opts),
         :ok <- purge(inv, Inventory.select(inv, {:expired, now}), opts) do
      Expiry.clear(opts, now)

      for r <- inv.records,
          r.family == :retention_jobs,
          r.payload.action == :summary,
          DateTime.compare(r.payload.due_at, now) != :gt do
        run_scheduled(r, opts, now)
      end

      :ok
    end
  end

  defp run_scheduled(r, opts, now) do
    case run_summary(r, opts) do
      :ok ->
        :ok

      {:error, _} ->
        Expiry.track(%{r | payload: %{r.payload | due_at: DateTime.add(now, 60, :second)}}, opts)
    end
  end

  defp run_summary(job, opts) do
    with {:ok, inv} <- Inventory.load(opts) do
      case summarize(inv, job.payload.group, Keyword.delete(opts, :originals)) do
        {:ok, _} -> delete(inv, MapSet.new([job.id]), opts)
        {:error, :group_not_found} -> delete(inv, MapSet.new([job.id]), opts)
        error -> error
      end
    end
  end

  defp summarize(inv, g, opts) do
    policy = opts[:retention] || []
    mode = Keyword.get(opts, :originals, Keyword.get(policy, :originals, :keep))

    now = DateTime.utc_now()

    sources =
      Inventory.roots(inv, g)
      |> Enum.reject(&(Expiry.expired?(&1, now) or Temporal.expired?(&1, now)))
      |> Enum.filter(&SpectreMnemonic.Governance.search_visible?(&1.id, opts))

    deadline = Expiry.earliest(Enum.map(sources, & &1.metadata[:expires_at]))
    ids = Enum.map(sources, & &1.id)

    cond do
      mode not in [:keep, :replace] ->
        {:error, :invalid_originals}

      sources == [] ->
        {:error, :group_not_found}

      opts[:dry_run] ->
        {:ok, Inventory.report(inv, Inventory.select(inv, {:group, g}))}

      true ->
        with {:ok, text, fields} <- summary(policy[:summarizer], sources),
             :ok <- validate_summary(text, deadline),
             {:ok, job} <- replacement_job(mode, inv, g, opts),
             {:ok, m} <- publish_summary(text, fields, ids, deadline, g, job, opts),
             :ok <- complete_replacement(job, inv, opts) do
          {:ok, %{id: m.id, originals: mode, expires_at: deadline, source_count: length(ids)}}
        end
    end
  end

  # Persist the intent before publishing. The same token on the committed
  # moment lets a cold Engine distinguish a failed write from pending cleanup.
  defp replacement_job(:keep, _, _, _), do: {:ok, nil}

  defp replacement_job(:replace, inv, group, opts) do
    target = Inventory.select(inv, {:group, group})
    with {:ok, %{record: job}} <- journal(cleanup_data(:replace, target), opts), do: {:ok, job}
  end

  defp publish_summary(text, fields, ids, deadline, group, job, opts) do
    metadata = %{source_ids: ids, summary_fields: fields}
    metadata = if job, do: Map.put(metadata, :replacement_job_id, job.id), else: metadata

    opts =
      opts
      |> Keyword.drop([:operation_id, :batch_id, :record_id, :dedupe_key])
      |> Keyword.merge(
        kind: :group_summary,
        group: group,
        persist?: true,
        retention_deadline: deadline,
        metadata: metadata
      )

    with :ok <- FailureInjection.checkpoint(:before_summary_publish, opts),
         :ok <- validate_summary(text, deadline),
         {:ok, %{moment: m}} <- SpectreMnemonic.signal(text, opts),
         :ok <- verify_summary(m.id, opts) do
      {:ok, m}
    end
  end

  defp complete_replacement(nil, _, _), do: :ok

  defp complete_replacement(job, inv, opts) do
    case FailureInjection.checkpoint(:after_summary_publish, opts) do
      :ok -> finish(inv, job, opts)
      {:error, reason} -> {:error, {:erasure_pending, job.id, reason}}
    end
  end

  defp validate_summary(text, deadline) do
    cond do
      not is_binary(text) or byte_size(text) > 4096 or String.trim(text) == "" ->
        {:error, :invalid_summary}

      deadline && DateTime.compare(deadline, DateTime.utc_now()) != :gt ->
        {:error, :expired_sources}

      true ->
        :ok
    end
  end

  defp summary({:fields, keys}, sources) do
    fields = Map.take(List.last(sources).metadata, keys)

    if map_size(fields) == length(keys) and
         Enum.all?(Map.values(fields), &(is_binary(&1) or is_boolean(&1) or is_number(&1))) do
      {:ok, Enum.map_join(keys, ", ", fn key -> "#{key}: #{fields[key]}" end), fields}
    else
      {:error, :missing_summary_fields}
    end
  end

  defp summary(nil, _), do: {:error, :summarizer_required}

  defp summary(adapter, sources) do
    case adapter.compact(%{records: sources, mode: :group}, []) do
      {:ok, %{text: text}} -> {:ok, text, %{}}
      _ -> {:error, :invalid_summary}
    end
  rescue
    _ -> {:error, :summary_failed}
  end

  defp verify_summary(id, opts) do
    with {:ok, records} <- Manager.replay(opts) do
      if Enum.any?(records, &(&1.family == :moments and &1.payload.id == id)),
        do: :ok,
        else: {:error, :summary_not_persisted}
    end
  end

  defp journal(payload, opts) do
    id = SpectreMnemonic.Identity.uuid7()

    opts =
      Keyword.drop(opts, [
        :metadata,
        :operation_id,
        :batch_id,
        :group,
        :retention_deadline,
        :record_id,
        :dedupe_key
      ])

    Manager.append(:retention_jobs, Map.put(payload, :id, id), opts)
  end

  defp purge(_, %{records: [], events: [], hot: []}, _), do: :ok

  defp purge(inv, target, opts) do
    with {:ok, %{record: job}} <- journal(cleanup_data(:erase, target), opts) do
      finish(inv, job, opts)
    end
  end

  defp cleanup_data(action, target) do
    %{
      action: action,
      due_at: DateTime.utc_now(),
      record_ids: Enum.map(target.records, & &1.id),
      event_ids: Enum.map(target.events, & &1.id),
      ids: MapSet.to_list(target.ids)
    }
  end

  defp resume(inv, opts) do
    inv.records
    |> Enum.filter(&(&1.family == :retention_jobs and &1.payload.action in [:erase, :replace]))
    |> Enum.reduce_while(:ok, fn r, _ ->
      case recover(inv, r, opts) do
        :ok -> {:cont, :ok}
        e -> {:halt, e}
      end
    end)
  end

  defp recover(inv, %{payload: %{action: :erase}} = job, opts), do: finish(inv, job, opts)

  defp recover(inv, job, opts) do
    published = Enum.filter(inv.records, &(&1.metadata[:replacement_job_id] == job.id))

    if Enum.any?(published, &(&1.family == :moments and &1.payload.kind == :group_summary)) do
      finish(inv, job, opts)
    else
      # An interrupted publication can leave a signal without a moment.
      delete(inv, MapSet.new([job.id | Enum.map(published, & &1.id)]), opts)
    end
  end

  defp finish(inv, job, opts) do
    payload = job.payload

    with :ok <- Focus.purge_selected(MapSet.new(payload.ids), opts),
         :ok <- remove_events(payload.event_ids, opts),
         :ok <- delete(inv, MapSet.new(payload.record_ids), opts),
         :ok <- Index.rebuild(opts),
         :ok <- delete(inv, MapSet.new([job.id]), opts) do
      :ok
    else
      {:error, reason} -> {:error, {:erasure_pending, job.id, reason}}
    end
  end

  defp remove_events([], _), do: :ok

  defp remove_events(ids, opts) do
    opts = Keyword.drop(opts, [:retention_deadline, :group])

    with {:ok, events} <- SMEM.replay(opts),
         {:ok, _} <- SMEM.replace(Enum.reject(events, &(&1.id in ids)), opts),
         {:ok, remaining} <- SMEM.replay(opts) do
      if Enum.any?(remaining, &(&1.id in ids)), do: {:error, :knowledge_remaining}, else: :ok
    end
  end

  defp delete(inv, ids, opts) do
    :ok = RepairQueue.retire(opts, ids)
    stores = Enum.sort_by(inv.stores, &(&1.role == :primary))

    result =
      Enum.reduce_while(stores, :ok, fn store, _ ->
        case store.adapter.erase_records(opts[:namespace], opts[:scope], ids, store.opts) do
          :ok -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end
      end)

    :ok = PrimaryWriter.reset(opts[:engine_ref])
    :ok = Manager.evict_dedupe(opts)
    result
  end
end
