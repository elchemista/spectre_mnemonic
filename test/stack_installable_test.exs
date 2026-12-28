defmodule SpectreMnemonic.StackInstallableTest.Store do
  @moduledoc false
end

defmodule SpectreMnemonic.StackInstallableTest.Stack do
  @moduledoc false

  use Spectre.Stack, id: :mnemonic_contract_stack

  install Spectre.Mnemonic, namespace: :support do
    store(SpectreMnemonic.StackInstallableTest.Store)
    isolate_by([:agent, :subject, :conversation, :flow, :task])
  end
end

defmodule SpectreMnemonic.StackInstallableTest.Agent do
  @moduledoc false

  use Spectre.Agent, stack: SpectreMnemonic.StackInstallableTest.Stack
end

defmodule SpectreMnemonic.StackInstallableTest.PartitionStack do
  @moduledoc false

  use Spectre.Stack, id: :mnemonic_partition_contract_stack

  install Spectre.Mnemonic, namespace: :support do
    isolate_by([:instance])
  end
end

defmodule SpectreMnemonic.StackInstallableTest.PartitionAgent do
  @moduledoc false

  use Spectre.Agent, stack: SpectreMnemonic.StackInstallableTest.PartitionStack
end

defmodule SpectreMnemonic.StackInstallableTest do
  use ExUnit.Case, async: true

  alias Spectre.AgentRef
  alias Spectre.Input
  alias Spectre.Mnemonic.Extension
  alias Spectre.Mnemonic.Memory
  alias Spectre.Server.Ref, as: ServerRef
  alias Spectre.Stack.Contract.V1
  alias Spectre.Stack.Definition
  alias Spectre.Stack.Installable
  alias Spectre.State
  alias Spectre.Subject
  alias SpectreMnemonic.StackInstallableTest.Agent
  alias SpectreMnemonic.StackInstallableTest.PartitionAgent
  alias SpectreMnemonic.StackInstallableTest.Stack, as: TestStack
  alias SpectreMnemonic.StackInstallableTest.Store

  test "installation rejects conflicting stores and invalid isolation before starting resources" do
    for {block, reason} <- [
          {quote(do: store(nil)), {:invalid_store, nil}},
          {quote(
             do:
               (
                 store(Store)
                 store(Store)
               )
           ), {:duplicate_declaration, :store}},
          {quote(do: isolate_by([])), {:invalid_isolate_by, :empty}},
          {quote(do: isolate_by(:subject)), {:invalid_isolate_by, :subject}},
          {quote(do: isolate_by([:unknown])), {:invalid_isolate_by, [:unknown]}},
          {quote(do: isolate_by([:subject, :subject])),
           {:duplicate_isolation_dimension, [:subject, :subject]}},
          {quote(
             do:
               (
                 isolate_by([:subject])
                 isolate_by([:agent])
               )
           ), {:duplicate_declaration, :isolate_by}}
        ] do
      assert {:error, ^reason} = Spectre.Mnemonic.compile([], block, __ENV__)
    end
  end

  test "erasure and identity adapters reject malformed host inputs before touching storage" do
    assert {:error, {:invalid_mnemonic_instance_ref, :invalid}} =
             Spectre.Mnemonic.erasure_plan(:invalid)

    assert {:error, {:invalid_mnemonic_instance_ref, :invalid}} =
             Spectre.Mnemonic.erase_instance(:invalid)

    instance = ServerRef.new(PartitionAgent, Subject.new("invalid-options"))

    for opts <- [:invalid, [:not_keyword]] do
      assert {:error, :invalid_mnemonic_erasure_options} =
               Spectre.Mnemonic.erasure_plan(instance, opts)

      assert {:error, :invalid_mnemonic_erasure_options} =
               Spectre.Mnemonic.erase_instance(instance, opts)
    end

    assert {:error, {:invalid_mnemonic_subject, _reason}} =
             Memory.options(Agent, subject: %Subject{id: nil})

    assert {:error, {:invalid_mnemonic_subject, _reason}} = Memory.options(Agent, subject: self())

    assert {:error, {:invalid_mnemonic_agent_ref, :invalid}} =
             Memory.options(Agent, agent_ref: :invalid)

    assert {:error, {:invalid_mnemonic_agent_ref, _reason}} =
             Memory.options(Agent, agent_ref: %AgentRef{schema_version: 1, id: nil})
  end

  test "publishes the versioned Mnemonic Stack contract" do
    assert {:ok, package} = V1.verify_installable(Spectre.Mnemonic)
    assert package.id == :mnemonic
    assert package.version == "0.2.3"
    assert package.contract == 1
    assert package.spectre == "~> 0.5.0"
    assert Version.match?("0.5.3", package.spectre)
    assert Version.match?(Spectre.version(), package.spectre)
    assert package.version == Mix.Project.config()[:version]
    assert package.provides == [{:service, :memory}]
    assert package.operations == []
    assert package.actions == []
    assert package.resources == [:engine]
    assert package.agent_extensions == [Extension]
    assert package.dsl == Spectre.Mnemonic
    assert is_binary(package.digest)
  end

  test "selecting the Stack installs the Mnemonic memory adapter and isolation" do
    assert {:ok, config} = Spectre.Mnemonic.config(Agent)
    assert config.store == Store
    assert Agent.__spectre_definition__().config[:mnemonic] == config
    assert Agent.__spectre_definition__().config[:memory] == Memory

    subject = Subject.new("subject-1")

    input =
      Input.new(%{
        text: "private cue",
        meta: %{task_id: "task-1"},
        source: %{
          kind: :beam,
          actor_id: "external-channel-user",
          conversation_id: "conversation-1"
        }
      })

    assert {:ok, opts} =
             Memory.options(Agent,
               input: input,
               state: %State{conversation_id: "conversation-1"},
               agent: Agent,
               subject: subject,
               flow: :support
             )

    assert opts[:namespace] == "support"
    assert opts[:subject] == subject
    assert opts[:subject_id] == subject.id

    assert opts[:scope] ==
             {:spectre,
              [
                agent: Agent,
                subject: Subject.key(subject),
                conversation: "conversation-1",
                flow: :support,
                task: "task-1"
              ]}

    assert get_in(opts, [:persistent_memory, :stores]) == [
             [id: :spectre_stack, adapter: Store, role: :primary]
           ]
  end

  test "Server isolation uses only authenticated identity for subject, conversation and task" do
    input = Input.new(%{text: "test", meta: %{task_id: "untrusted"}})
    identity = %{subject: "alice", conversation: "one", task: "task"}

    options = [
      spectre_server: true,
      input: input,
      flow: :support,
      agent: Agent,
      subject: "fallback",
      conversation: "fallback",
      task: "fallback"
    ]

    assert {:ok, opts} = Memory.options(Agent, [identity: identity] ++ options)
    assert opts[:subject_id] == "alice"
    assert opts[:conversation] == "one"
    assert opts[:task] == "task"

    assert {:error, :mnemonic_canonical_subject_required} =
             Memory.options(Agent, [identity: %{}] ++ options)

    for field <- [:task, :conversation] do
      partial = Map.delete(identity, field)

      assert {:error, {:mnemonic_isolation_dimension_required, ^field}} =
               Memory.options(Agent, [identity: partial] ++ options)
    end
  end

  test "subject isolation fails closed instead of inferring Input.Source.actor_id" do
    input =
      Input.new(%{
        text: "private cue",
        source: %{
          kind: :beam,
          actor_id: "external-channel-user",
          conversation_id: "shared-conversation"
        }
      })

    assert {:error, :mnemonic_canonical_subject_required} =
             Memory.options(Agent,
               input: input,
               state: %State{conversation_id: "shared-conversation"},
               agent: Agent
             )
  end

  test "nil Subject fails closed without escaping the adapter contract" do
    assert {:error, :mnemonic_canonical_subject_required} =
             Memory.options(Agent,
               agent: Agent,
               subject: nil
             )
  end

  test "every configured isolation dimension must resolve to a concrete value" do
    assert {:error, {:mnemonic_isolation_dimension_required, :flow}} =
             Memory.options(Agent,
               agent: Agent,
               subject: Subject.new("account-42"),
               conversation: "conversation-42",
               task: "task-42"
             )
  end

  test "linked channels share only the explicitly supplied canonical Subject scope" do
    subject = Subject.new("account-42")

    telegram =
      Input.new(%{
        text: "telegram",
        source: %{kind: :beam, actor_id: "telegram-user", conversation_id: "telegram-chat"}
      })

    whatsapp =
      Input.new(%{
        text: "whatsapp",
        source: %{kind: :beam, actor_id: "whatsapp-user", conversation_id: "whatsapp-chat"}
      })

    assert {:ok, telegram_opts} =
             Memory.options(Agent,
               input: telegram,
               state: %State{conversation_id: "conversation"},
               agent: Agent,
               subject: subject,
               conversation: "linked-logical-thread",
               flow: :linked,
               task: "linked-task"
             )

    assert {:ok, whatsapp_opts} =
             Memory.options(Agent,
               input: whatsapp,
               state: %State{conversation_id: "conversation"},
               agent: Agent,
               subject: subject,
               conversation: "linked-logical-thread",
               flow: :linked,
               task: "linked-task"
             )

    assert telegram_opts[:subject] == subject
    assert whatsapp_opts[:subject] == subject
    assert telegram_opts[:scope] == whatsapp_opts[:scope]

    assert {:ok, other_subject_opts} =
             Memory.options(Agent,
               input: telegram,
               state: %State{conversation_id: "conversation"},
               agent: Agent,
               subject: Subject.new("account-99"),
               conversation: "linked-logical-thread",
               flow: :linked,
               task: "linked-task"
             )

    refute other_subject_opts[:scope] == telegram_opts[:scope]
  end

  test "AgentRef and the current input conversation isolate AgentServer memory" do
    subject = Subject.new("account-42")
    first_ref = AgentRef.new(Agent, id: "logical-agent-one")
    second_ref = AgentRef.new(Agent, id: "logical-agent-two")

    first_input =
      Input.new(%{
        text: "first",
        source: %{kind: :beam, actor_id: "user", conversation_id: "current-first"}
      })

    second_input =
      Input.new(%{
        text: "second",
        source: %{kind: :beam, actor_id: "user", conversation_id: "current-second"}
      })

    assert {:ok, first_opts} =
             Memory.options(Agent,
               input: first_input,
               state: %State{conversation_id: "stale-instance-base"},
               agent: Agent,
               subject: subject,
               flow: :agent_ref,
               task: "agent-ref-task",
               run_metadata: %{agent_ref: first_ref}
             )

    assert {:ok, second_conversation_opts} =
             Memory.options(Agent,
               input: second_input,
               state: %State{conversation_id: "stale-instance-base"},
               agent: Agent,
               subject: subject,
               flow: :agent_ref,
               task: "agent-ref-task",
               run_metadata: %{agent_ref: first_ref}
             )

    assert {:ok, second_agent_opts} =
             Memory.options(Agent,
               input: first_input,
               state: %State{conversation_id: "stale-instance-base"},
               agent: Agent,
               subject: subject,
               flow: :agent_ref,
               task: "agent-ref-task",
               run_metadata: %{agent_ref: second_ref}
             )

    {:spectre, first_partition} = first_opts[:scope]

    assert first_opts[:agent_ref] == first_ref
    assert Keyword.fetch!(first_partition, :agent) == AgentRef.key(first_ref)
    assert Keyword.fetch!(first_partition, :conversation) == "current-first"
    refute first_opts[:scope] == second_conversation_opts[:scope]
    refute first_opts[:scope] == second_agent_opts[:scope]
  end

  test "authoritative AgentRef rejects caller partition overrides" do
    authoritative = AgentRef.new(Agent, id: "authoritative-agent")
    supplied = AgentRef.new(Agent, id: "caller-override")

    assert {:error, :mnemonic_agent_ref_mismatch} =
             Memory.options(Agent,
               agent: Agent,
               subject: Subject.new("account"),
               agent_ref: supplied,
               run_metadata: %{agent_ref: authoritative}
             )

    foreign = AgentRef.from_id("foreign", definition: String, version: 1)

    assert {:error, {:mnemonic_agent_ref_definition_mismatch, String, Agent}} =
             Memory.options(Agent,
               agent: Agent,
               subject: Subject.new("account"),
               run_metadata: %{agent_ref: foreign}
             )
  end

  test "AgentServer partition is stable across Definition and Stack source hint changes" do
    subject = Subject.new("account-42")

    old_agent_ref =
      AgentRef.from_id("stable-agent",
        definition: PartitionAgent,
        version: 1,
        stack_digest: String.duplicate("a", 64)
      )

    new_agent_ref =
      AgentRef.from_id("stable-agent",
        definition: PartitionAgent,
        version: 2,
        stack_digest: String.duplicate("b", 64)
      )

    old_instance = ServerRef.new(old_agent_ref, subject)
    new_instance = ServerRef.new(new_agent_ref, subject)

    assert old_instance.key == new_instance.key

    assert {:ok, old_opts} =
             Memory.options(PartitionAgent,
               agent: PartitionAgent,
               subject: subject,
               agent_ref: old_agent_ref
             )

    assert {:ok, new_opts} =
             Memory.options(PartitionAgent,
               agent: PartitionAgent,
               subject: subject,
               agent_ref: new_agent_ref
             )

    assert old_opts[:scope] == new_opts[:scope]

    assert old_opts[:scope] ==
             {:spectre, [instance: {old_instance.schema_version, old_instance.key}]}
  end

  test "AgentServer partitions separate Subjects and require an explicit Subject" do
    first = ServerRef.new(PartitionAgent, Subject.new("account-42"))
    second = ServerRef.new(PartitionAgent, Subject.new("account-99"))

    assert {:ok, first_opts} =
             Memory.options(PartitionAgent,
               agent: PartitionAgent,
               subject: first.subject,
               agent_ref: first.agent_ref
             )

    assert {:ok, second_opts} =
             Memory.options(PartitionAgent,
               agent: PartitionAgent,
               subject: second.subject,
               agent_ref: second.agent_ref
             )

    refute first_opts[:scope] == second_opts[:scope]

    assert {:error, {:mnemonic_isolation_dimension_required, :instance}} =
             Memory.options(PartitionAgent, agent: PartitionAgent)

    assert {:error, {:mnemonic_isolation_dimension_required, :instance}} =
             Memory.options(PartitionAgent,
               agent: PartitionAgent,
               run_metadata: %{agent_ref: AgentRef.new(PartitionAgent)}
             )
  end

  test "compiles store and isolation declarations into immutable installation data" do
    definition = Spectre.Stack.definition(TestStack)

    assert {:ok, installation} = Definition.installation(definition, :mnemonic)

    assert installation.config == %{
             options: [namespace: :support],
             store: Store,
             isolate_by: [:agent, :subject, :conversation, :flow, :task],
             stack_owner: SpectreMnemonic.StackInstallableTest.Stack
           }

    assert installation.resources == [:engine]
    assert installation.operations == []
    assert installation.actions == []

    assert {:ok, [{:engine, child_spec}]} =
             Installable.child_specs(installation, data_root: "stack-memory")

    assert %{start: {SpectreMnemonic.Engine, :start_link, [engine_opts]}} = child_spec

    assert engine_opts[:namespace] == "support"
    assert engine_opts[:data_root] == "stack-memory"
    assert is_binary(engine_opts[:storage_id])
    refute String.contains?(engine_opts[:storage_id], definition.digest)
    assert is_binary(installation.digest)
  end

  test "resolves the declared memory service and Engine resource" do
    assert {:ok, memory_ref} = Spectre.Stack.resolve(TestStack, :service, :memory)
    assert memory_ref.package == :mnemonic

    assert {:ok, engine_ref} = Spectre.Stack.resolve(TestStack, :resource, :engine)
    assert engine_ref.package == :mnemonic
    assert engine_ref.installation == :mnemonic

    assert {:error, {:unknown_stack_capability, :resource, :memory}} =
             Spectre.Stack.resolve(TestStack, :resource, :memory)
  end

  test "Stack Runtime supervises the Engine and the adapter resolves it by name or PID" do
    root =
      Path.join(
        System.tmp_dir!(),
        "mnemonic-stack-runtime-#{System.unique_integer([:positive])}"
      )

    runtime_name = __MODULE__.Runtime

    runtime =
      start_supervised!(%{
        id: {Spectre.Stack.Runtime, runtime_name},
        start:
          {Spectre.Stack.Runtime, :start_link,
           [TestStack, [name: runtime_name, packages: [mnemonic: [data_root: root]]]]},
        type: :supervisor
      })

    on_exit(fn -> File.rm_rf(root) end)

    assert {:ok, resource_ref} = Spectre.Stack.resolve(TestStack, :resource, :engine)
    assert {:ok, engine} = Spectre.Stack.Runtime.resolve(runtime, resource_ref)
    assert {:ok, _engine_runtime} = SpectreMnemonic.Engine.resolve(engine)

    input =
      Input.new(%{
        text: "runtime memory",
        source: %{kind: :beam, conversation_id: "runtime-conversation"},
        meta: %{task_id: "runtime-task"}
      })

    for reference <- [runtime_name, runtime] do
      assert {:ok, opts} =
               Memory.options(Agent,
                 agent: Agent,
                 stack_runtime: reference,
                 input: input,
                 subject: Subject.new("runtime-subject"),
                 flow: :runtime,
                 task: "runtime-task"
               )

      assert opts[:engine] == engine
      refute Keyword.has_key?(opts, :persistent_memory)
    end
  end

  test "package erasure adapter plans and erases an AgentServer Engine partition" do
    root =
      Path.join(
        System.tmp_dir!(),
        "mnemonic-instance-erasure-#{System.unique_integer([:positive])}"
      )

    runtime_name = __MODULE__.InstanceRuntime

    _runtime =
      start_supervised!(%{
        id: {Spectre.Stack.Runtime, runtime_name},
        start:
          {Spectre.Stack.Runtime, :start_link,
           [
             SpectreMnemonic.StackInstallableTest.PartitionStack,
             [name: runtime_name, packages: [mnemonic: [data_root: root]]]
           ]},
        type: :supervisor
      })

    on_exit(fn -> File.rm_rf(root) end)

    instance = ServerRef.new(PartitionAgent, Subject.new("erasure-subject"))

    assert {:ok, memory_opts} =
             Memory.options(PartitionAgent,
               agent: PartitionAgent,
               stack_runtime: runtime_name,
               subject: instance.subject,
               agent_ref: instance.agent_ref
             )

    assert {:ok, _memory} =
             SpectreMnemonic.remember(
               "instance data to erase",
               Keyword.put(memory_opts, :persist?, true)
             )

    assert {:ok, plan} =
             Spectre.Mnemonic.erasure_plan(instance, stack_runtime: runtime_name)

    assert plan.supported?
    assert plan.scope == {:spectre, [instance: {instance.schema_version, instance.key}]}

    assert {:ok, report} =
             Spectre.Mnemonic.erase_instance(instance, stack_runtime: runtime_name)

    assert report.marker_id

    assert {:error, :partition_erased} =
             SpectreMnemonic.remember(
               "must stay erased",
               Keyword.put(memory_opts, :persist?, true)
             )
  end

  test "logical operation identity gives stable operation IDs and missing IDs use UUIDv7" do
    instance = ServerRef.new(PartitionAgent, Subject.new("operation-subject"))

    assert {:ok, first} =
             Memory.options(PartitionAgent,
               agent: PartitionAgent,
               subject: instance.subject,
               agent_ref: instance.agent_ref,
               run_id: "run-42",
               step_id: "step-7"
             )

    assert {:ok, retry} =
             Memory.options(PartitionAgent,
               agent: PartitionAgent,
               subject: instance.subject,
               agent_ref: instance.agent_ref,
               run_id: "run-42",
               step_id: "step-7"
             )

    assert first[:operation_id] == retry[:operation_id]
    assert String.starts_with?(first[:operation_id], "spectre-op-")

    assert {:ok, generated_a} =
             Memory.options(PartitionAgent,
               agent: PartitionAgent,
               subject: instance.subject,
               agent_ref: instance.agent_ref
             )

    assert {:ok, generated_b} =
             Memory.options(PartitionAgent,
               agent: PartitionAgent,
               subject: instance.subject,
               agent_ref: instance.agent_ref
             )

    refute generated_a[:operation_id] == generated_b[:operation_id]
    assert generated_a[:operation_id] =~ ~r/^[0-9a-f]{8}-[0-9a-f]{4}-7/
  end

  test "extension defaults and malformed Stack configuration have closed outcomes" do
    assert Extension.id() == :mnemonic
    assert Extension.api_version() == 1

    assert {:ok, defaults} = Extension.compile(__MODULE__, namespace: :default)
    assert defaults == %{options: [namespace: :default], store: nil, isolate_by: []}

    assert {:ok, %{store: Store} = compiled} =
             Extension.compile(__MODULE__, stack_config: %{store: Store})

    assert Extension.agent_config(compiled) == [
             mnemonic: compiled,
             memory: Memory
           ]

    assert {:error, {:invalid_mnemonic_stack_config, :invalid}} =
             Extension.compile(__MODULE__, stack_config: :invalid)
  end
end
