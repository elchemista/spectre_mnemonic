alias SpectreMnemonic, as: Memory
{:ok, _} = Fixture.Repo.start_link()

opts = [
  namespace: "test",
  store: :postgres,
  store_opts: [repo: Fixture.Repo],
  data_root: "/dev/null",
  ttl: 60_000,
  retention: [summarizer: {:fields, [:boat]}]
]

{:ok, p} = Memory.Engine.start_link([storage_id: "one"] ++ opts)
{:ok, q} = Memory.Engine.start_link([storage_id: "two"] ++ opts)
alice = [engine: p, scope: "alice"]
bob = [engine: p, scope: "bob"]
other = [engine: q, scope: "alice"]

save = fn target, text ->
  {:ok, _} =
    Memory.remember(
      text,
      target ++ [group: "itinerary", operation_id: "booking", metadata: %{boat: "catamaran"}]
    )
end

has = fn target, text ->
  {:ok, hits} = Memory.search(text, target)
  Enum.any?(hits, &String.contains?(&1.record.text, text))
end

case System.argv() do
  ["write"] ->
    save.(alice, "lagoon")
    save.(bob, "cove")
    save.(other, "island")
    {:ok, _} = Memory.learn("Navigation checklist", alice)
    {:ok, _} = Memory.learn("Dock details", alice ++ [group: "itinerary"])
    {:ok, _} = Memory.remember("shortlived", alice ++ [ttl: 1])

  ["read"] ->
    true = has.(alice, "lagoon")
    false = has.(alice, "shortlived")
    false = has.(bob, "lagoon")
    {:ok, [_ | _]} = Memory.search_knowledge("navigation", alice)

    fail = fn
      :after_summary_publish -> {:error, :interrupted}
      _ -> :ok
    end

    {:error, {:erasure_pending, _, :interrupted}} =
      Memory.summarize(
        {:group, "itinerary"},
        alice ++ [originals: :replace, failure_injector: fail]
      )

    # Inspect the database without triggering recovery via the Engine.
    {:ok, runtime} = Memory.Engine.resolve(p)
    store = hd(runtime.config.persistent_memory[:stores])[:opts]

    {:ok, frames} =
      Memory.Persistence.Store.Postgres.replay(Keyword.put(store, :retention_scope, "alice"))

    false =
      Enum.any?(frames, fn {_, _, r} -> r.family == :moments and r.payload.text == "lagoon" end)

    true =
      Enum.any?(frames, fn {_, _, r} ->
        r.family == :moments and r.payload.kind == :group_summary
      end)

    {:ok, events} =
      Memory.Persistence.Store.Postgres.knowledge_frames(
        Keyword.put(store, :retention_scope, "alice")
      )

    false = inspect(events, limit: :infinity) =~ "Dock details"

  ["resume"] ->
    {:ok, [_ | _]} = Memory.search_knowledge("navigation", alice)
    true = has.(alice, "catamaran")
    false = has.(alice, "lagoon")
    {:ok, %{verified?: true}} = Memory.erase({:group, "itinerary"}, alice)
    false = has.(alice, "catamaran")
    {:ok, _} = Memory.erase_partition(alice ++ [sealed: false])
    {:ok, []} = Memory.search_knowledge("navigation", alice)
    true = has.(bob, "cove")
    true = has.(other, "island")

    pg = Memory.Persistence.Store.Postgres

    stores = [
      [id: :main, adapter: pg, role: :primary, opts: [repo: Fixture.Repo]],
      [
        id: :copy,
        adapter: pg,
        role: :replica,
        opts: [repo: Fixture.Repo, schema: "yacht", table_prefix: "booking"]
      ]
    ]

    replicated =
      opts
      |> Keyword.drop([:store, :store_opts])
      |> Keyword.merge(storage_id: "copies", stores: stores)

    {:ok, engine} = Memory.Engine.start_link(replicated)
    customer = [engine: engine, scope: "replicated"]
    save.(customer, "regatta")
    {:ok, _} = Memory.summarize({:group, "itinerary"}, customer ++ [originals: :replace])
    {:ok, rt} = Memory.Engine.resolve(engine)
    copy = List.last(rt.config.persistent_memory[:stores])[:opts]

    true =
      Enum.any?(1..100, fn _ ->
        {:ok, frames} = pg.replay(copy)
        Process.sleep(10)

        Enum.any?(frames, fn {_, _, r} ->
          r.family == :moments and r.payload.kind == :group_summary
        end)
      end)

    {:ok, frames} = pg.replay(copy)
    false = inspect(frames, limit: :infinity) =~ "regatta"
    {:ok, %{verified?: true}} = Memory.erase({:group, "itinerary"}, customer)
    {:ok, []} = pg.replay(copy)

    Supervisor.stop(engine)
    Supervisor.stop(p)
    Supervisor.stop(q)
    Supervisor.stop(Fixture.Repo)

    {:error, %Memory.StoreError{code: :repo_not_started}} =
      Memory.Engine.start_link([storage_id: "stopped"] ++ opts)
end
