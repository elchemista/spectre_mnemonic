# Storage and retention

Mnemonic 0.2.3 supports local files, PostgreSQL and volatile Engines. The application owns the identity, the order system and the database connection. Give each active Engine its own stable `storage_id`. One Engine owns its storage at a time, including across nodes.

## Spectre 0.5

```elixir
defmodule YAT.Stack do
  use Spectre.Stack

  install Spectre.Mnemonic, automatic: false do
    store :postgres
    isolate_by [:agent, :subject]
  end
end

children = [
  YAT.Repo,
  {Spectre.Stack.Runtime,
   stack: YAT.Stack,
   name: YAT.CustomerRuntime,
   packages: [
     mnemonic: [
       storage_id: "yat-customers",
       store_opts: [repo: YAT.Repo],
       ttl: :timer.hours(24 * 90),
       retention: [
         summarize_after: :timer.hours(24 * 7),
         summarizer: {:fields, [:boat_type, :skipper]},
         originals: :replace
       ],
       limits: [max_moments_per_scope: 500]
     ]
   ]}
]
```

Pass the children to your supervisor. Keep a single existing Repo if the application already supervises one. To select a different backend for each runtime, omit the `store` declaration and use `store: :postgres`, `store: :file` or `storage: :memory` in the package options. A role is selected by the host. A tool cannot choose a tenant, group, Engine or expiry.

The [runnable order example](../example/orders.exs) starts a File-backed Stack with two customers. It calls `Spectre.summon/1` twice, checks the same PID and asks the agent about an order through its scoped search tool. Run it from a checkout using `MIX_ENV=test mix run example/orders.exs`.

## Standalone

```elixir
{SpectreMnemonic.Engine,
 name: YAT.Memory,
 storage_id: "yat-customers",
 namespace: "yat",
 store: :postgres,
 store_opts: [repo: YAT.Repo],
 ttl: :timer.hours(24 * 90),
 retention: [summarize_after: :timer.hours(24 * 7),
             summarizer: {:fields, [:boat_type, :skipper]}, originals: :replace]}
```

The same options apply to an explicitly supervised Engine. Existing Engines without new options retain their previous write defaults. Setting `storage`, `store`, `ttl` or `retention` makes standalone intake write through to the selected store by default. Pass `persist?: false` for transient standalone writes. Records have no automatic expiry unless a finite TTL is set. `storage: :memory` uses an in-memory event log and active indexes. Stopping its Engine discards all history. The moment limit bounds active moments. Size the event history separately with a finite TTL. No SQL driver is needed for memory or File.

## PostgreSQL installation

The native adapter uses a running Ecto Repo configured with `Ecto.Adapters.Postgres`. Only the host needs the dependencies. Add missing entries to the application's dependencies and run `mix deps.get`.

```elixir
[
  {:ecto_sql, "~> 3.14"},
  {:postgrex, "~> 0.23.1"}
]
```

Create a Repo with `mix ecto.gen.repo -r YAT.Repo` if needed. Configure it, register it in `:ecto_repos` and provision the database. From the host project run the following commands.

```sh
mix spectre_mnemonic.gen.migration -r YAT.Repo --dry-run
mix spectre_mnemonic.gen.migration -r YAT.Repo
mix ecto.migrations -r YAT.Repo
mix ecto.migrate -r YAT.Repo
mix spectre_mnemonic.doctor -r YAT.Repo --format json
```

Review and commit the generated migration in the host. Ecto applies every pending migration for that Repo. Use the application's existing migrator in releases. Generation needs no live database. Repeated generation reports the existing file. For a pre-existing custom schema, pass `--schema yacht --table-prefix booking` to both Mnemonic tasks and the matching `schema: "yacht", table_prefix: "booking"` to `store_opts`. The generator also accepts `--path`. The schema defaults to `public`, the prefix to `mnemonic`, and `query_timeout` to 15,000 ms.

The read-only doctor checks the connection, migration version, required tables, columns, indexes and grants. If `missing_dependencies` appears, install only the listed dependencies in the host. If the Repo itself cannot compile, install the dependencies before running the tasks. For `repo_not_started`, check supervision order. For `migration_pending`, use the existing migration. Errors expose a stable `code`, `message`, `hint` and `retryable?` on `SpectreMnemonic.StoreError`. The Engine never creates tables on startup or falls back to local files. The initial rollback refuses a nonempty log.

The adapter stores compressed, versioned binary envelopes with partition, sequence, group and expiry indexes. Keep application-defined atoms used in stored values available when booting a fresh VM. Prefer strings for customer data. Search uses the existing Mnemonic index. No SQL extension is required. Run `bash test/fixtures/postgres/run.sh` with PostgreSQL tools installed to exercise an isolated database and three separate VMs.

## Manage one customer's orders

```elixir
target = [engine: YAT.Memory, scope: {:customer, "tenant-1/customer-42"}]
group = "order-787"
{:ok, packet} = SpectreMnemonic.remember("Requested a later departure",
  target ++ [group: group, kind: :order_note,
             metadata: %{boat_type: "catamaran", skipper: true}])
{:ok, due} = SpectreMnemonic.close_group(group, target)
```

For a Spectre Stack, resolve `target` with `Spectre.Mnemonic.Memory.options/2` as in the example. Use the same authenticated identity and agent reference as at write time. Keep preferences that should survive removal of an order outside its group.

| Host action | Call |
| --- | --- |
| Cancel scheduled summarization | `SpectreMnemonic.reopen_group(group, target)` |
| Summarize and keep details | `SpectreMnemonic.summarize({:group, group}, target ++ [originals: :keep])` |
| Keep only the verified summary | `SpectreMnemonic.summarize({:group, group}, target ++ [originals: :replace])` |
| Evict recoverable moments from RAM | `SpectreMnemonic.evict(target)` |
| Erase a root memory and its derivatives | `SpectreMnemonic.erase({:memory, packet.root.id}, target)` |
| Preview a partition reset | `SpectreMnemonic.plan_erase_partition(target)` |
| Erase and accept new memories | `SpectreMnemonic.erase_partition(target ++ [sealed: false])` |
| Erase and block future writes | `SpectreMnemonic.erase_partition(target ++ [sealed: true])` |

For a selective erasure, review the content-free preview before passing the revision back in the authorized action.

```elixir
{:ok, plan} = SpectreMnemonic.erase({:group, group}, target ++ [dry_run: true])
{:ok, report} = SpectreMnemonic.erase({:group, group}, target ++ [if_revision: plan.revision])
```

A stale plan returns `{:error, :stale_plan}`. Use `if_revision` on partition erasure with the revision from `plan_erase_partition/1`. Never use `dry_run` with `erase_partition/1`. The latter performs physical removal on older releases. Keep destructive calls in trusted host code. A pending cleanup returns an operation ID and can resume from its journal. After an interrupted replacement, a committed summary triggers retirement of the original records. An unpublished summary leaves the originals in place. PostgreSQL commits the replacement moment and source deletions in the same transaction. The scope covers Mnemonic's live storage. The host manages previous chat state, exports, backups and external systems separately.

## Lifetime and failure behavior

* `ttl` is a positive duration in milliseconds or `:infinity`. A write may shorten it. Reading or summarizing cannot renew it. `valid_until` describes factual validity independently. Reconfiguring the Engine does not retroactively date historical data.
* The retention worker scans due partitions every minute by default. Change `interval_ms` and `batch_size` in `retention` to tune it. Accessing a due partition also runs cleanup before the operation. Large File logs may increase latency. Inspect `SpectreMnemonic.health(engine)` for maintenance counts and lag.
* `close_group/2` accepts a confirmed `closed_at: DateTime.t()`. Without a close event, the hard deadline still applies. The field summarizer selects allowed scalar fields from the latest root. A custom `SpectreMnemonic.Persistence.Compact.Adapter` may return `{:ok, %{text: text}}` from `compact/2` for `mode: :group`. Missing or invalid summaries leave originals intact until expiry. The default `originals` is `:keep`. Use `:replace` only if loss of detail is intentional.
* For lossless storage keep the compressed envelopes and omit summarization. Physical compaction reclaims obsolete records. `forget/2` hides active memory and records its lifecycle state. Use verified erasure to remove stored content.
* Choose a stable order key from the authorized order service. Read live financial, itinerary and status information from that service. A memory is context for the question. Changing the store does not copy existing data. Verify a separate transfer of records, knowledge and erasure markers before switching over.
