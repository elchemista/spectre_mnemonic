defmodule MnemonicPostgresFixture.MixProject do
  use Mix.Project

  def project do
    [
      app: :mnemonic_postgres_fixture,
      version: "0.0.0",
      elixir: "~> 1.19",
      deps: [
        {:spectre_mnemonic, path: "../../.."},
        {:ecto_sql, "~> 3.14.0"},
        {:postgrex, "~> 0.23.1"}
      ]
    ]
  end
end
