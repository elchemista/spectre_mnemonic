# Run with MIX_ENV=test mix run example/orders.exs.
# Each run owns a new temporary directory and two synthetic customer identities.
defmodule OrdersDemo.Stack do
  use Spectre.Stack

  install Spectre.Mnemonic, automatic: false do
    isolate_by([:agent, :subject])
  end
end

defmodule OrdersDemo.Server do
  use Spectre.Server

  @impl true
  def handle_flow({:orders, :search}, input, ctx) do
    call_tool(ctx, {:mnemonic, :search}, %{cue: input.text}, on_result: :found)
  end

  def handle_flow(route, input, ctx), do: super(route, input, ctx)

  @impl true
  def handle_result(:found, {:ok, hits}, ctx) do
    notes = for %{record: %{kind: :order_note, text: text}} <- hits, do: text
    respond(ctx, Enum.join(Enum.uniq(notes), "\n"))
  end

  def handle_result(tag, result, ctx), do: super(tag, result, ctx)
end

defmodule OrdersDemo.Agent do
  use Spectre.Agent, stack: OrdersDemo.Stack, server: OrdersDemo.Server
  router(strategies: [:regex])

  flow :orders do
    on(:search, regex: ~r/^departure$/)
  end
end

defmodule OrdersDemo do
  alias SpectreMnemonic, as: Memory

  def run(root) do
    package = [
      storage_id: "orders-demo",
      data_root: root,
      store: :file,
      ttl: :timer.hours(24 * 90),
      retention: [
        summarize_after: :timer.hours(24 * 7),
        summarizer: {:fields, [:boat_type, :skipper]},
        originals: :replace
      ],
      limits: [max_moments_per_scope: 500]
    ]

    {:ok, runtime} =
      Spectre.Stack.Runtime.start_link(OrdersDemo.Stack, packages: [mnemonic: package])

    try do
      alice = target(runtime, "tenant-1/customer-42")
      bob = target(runtime, "tenant-1/customer-43")
      # These values come from the authenticated ordering service.
      key = "order-787"
      selector = {:group, key}

      {:ok, _} =
        Memory.remember(
          "Alice asked to change the departure time.",
          alice ++
            [group: key, kind: :order_note, metadata: %{boat_type: "catamaran", skipper: true}]
        )

      {:ok, _} = Memory.remember("Bob requested a marina map.", bob ++ [group: key])
      {:ok, _} = Memory.remember("Prefers morning departures.", alice ++ [kind: :preference])

      :ok = ask_about_departure(runtime, "tenant-1/customer-42")
      {:ok, at} = Memory.close_group(key, alice)
      IO.inspect(at, label: "Scheduled summary")
      # The application can also request an immediate summary.
      {:ok, _} = Memory.summarize(selector, alice)
      {:ok, plan} = Memory.erase(selector, alice ++ [dry_run: true])
      IO.inspect(plan.families, label: "Records in Alice's order")
      {:ok, %{verified?: true}} = Memory.erase(selector, alice ++ [if_revision: plan.revision])

      {:ok, hits} = Memory.search("morning", alice)
      true = Enum.any?(hits, &(&1.record.kind == :preference))
      {:ok, _} = Memory.erase_partition(alice ++ [sealed: false])
      {:ok, _} = Memory.remember("New preference", alice)
      {:ok, hits} = Memory.search("marina", bob)
      true = Enum.any?(hits, &(&1.record.text == "Bob requested a marina map."))
      IO.puts("The other customer's order is intact.")
    after
      Supervisor.stop(runtime)
    end
  end

  defp ask_about_departure(runtime, id) do
    opts = [
      agent: OrdersDemo.Agent,
      subject: id,
      identity: %{subject: id},
      consumer: self(),
      stack_runtime: runtime,
      gam: [storage: :ephemeral]
    ]

    {:ok, pid} = Spectre.summon(opts)

    try do
      {:ok, ^pid} = Spectre.summon(opts)
      {:ok, turn} = Spectre.Server.input(pid, "departure")

      receive do
        {Spectre.Server, ^pid, {:response, ^turn, reply, _}} ->
          "Alice asked to change the departure time." = reply
          IO.puts(reply)
      after
        5000 -> raise "No reply from the order agent"
      end
    after
      DynamicSupervisor.terminate_child(Spectre.Server.Supervisor, pid)
    end
  end

  defp target(runtime, id) do
    {:ok, opts} =
      Spectre.Mnemonic.Memory.options(OrdersDemo.Agent,
        agent: OrdersDemo.Agent,
        spectre_server: true,
        identity: %{subject: id},
        stack_runtime: runtime
      )

    [engine: Keyword.fetch!(opts, :engine), scope: Keyword.fetch!(opts, :scope)]
  end
end

root = Path.join(System.tmp_dir!(), "orders-" <> SpectreMnemonic.Identity.uuid7())
File.mkdir!(root)

try do
  OrdersDemo.run(root)
after
  File.rm_rf!(root)
end
