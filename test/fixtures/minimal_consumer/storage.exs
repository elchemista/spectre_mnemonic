alias SpectreMnemonic, as: Memory

root = System.fetch_env!("MNEMONIC_SMOKE_ROOT")
config = [namespace: "smoke", storage_id: "smoke", data_root: root]
{:ok, engine} = Memory.Engine.start_link(config ++ [store: :file, ttl: 60_000])
target = [engine: engine, scope: "alice"]

case System.argv() do
  ["write"] ->
    {:error, %Memory.StoreError{code: :missing_dependencies}} =
      Memory.Engine.start_link(config ++ [store: :postgres])

    {:ok, ram} =
      Memory.Engine.start_link(
        storage_id: "volatile",
        namespace: "demo",
        storage: :memory,
        data_root: "/dev/null"
      )

    {:ok, _} = Memory.remember("marina", engine: ram, scope: "a")
    {:ok, [_ | _]} = Memory.search("marina", engine: ram, scope: "a")
    {:ok, _} = Memory.remember("anchorage", target ++ [group: "order"])
    {:ok, _} = Memory.learn("dock", target ++ [group: "order"])

  ["read"] ->
    {:ok, [_ | _]} = Memory.search("anchorage", target)
    {:ok, [_ | _]} = Memory.search_knowledge("dock", target)
    {:ok, %{verified?: true}} = Memory.erase({:group, "order"}, target)
    {:ok, []} = Memory.search_knowledge("dock", target)
end
