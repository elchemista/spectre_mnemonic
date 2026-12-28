defmodule SpectreMnemonic.StoreError do
  @moduledoc "Actionable storage diagnostics safe to display in application logs."
  defexception [:code, :message, :hint, store: :postgres, retryable?: false]
  @impl true
  def message(e), do: "[mnemonic.#{e.store}.#{e.code}] #{e.message}\n#{e.hint}"

  def error(code, message, hint),
    do:
      {:error,
       %__MODULE__{
         code: code,
         message: message,
         hint: hint,
         retryable?: code == :connection_failed
       }}
end
