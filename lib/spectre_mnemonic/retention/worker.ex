defmodule SpectreMnemonic.Retention.Worker do
  @moduledoc false
  use GenServer
  alias SpectreMnemonic.Active.ETS
  alias SpectreMnemonic.Engine.{Config, Context}
  alias SpectreMnemonic.Knowledge.SMEM
  alias SpectreMnemonic.Persistence.Manager
  alias SpectreMnemonic.Retention.Expiry

  def start_link(config), do: GenServer.start_link(__MODULE__, config)

  def status(ref) do
    case Registry.lookup(SpectreMnemonic.Engine.Registry, {:retention, ref}) do
      [{pid, _}] -> GenServer.call(pid, :status)
      [] -> %{enabled?: false}
    end
  catch
    :exit, _ -> %{enabled?: false}
  end

  @impl true
  def init(%Config{} = c) do
    {:ok, _} = Registry.register(SpectreMnemonic.Engine.Registry, {:retention, c.ref}, nil)

    opts = [
      retention_scan: true,
      engine_ref: c.ref,
      namespace: c.internal_namespace,
      persistent_memory: c.persistent_memory,
      storage_id: c.storage_id,
      data_root: c.data_root
    ]

    with {:ok, records} <- Manager.replay_all(opts),
         {:ok, _} <-
           SMEM.reduce_all(opts, :ok, fn {_, _, event}, _ ->
             {:cont, Expiry.track(event, opts)}
           end) do
      Enum.each(records, &Expiry.track(&1, opts))
      send(self(), :tick)

      {:ok,
       %{
         opts: opts,
         interval: c.retention[:interval_ms] || 60_000,
         batch: c.retention[:batch_size] || 500,
         report: %{enabled?: true}
       }}
    else
      {:error, e} -> {:stop, e}
    end
  end

  @impl true
  def handle_call(:status, _, state), do: {:reply, state.report, state}

  @impl true
  def handle_info(:tick, state) do
    now = System.system_time(:microsecond)

    due =
      ETS.select(Expiry.table(state.opts), [
        {{{{:_, :"$1"}, :"$2"}, :_}, [{:"=<", :"$2", now}], [{{:"$2", :"$1"}}]}
      ])

    scopes = due |> Enum.sort() |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    errors =
      scopes
      |> Enum.take(state.batch)
      |> Enum.count(fn scope ->
        opts = state.opts |> Keyword.delete(:retention_scan) |> Keyword.put(:scope, scope)
        Context.with(opts, &SpectreMnemonic.Retention.ensure_fresh/1) != :ok
      end)

    oldest =
      case due do
        [] -> 0
        _ -> div(now - elem(Enum.min(due), 0), 1000)
      end

    report = %{enabled?: true, failed: errors, due: length(scopes), lag_ms: oldest}
    SpectreMnemonic.Telemetry.emit([:retention, :sweep], Map.delete(report, :enabled?), %{})

    Process.send_after(
      self(),
      :tick,
      if(length(scopes) > state.batch and errors == 0, do: 1, else: state.interval)
    )

    {:noreply, %{state | report: report}}
  end
end
