# Migrating Mnemonic to Spectre core 0.5

This guide covers integration with Spectre `~> 0.5.0`. Install the compatible
package versions shown in the [README](../README.md), then follow the ownership
and callback changes below. Satellite versions remain independent of core.

## What changes from core 0.3

| Concern | Existing 0.3 application | Core 0.5 application |
| --- | --- | --- |
| Installation | Stack package configuration | Same package registration with `Spectre.Integration` |
| Recognition | Flows and route strategies | Agent keeps declaration-only routes and classifiers |
| Application behavior | Flow bodies / Instance and Run continuation | `Spectre.Server` callbacks and queued commands |
| Tool entry | Direct call or Action provider | `call_tool/4` schedules a named operation from the Agent's Stack |
| Results | Immediate value or Invocation resumption | `handle_result(tag, result, ctx)` after worker result acquisition |
| Effects | Legacy application policies | Automatic AgentServer GAM lifecycle and registered effect adapter |
| Durability | Legacy Run/Instance projection | Server checkpoint, inbox/outbox and typed portable results |

The migration does **not** remove `SpectreMnemonic.Engine` and the direct signal/remember/recall/search APIs. Direct calls do not acquire
Server semantics merely because the package is installed. Keep standalone
workflows explicitly caller-owned. Historical examples remain in
[the legacy guide](LEGACY_0_3.md).

## Server callbacks

Select the Stack with `use Spectre.Agent, stack: MyApp.AI, server: MyApp.Server`.
Return the context produced by `call_tool/4`. The result arrives later through
`handle_result/3` using its `on_result:` tag. Keep process handles outside durable
arguments and assigns. See the [core tool guide](https://github.com/elchemista/spectre/blob/main/docs/STACK_TOOLS.md).

If you were using the early 0.4 generated `mnemonic/3` helper, replace
`mnemonic(ctx, {:recall, cue}, on_result: :recalled)` with
`call_tool(ctx, {:mnemonic, :recall}, %{cue: cue}, on_result: :recalled)`.
Keep `tools:` on `use Spectre.Server` only when another installed package needs it.

## Choose automatic or explicit memory

`automatic: true` recalls before a turn and persists committed turns. For explicit save
consent, install `automatic: false`: the Engine remains installed, but neither
automatic recall nor implicit ingestion runs. Use the scoped `:recall` call
shown above and bind `remember` explicitly to a host GAM operation.

`isolate_by([:subject])` belongs inside the installation block. Passing
`isolate_by: [:subject]` as an installation option does not declare isolation.
Use a canonical `Spectre.Subject`; the library does not infer identity from an
email address or sender handle. `:instance` refers to the legacy Instance key
and should not be copied into a new AgentServer without deliberately supplying
that compatibility identity.

## Expanded operation catalogue

The integration exposes nine explicit read operations and thirteen
host-bindable writes. Start with `call_tool(ctx, {:mnemonic, :search},
%{cue: cue, options: [limit: 5]}, on_result: :found)` for flat active/durable results, and `:recall` for a
context packet. See the [operation table and option placement](AGENT_SERVER.md#choosing-a-memory-operation).
No additional imports or package-specific macros are needed.

Read helpers now disable reinforcement and secret reveal. Saving, learning,
forgetting and maintenance remain distinct governed operations. Recompile the
Stack and Server together after changing descriptors; review existing checkpoints
instead of bypassing the immutable tool-contract mismatch.

## Authenticated partition

The callback's tool request contains the observation, not authority. Configure
`identity` at AgentServer startup, provide the Stack runtime and allow the
registered memory operation. Spectre freezes the complete authenticated partition
and normalized arguments in the Candidate. After admission, its registered effect
adapter reconstructs the same execution identity from that committed material.

For `:conversation` isolation, provide the conversation identifier in trusted
identity as well. The model cannot replace subject, conversation or runtime name.
Missing Stack runtime or required partition fails before writing; explicit tools
do not silently use DefaultEngine. Direct legacy `Memory` calls retain their
compatibility behavior.

The adapter projects its result before building GAM evidence. Command identity
is forwarded as `operation_id`, enabling correlation with the persisted batch.
This is not full-ingestion idempotency: reconciliation is still required after
an ambiguous acknowledgement.

## Portable results and engine migration

Recall returns `{:ok, packet_map}` to the Server. New helpers intentionally do
not return native packets: fields are explicitly allowed by record type; unknown
record types fail closed, timestamps are ISO strings and secrets stay locked.
Raw input, arbitrary record metadata, vectors and encryption material are absent.
Standalone calls keep their native structs and full documented APIs.

This branch retains Mnemonic Engine 0.2. Applications migrating the old global
engine also need [the separate Engine 0.2 migration](MIGRATING_TO_0_2.md). Do not
reuse one `storage_id` from multiple active writers or silently change partitions
while expecting the same memory corpus.


## Migration checklist

1. Pin compatible core and package feature revisions; keep the old dependency
   lockfile available for rollback.
2. Separate Stack installation, Agent routes and Server callbacks.
3. Replace legacy flow effects with scoped `call_tool/4` commands and result handlers;
   retain direct APIs only where caller-owned execution is intentional.
4. Configure named resources and trusted identity required by the package.
5. Configure allowed operations and confirmation in AgentServer; use
   `handle_action/2` for business checks. Spectre constructs GAM records and runs
   the registered executor only after admission.
6. Test refused, uncertain and interrupted paths as well as successful results;
   verify portable snapshots before deploying existing conversations.
7. Review checkpoint/installation changes explicitly; never replay a potentially
   executed effect just to work around a migration error.

## Reusable Activity servers

The same helper works in a mounted Activity Server. Configure GAM on the root;
the mount's `governed:` references restrict its effect operations. Activities share
the root Domain while keeping their own state and checkpoints. See the
[Activity guide](https://github.com/elchemista/spectre/blob/main/docs/ACTIVITY_MOUNTS.md) for setup and consent routing.
