defmodule Spectre.Mnemonic.ServerToolTest.Agent do
  @moduledoc false
  use Spectre.Agent, stack: Spectre.Mnemonic.ServerToolTest.Stack
end

defmodule Spectre.Mnemonic.ServerToolTest.Root do
  @moduledoc false
  use Spectre.Server

  @impl true
  def handle_flow({:notes, :save}, _input, ctx) do
    call_tool(ctx, {:mnemonic, :remember}, %{"observation" => "Checkout ships Friday"},
      on_result: :saved
    )
  end

  def handle_flow({:notes, :recall}, _input, ctx) do
    call_tool(ctx, {:mnemonic, :recall}, %{"cue" => "checkout", "options" => %{"limit" => 5}},
      on_result: :found
    )
  end

  @impl true
  def handle_result(:saved, {:governed, %{outcome: %{status: :succeeded}}}, ctx),
    do: respond(ctx, "Saved")

  def handle_result(:found, {:ok, %{moments: []}}, ctx), do: respond(ctx, "No notes")

  def handle_result(:found, {:ok, %{moments: moments}}, ctx),
    do: respond(ctx, Enum.map_join(moments, "\n", & &1.text))

  def handle_result(tag, result, ctx), do: super(tag, result, ctx)
end

defmodule Spectre.Mnemonic.ServerToolTest.ScopedAgent do
  @moduledoc false

  use Spectre.Agent,
    stack: Spectre.Mnemonic.ServerToolTest.Stack,
    server: Spectre.Mnemonic.ServerToolTest.Root

  flow :notes do
    on(:save, regex: ~r/^save$/)
    on(:recall, regex: ~r/^recall$/)
  end
end
