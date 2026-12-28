defmodule SpectreMnemonic.MixProject do
  @moduledoc false

  use Mix.Project

  @version "0.2.3"
  @source_ref "refs/tags/#{@version}"
  @source_url "https://github.com/elchemista/spectre_mnemonic"

  @spec project :: keyword()
  def project do
    [
      app: :spectre_mnemonic,
      name: "SpectreMnemonic",
      version: @version,
      package: package(),
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      test_ignore_filters: [~r|^test/fixtures/|, ~r|^test/support/.*\.ex$|],
      deps: deps(),
      description: description(),
      dialyzer: [plt_add_apps: [:mix]],
      docs: [
        assets: %{"docs/assets" => "docs/assets"},
        main: "readme",
        source_ref: @source_ref,
        extras: [
          "README.md",
          "docs/INDEX.md",
          "docs/AGENT_SERVER.md",
          "docs/MIGRATING_TO_SPECTRE_0_4.md",
          "docs/LEGACY_0_3.md",
          "docs/STANDALONE.md",
          "docs/GETTING_STARTED.md",
          "docs/MEMORY_GUIDE.md",
          "docs/RETRIEVAL_AND_KNOWLEDGE.md",
          "docs/PERSISTENCE_AND_OPERATIONS.md",
          "docs/STORAGE_AND_RETENTION.md",
          "docs/MIGRATING_TO_0_2.md",
          "docs/PRIVACY_AND_GDPR.md",
          "docs/API_GUIDE.md",
          "docs/PUBLIC_API.md",
          "docs/MNEMONIC_FORMAT.md",
          "RELEASE.md",
          "CHANGELOG.md",
          "LICENSE"
        ],
        groups_for_extras: [
          Guides: [
            "docs/AGENT_SERVER.md",
            "docs/GETTING_STARTED.md",
            "docs/MEMORY_GUIDE.md",
            "docs/RETRIEVAL_AND_KNOWLEDGE.md",
            "docs/PERSISTENCE_AND_OPERATIONS.md",
            "docs/STORAGE_AND_RETENTION.md",
            "docs/MIGRATING_TO_0_2.md",
            "docs/PRIVACY_AND_GDPR.md",
            "docs/API_GUIDE.md"
          ],
          Reference: ["docs/PUBLIC_API.md", "docs/MNEMONIC_FORMAT.md", "RELEASE.md"]
        ]
      ],
      source_url: @source_url,
      homepage_url: @source_url
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  @spec application :: keyword()
  def application do
    [
      mod: {SpectreMnemonic.Application, []},
      extra_applications: [:logger, :crypto]
    ]
  end

  @spec description :: binary()
  defp description do
    "SpectreMnemonic: active and durable memory for Elixir applications"
  end

  @spec deps :: [{atom(), binary()} | {atom(), binary(), keyword()}]
  defp deps do
    [
      spectre_dep(),
      vettore_dep(),
      {:ex_fastembed,
       github: "elchemista/ex_fastembed",
       ref: "dddbf068d0202ba6d0a3788cc03992dc95203eaf",
       only: :test,
       runtime: false},
      {:jason, "~> 1.4", optional: true},
      {:telemetry, "~> 1.3", optional: true},
      {:tokenizers, "~> 0.5", optional: true},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev], runtime: false}
    ]
  end

  defp vettore_dep do
    case System.get_env("VETTORE_PATH") do
      path when is_binary(path) and path != "" ->
        {:vettore, path: Path.expand(path, __DIR__), override: true}

      _unset ->
        {:vettore, "~> 0.3.5"}
    end
  end

  defp spectre_dep do
    case System.get_env("SPECTRE_PATH") do
      path when is_binary(path) and path != "" ->
        {:spectre, path: Path.expand(path, __DIR__), override: true, optional: true}

      _unset ->
        {:spectre, "~> 0.5.0", optional: true}
    end
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{
        "GitHub" => @source_url,
        "Documentation" => "#{@source_url}/tree/#{@source_ref}/docs",
        "Changelog" => "#{@source_url}/blob/#{@source_ref}/CHANGELOG.md"
      },
      files:
        ~w(lib priv docs example/*.ex example/*.exs example/*.txt example/models/tiny_model2vec mix.exs .formatter.exs README.md CHANGELOG.md RELEASE.md LICENSE)
    ]
  end
end
