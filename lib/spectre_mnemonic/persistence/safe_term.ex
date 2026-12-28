defmodule SpectreMnemonic.Persistence.SafeTerm do
  @moduledoc false

  def decode!(raw) do
    :erlang.binary_to_term(raw, [:safe])
  rescue
    ArgumentError ->
      # Load trusted modules only. Application atoms must already exist in the host.
      Enum.each(Application.spec(:spectre_mnemonic, :modules) || [], &Code.ensure_loaded?/1)
      :erlang.binary_to_term(raw, [:safe])
  end
end
