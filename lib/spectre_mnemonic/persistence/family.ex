defmodule SpectreMnemonic.Persistence.Family do
  @moduledoc false

  @known [
    :signals,
    :moments,
    :summaries,
    :categories,
    :embeddings,
    :associations,
    :knowledge,
    :observations,
    :mental_models,
    :memory_states,
    :consolidation_jobs,
    :semantic_compaction_jobs,
    :artifacts,
    :action_recipes,
    :batch_begins,
    :batch_commits,
    :repair_jobs,
    :retention_jobs,
    :tombstones,
    :episodes,
    :erasure_markers
  ]

  @by_string Map.new(@known, &{Atom.to_string(&1), &1})

  @spec from_string(binary()) :: {:ok, atom()} | :error
  def from_string(family) when is_binary(family), do: Map.fetch(@by_string, family)

  @spec from_string!(binary()) :: atom()
  def from_string!(family) when is_binary(family) do
    case from_string(family) do
      {:ok, family} -> family
      :error -> raise ArgumentError, "unknown semantic family: #{family}"
    end
  end
end
