defmodule SpectreMnemonic.RetentionTest do
  use ExUnit.Case, async: false
  alias Spectre.Mnemonic.Memory, as: StackMemory
  alias Spectre.Stack.Runtime, as: StackRuntime
  alias SpectreMnemonic, as: Memory
  alias SpectreMnemonic.Active.Focus
  alias SpectreMnemonic.Engine
  alias SpectreMnemonic.Engine.Context
  alias SpectreMnemonic.Persistence.Manager
  alias SpectreMnemonic.Retention.Expiry

  defmodule Stack do
    use Spectre.Stack

    install Spectre.Mnemonic, automatic: false do
      isolate_by([:agent, :subject])
    end
  end

  defmodule PostgresStack do
    use Spectre.Stack

    install Spectre.Mnemonic, automatic: false do
      store(:postgres)
      isolate_by([:agent, :subject])
    end
  end

  defmodule Agent do
    use Spectre.Agent, stack: Stack
  end

  defp config(root, extra) do
    Keyword.merge(
      [
        storage_id: Path.basename(root),
        namespace: "sales",
        data_root: root,
        ttl: 60_000,
        retention: [
          summarize_after: 1000,
          originals: :replace,
          summarizer: {:fields, [:boat, :skipper]}
        ]
      ],
      extra
    )
  end

  defp open(root, extra \\ []) do
    pid = start_supervised!({Engine, config(root, extra)})
    [engine: pid, scope: "customer"]
  end

  defp order(opts, group, text) do
    assert {:ok, packet} =
             Memory.remember(
               text,
               opts ++
                 [group: group, kind: :order_note, metadata: %{boat: "catamaran", skipper: true}]
             )

    packet.root
  end

  defp records(opts) do
    {:ok, records} = Context.with(opts, &Manager.replay/1)
    records
  end

  defp text?(opts, text) do
    {:ok, hits} = Memory.search(text, opts)
    Enum.any?(hits, &String.contains?(&1.record.text, text))
  end

  @tag :tmp_dir
  test "replace verifies the summary, preserves deadlines, and erases just the selected group", %{
    tmp_dir: root
  } do
    opts = open(root, store: :file)
    bob = Keyword.put(opts, :scope, "bob")
    first = order(opts, "A", "anchorage")
    order(opts, "B", "moorings")
    order(bob, "A", "harbour")
    {:ok, _} = Memory.learn("navigation", opts ++ [group: "A"])
    assert {:ok, count} = Memory.evict(opts)
    assert count > 0
    assert text?(opts, "anchorage")
    assert {:ok, summary} = Memory.summarize({:group, "A"}, opts)
    assert summary.expires_at == first.metadata.expires_at
    refute text?(opts, "anchorage")
    assert text?(opts, "catamaran")
    assert {:ok, []} = Memory.search_knowledge("navigation", opts)
    assert {:ok, plan} = Memory.erase({:group, "A"}, opts ++ [dry_run: true])
    assert plan.records > 0
    assert text?(opts, "catamaran")

    assert {:ok, %{verified?: true}} =
             Memory.erase({:group, "A"}, opts ++ [if_revision: plan.revision])

    refute text?(opts, "catamaran")
    assert text?(opts, "moorings")
    assert text?(bob, "harbour")
    {:ok, runtime} = Engine.resolve(opts[:engine])
    :ok = stop_supervised({Engine, runtime.config.storage_id})
    opts = open(root, store: :file)
    refute text?(opts, "anchorage")
    refute text?(opts, "catamaran")
    assert text?(opts, "moorings")
    assert text?(Keyword.put(opts, :scope, "bob"), "harbour")
  end

  @tag :tmp_dir
  test "keep is reversible and an invalid summary cannot erase originals", %{tmp_dir: root} do
    opts = open(root)
    m = order(opts, "A", "anchorage")
    assert {:ok, _} = Memory.summarize({:group, "A"}, opts ++ [originals: :keep])
    assert text?(opts, "anchorage")
    assert text?(opts, "catamaran")
    assert {:ok, _} = Memory.erase({:memory, m.id}, opts)
    refute text?(opts, "anchorage")
    refute text?(opts, "catamaran")
    {:ok, _} = Memory.remember("unstructured", opts ++ [group: "B"])
    assert {:error, :missing_summary_fields} = Memory.summarize({:group, "B"}, opts)
    assert text?(opts, "unstructured")
  end

  @tag :tmp_dir
  test "a dry run cannot destroy data, and a stale plan cannot apply", %{tmp_dir: root} do
    opts = open(root)
    order(opts, "A", "lagoon")
    {:ok, plan} = Memory.erase({:group, "A"}, opts ++ [dry_run: true])
    assert {:error, :use_plan_erase_partition} = Memory.erase_partition(opts ++ [dry_run: true])
    assert {:ok, partition_plan} = Memory.plan_erase_partition(opts)
    order(opts, "A", "pier")

    assert {:error, :stale_plan} =
             Memory.erase_partition(opts ++ [if_revision: partition_plan.revision])

    assert {:error, :stale_plan} =
             Memory.erase({:group, "A"}, opts ++ [if_revision: plan.revision])

    assert text?(opts, "lagoon")

    assert {:error, :explicit_scope_required} =
             Memory.erase({:group, "A"}, Keyword.delete(opts, :scope))

    assert {:ok, _} = Memory.erase_partition(opts ++ [sealed: false])
    refute text?(opts, "lagoon")
    order(opts, "A", "beach")
    assert {:ok, _} = Memory.erase_partition(opts)
    assert {:error, :partition_erased} = Memory.remember("new", opts)
  end

  @tag :tmp_dir
  test "the volatile engine includes knowledge, summary scheduling and reset without files", %{
    tmp_dir: root
  } do
    opts = open(root, storage: :memory)
    order(opts, "A", "anchorage")
    {:ok, due} = Memory.close_group("A", opts)
    assert {:ok, ^due} = Memory.close_group("A", opts)
    assert {:ok, :open} = Memory.reopen_group("A", opts)

    assert {:ok, _} =
             Memory.close_group(
               "A",
               opts ++ [closed_at: DateTime.add(DateTime.utc_now(), -2, :second)]
             )

    refute text?(opts, "anchorage")
    assert text?(opts, "catamaran")
    {:ok, _} = Memory.learn("navigation", opts)
    assert {:ok, [_ | _]} = Memory.search_knowledge("navigation", opts)
    assert {:ok, _} = Memory.compact_knowledge(opts)
    assert {:error, :volatile_storage} = Memory.evict(opts)
    assert {:ok, _} = Memory.erase_partition(opts)
    assert File.ls!(root) == []
    assert {:ok, %{degraded_sources: []}} = Memory.health(opts[:engine])
  end

  @tag :tmp_dir
  test "shorter per-write TTL covers cold memory, knowledge and a restart", %{tmp_dir: root} do
    opts = open(root)
    order(opts, "A", "harbour")
    {:ok, _} = Memory.remember("moonlight", opts ++ [ttl: 1])
    {:ok, _} = Memory.learn("starlight", opts ++ [ttl: 1])
    :ok = stop_supervised({Engine, Path.basename(root)})
    opts = open(root)
    refute text?(opts, "moonlight")
    assert {:ok, []} = Memory.search_knowledge("starlight", opts)
    refute inspect(records(opts), limit: :infinity) =~ "moonlight"
    assert text?(opts, "harbour")
  end

  @tag :tmp_dir
  test "the Engine deadline cannot be extended and is exclusive down to one millisecond", %{
    tmp_dir: root
  } do
    opts = open(root)
    before_write = DateTime.utc_now()
    {:ok, packet} = Memory.remember("departure", opts ++ [ttl: :infinity])
    expiry = packet.root.metadata.expires_at
    assert DateTime.diff(expiry, before_write, :millisecond) >= 60_000
    assert DateTime.diff(expiry, DateTime.utc_now(), :millisecond) <= 60_000
    refute Expiry.expired?(packet.root, DateTime.add(expiry, -1, :millisecond))
    assert Expiry.expired?(packet.root, expiry)
    assert Expiry.expired?(packet.root, DateTime.add(expiry, 1, :millisecond))
    assert text?(opts, "departure")
    assert Enum.any?(records(opts), &(&1.family == :moments and &1.metadata.expires_at == expiry))
  end

  @tag :tmp_dir
  test "transient standalone writes never enter the durable log", %{tmp_dir: root} do
    opts = open(root)
    {:ok, _} = Memory.remember("transient", opts ++ [persist?: false])
    assert text?(opts, "transient")
    refute inspect(records(opts), limit: :infinity) =~ "transient"
    :ok = stop_supervised({Engine, Path.basename(root)})
    refute text?(open(root), "transient")
  end

  @tag :tmp_dir
  test "a cold Engine resumes a verified replacement and abandons an unpublished one", %{
    tmp_dir: root
  } do
    opts = open(root)
    order(opts, "A", "lagoon")
    order(opts, "B", "harbour")

    fail = fn
      :after_summary_publish -> {:error, :interrupted}
      _ -> :ok
    end

    assert {:error, {:erasure_pending, _, :interrupted}} =
             Memory.summarize({:group, "A"}, opts ++ [failure_injector: fail])

    :ok = stop_supervised({Engine, Path.basename(root)})
    opts = open(root)
    refute text?(opts, "lagoon")
    assert text?(opts, "catamaran")

    fail = fn
      :before_summary_publish -> {:error, :interrupted}
      _ -> :ok
    end

    assert {:error, :interrupted} =
             Memory.summarize({:group, "B"}, opts ++ [failure_injector: fail])

    :ok = stop_supervised({Engine, Path.basename(root)})
    opts = open(root)
    assert text?(opts, "harbour")
    assert text?(opts, "catamaran")
    refute Enum.any?(records(opts), &(&1.family == :retention_jobs))
  end

  @tag :tmp_dir
  test "an expired source cannot be published by a slow summarizer", %{tmp_dir: root} do
    opts = open(root)
    root = order(opts ++ [ttl: 300], "A", "mooring")

    wait = fn
      :before_summary_publish ->
        delay = DateTime.diff(root.metadata.expires_at, DateTime.utc_now(), :millisecond)
        Process.sleep(max(delay + 2, 0))

      _ ->
        :ok
    end

    assert {:error, :expired_sources} =
             Memory.summarize({:group, "A"}, opts ++ [failure_injector: wait])

    refute text?(opts, "mooring")
    refute text?(opts, "catamaran")
  end

  @tag :tmp_dir
  test "background maintenance runs with no client reads", %{tmp_dir: root} do
    opts = open(root, store: :file, retention: [interval_ms: 20])
    {:ok, _} = Memory.remember("shortlived", opts ++ [ttl: 10])
    {:ok, r} = Engine.resolve(opts[:engine])
    path = r.config.data_root

    assert Enum.any?(1..150, fn _ ->
             Process.sleep(20)

             case SpectreMnemonic.Persistence.Store.File.replay(data_root: path) do
               {:ok, []} -> true
               _ -> false
             end
           end)
  end

  @tag :tmp_dir
  test "Stack runtime config reaches the selected Engine", %{tmp_dir: root} do
    runtime =
      start_supervised!(
        {StackRuntime,
         stack: Stack,
         packages: [
           mnemonic: [
             storage_id: "stack-ttl",
             data_root: root,
             storage: :memory,
             ttl: 30_000,
             limits: [max_moments_per_scope: 1]
           ]
         ]}
      )

    opts = [
      stack_runtime: runtime,
      agent: Agent,
      identity: %{subject: "alice"},
      spectre_server: true
    ]

    assert {:ok, _} = StackMemory.remember("skipper", opts)
    {:ok, resolved} = StackMemory.options(Agent, opts)
    engine = resolved[:engine]
    {:ok, r} = Engine.resolve(engine)
    assert r.config.ttl == 30_000
    assert r.config.storage == :memory
    key = Keyword.take(resolved, [:engine, :scope])
    assert text?(key, "skipper")
    assert length(Context.with(key, &Focus.moments/1)) <= 1
    assert File.ls!(root) == []
  end

  test "a Stack store declaration combines with the host's runtime Repo and TTL" do
    assert {:ok, [spec]} =
             StackRuntime.child_specs(PostgresStack,
               packages: [
                 mnemonic: [storage_id: "orders", store_opts: [repo: Example.Repo], ttl: 60_000]
               ]
             )

    assert {Engine, :start_link, [opts]} = spec.start
    assert opts[:store] == :postgres
    assert opts[:store_opts] == [repo: Example.Repo]
    assert opts[:storage_id] == "orders"
    assert opts[:ttl] == 60_000
  end

  @tag :tmp_dir
  test "an existing standalone Engine keeps its transient intake default", %{tmp_dir: root} do
    engine = start_supervised!({Engine, namespace: "old", storage_id: "old", data_root: root})
    opts = [engine: engine, scope: "a"]
    {:ok, _} = Memory.remember("unpromoted", opts)
    assert text?(opts, "unpromoted")
    refute inspect(records(opts), limit: :infinity) =~ "unpromoted"
  end

  test "incompatible configuration fails before boot and missing SQL dependencies have a remedy" do
    base = [namespace: "dev", storage_id: "dev"]

    assert {:error, :memory_storage_conflicts_with_store} =
             Engine.start_link(base ++ [storage: :memory, store: :postgres])

    assert {:error, {:unknown_store, :postgress, _}} =
             Engine.start_link(base ++ [store: :postgress])

    assert {:error, {:unknown_engine_options, [:ttll]}} = Engine.start_link(base ++ [ttll: 1000])
    assert {:error, :invalid_stores} = Engine.start_link(base ++ [stores: []])
    assert {:error, {:invalid_ttl, 0}} = Engine.start_link(base ++ [ttl: 0])

    assert {:error, :invalid_retention} =
             Engine.start_link(base ++ [retention: [summarize_after: 1]])

    unless Code.ensure_loaded?(Postgrex) do
      assert {:error, %Memory.StoreError{code: :missing_dependencies, hint: hint}} =
               Engine.start_link(base ++ [store: :postgres])

      assert hint =~ "postgrex"
      assert hint =~ "mix deps.get"
    end
  end
end
