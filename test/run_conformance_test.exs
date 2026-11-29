defmodule SpectreMnemonic.RunConformanceTest.Stack do
  @moduledoc false

  use Spectre.Stack, id: :mnemonic_run_conformance

  install Spectre.Mnemonic, namespace: :mnemonic_run_conformance do
    isolate_by([:agent, :conversation])
  end
end

defmodule SpectreMnemonic.RunConformanceTest.Server do
  @moduledoc false
  use Spectre.Server

  @impl true
  def handle_call({:observe, observer}, _from, ctx) do
    {:reply, :ok, ctx |> assign(:checkpoint_marker, "saved") |> put_private(:observer, observer)}
  end

  def handle_call(:observer, _from, ctx), do: {:reply, get_private(ctx, :observer), ctx}

  @impl true
  def handle_flow({:memory, :probe}, _input, ctx) do
    send(get_private(ctx, :observer), {:mnemonic_recalled, ctx.memory})
    ctx
  end

  def handle_flow(flow, input, ctx), do: super(flow, input, ctx)
end

defmodule SpectreMnemonic.RunConformanceTest.Agent do
  @moduledoc false

  use Spectre.Agent,
    stack: SpectreMnemonic.RunConformanceTest.Stack,
    server: SpectreMnemonic.RunConformanceTest.Server

  router(strategies: [:regex])

  flow :memory do
    on(:probe, regex: ~r/^probe memory$/)
  end
end

defmodule SpectreMnemonic.RunConformanceTest do
  use ExUnit.Case, async: false

  alias Spectre.Awaitable
  alias Spectre.Effect
  alias Spectre.Input
  alias Spectre.Input.Source
  alias Spectre.Mnemonic.Memory
  alias Spectre.Result
  alias Spectre.Route
  alias Spectre.Server
  alias Spectre.Server.Store.Disk
  alias Spectre.State
  alias SpectreMnemonic.RunConformanceTest.Agent

  @tag :tmp_dir
  test "a restored AgentServer recalls fresh memory and keeps it out of its checkpoint", %{
    tmp_dir: dir
  } do
    namespace = "spectre_mnemonic_test"
    conversation = unique_stream("memory-checkpoint")
    cue = "probe memory"
    marker = "#{cue} with #{unique_stream("private-token")}"
    store = start_supervised!({Disk, path: Path.join(dir, "checkpoints")})
    key = "memory"

    opts = [
      agent: Agent,
      checkpoint: {store, key},
      gam: [storage: {:disk, Path.join(dir, "gam")}],
      identity: %{subject: "memory-checkpoint", conversation: conversation},
      namespace: namespace,
      conversation_id: conversation
    ]

    assert {:ok, first} = Server.start_link(opts)
    assert :ok = GenServer.call(first, {:observe, self()})
    assert :ok = GenServer.stop(first)

    assert {:ok, %{value: before}} = Disk.fetch(store, key)

    assert {:ok, %{assigns: %{checkpoint_marker: "saved"}}} =
             Server.Checkpoint.decode_snapshot(before)

    assert {:ok, _} =
             SpectreMnemonic.remember(marker,
               namespace: namespace,
               scope: {:spectre, [agent: Agent, conversation: conversation]},
               persist?: false
             )

    restored = start_supervised!({Server, opts})
    assert Server.status(restored).assigns == %{checkpoint_marker: "saved"}
    assert GenServer.call(restored, :observer) == nil
    assert :ok = GenServer.call(restored, {:observe, self()})
    assert {:ok, %{revision: restored_revision}} = Disk.fetch(store, key)
    assert {:ok, _interaction} = Server.input(restored, cue)
    assert_receive {:mnemonic_recalled, %{query_context: %{text: ^cue}, moments: moments}}, 2_000
    assert Enum.any?(moments, &String.contains?(&1.text, marker))

    assert GenServer.call(restored, :observer) == self()
    assert {:ok, %{revision: recall_revision, value: after_recall}} = Disk.fetch(store, key)
    assert recall_revision > restored_revision
    assert {:ok, snapshot} = Server.Checkpoint.decode_snapshot(after_recall)
    assert :binary.match(:erlang.term_to_binary(snapshot), marker) == :nomatch
  end

  test "the committed-turn callback records a durable logical projection" do
    input = Input.new("remember the committed turn")
    result = %Result{input: input, state: %State{}, reply_text: "turn committed"}

    assert {:ok, packet} =
             Memory.remember(input, result, Agent,
               namespace: "spectre_mnemonic_test",
               conversation_id: "conversation-durable"
             )

    assert packet.persistence == %{mode: :immediate, durable?: true}
    assert String.contains?(packet.root.text, "remember the committed turn")
    assert packet.root.metadata.source == :spectre
  end

  test "committed turns retain logical lifecycle context and discard runtime identities" do
    input = %Input{
      text: "logical input",
      source: %Source{
        kind: :test,
        conversation_id: "source-conversation",
        actor_id: "actor-1"
      }
    }

    route = %Route{
      label: :remember,
      flow: :memory,
      scope: {:unsafe, self()},
      strategy: :regex,
      confidence: 1.0,
      accepted?: true
    }

    effect = %Effect{
      id: {:effect, 1},
      kind: :action,
      name: :store,
      status: :completed,
      mode: :sync
    }

    awaitable = %Awaitable{
      id: {:awaitable, 1},
      kind: :policy,
      status: :accepted,
      subject_id: {:effect, 1}
    }

    result = %Result{
      input: input,
      state: %State{conversation_id: {:conversation, 42}},
      reply_text: "logical reply",
      route: route,
      effects: [effect, :invalid],
      awaitables: [awaitable, :invalid],
      events: [%{type: :routed}, "committed", %{unexpected: true}],
      metadata: %{
        run: %{
          id: "run-1",
          revision: 2,
          status: :complete,
          cursor: :complete,
          step_id: "step-2",
          runtime_client: self()
        }
      }
    }

    assert {:ok, packet} =
             Memory.remember(input, result, Agent,
               namespace: "spectre_mnemonic_test",
               stream: unique_stream("logical-turn")
             )

    metadata = packet.root.metadata
    assert packet.root.text =~ "logical input"
    assert metadata.conversation_id == {:conversation, 42}
    assert metadata.route.scope == nil

    assert metadata.effects == [
             %{id: {:effect, 1}, kind: :action, mode: :sync, name: :store, status: :completed},
             %{}
           ]

    assert metadata.awaitables == [
             %{
               id: {:awaitable, 1},
               kind: :policy,
               status: :accepted,
               subject_id: {:effect, 1}
             },
             %{}
           ]

    assert metadata.events == [:routed, "committed", :event]

    assert metadata.run == %{
             id: "run-1",
             revision: 2,
             status: :complete,
             cursor: :complete,
             step_id: "step-2"
           }
  end

  test "payload projection is durable and missing Agent context fails closed" do
    input = Input.new("legacy input")

    payload = %{
      input: input,
      reply_text: "legacy reply",
      route: :invalid,
      state: nil,
      effects: [],
      awaitables: [],
      events: []
    }

    assert {:ok, packet} =
             Memory.remember(payload,
               agent: Agent,
               namespace: "spectre_mnemonic_test",
               conversation_id: "legacy-conversation",
               stream: unique_stream("legacy-turn")
             )

    assert packet.persistence.durable?
    assert packet.root.text =~ "legacy input"
    assert packet.root.metadata.route == nil
    assert packet.root.metadata.conversation_id == nil
    assert packet.root.metadata.run == nil

    assert {:ok, plain_packet} =
             Memory.remember("plain legacy payload",
               agent: Agent,
               namespace: "spectre_mnemonic_test",
               conversation_id: "plain-conversation",
               stream: unique_stream("plain-turn")
             )

    assert plain_packet.persistence.durable?

    assert {:error, :mnemonic_agent_required} = Memory.remember("missing agent", [])
    assert {:error, :mnemonic_agent_required} = Memory.recall("missing agent", [])
  end

  defp unique_stream(prefix) do
    "#{prefix}-#{System.unique_integer([:positive])}"
  end
end
