defmodule Mix.Tasks.SpectreMnemonic.Gen.Migration do
  use Mix.Task
  @shortdoc "Generate a versioned PostgreSQL migration for Mnemonic"
  @moduledoc """
  Generates an Ecto migration without connecting to the database.

      mix spectre_mnemonic.gen.migration -r MyApp.Repo [--schema public] [--table-prefix mnemonic] [--path priv/repo/migrations] [--dry-run]
  """
  alias SpectreMnemonic.Persistence.Store.Postgres.Setup
  alias SpectreMnemonic.StoreError

  @impl true
  def run(args) do
    case options(args) do
      {:ok, opts, n, path} -> generate(opts, n, path)
      {:error, error} -> Mix.raise(Exception.message(error))
    end
  end

  defp generate(opts, n, path) do
    body = render(n)

    case {opts[:dry_run], existing(path, n)} do
      {true, _} ->
        Mix.shell().info("#{path}\n#{body}")

      {_, [file | _]} ->
        Mix.shell().info("Already generated #{file}")

      _ ->
        File.mkdir_p!(path)
        timestamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M%S")
        file = Path.join(path, timestamp <> "_" <> basename(n))
        File.write!(file, body, [:exclusive])
        Mix.shell().info("Created #{file}")
    end

    Mix.shell().info("Next run mix ecto.migrate -r #{inspect(opts[:repo])}")
  end

  @doc false
  def options(args) do
    Mix.Task.run("app.config")

    {opts, rest} =
      OptionParser.parse!(args,
        strict: [
          repo: :string,
          schema: :string,
          table_prefix: :string,
          path: :string,
          dry_run: :boolean,
          format: :string
        ],
        aliases: [r: :repo]
      )

    if rest != [], do: Mix.raise("Unexpected arguments")
    app = Mix.Project.config()[:app]
    repos = Application.get_env(app, :ecto_repos, [])

    repo =
      case {opts[:repo], repos} do
        {nil, [one]} -> one
        {nil, _} -> nil
        {value, _} -> Module.concat([value])
      end

    opts = Keyword.put(opts, :repo, repo)

    with :ok <- Setup.dependencies(),
         true <- repo != nil,
         {:ok, n} <- Setup.validate(Keyword.take(opts, [:repo, :schema, :table_prefix]), false) do
      priv =
        repo.config()[:priv] ||
          "priv/" <> (repo |> Module.split() |> List.last() |> Macro.underscore())

      path = opts[:path] || Path.join(priv, "migrations")
      {:ok, opts, n, path}
    else
      false ->
        StoreError.error(
          :repo_required,
          "Select one Repo from #{inspect(repos)}.",
          "Pass -r MyApp.Repo."
        )

      error ->
        error
    end
  end

  @doc false
  def existing(path, n), do: Path.wildcard(Path.join(path, "*_" <> basename(n)))
  defp basename(n), do: "create_spectre_mnemonic_v1" <> suffix(n) <> ".exs"
  defp suffix(%{prefix: "mnemonic", schema: "public"}), do: ""
  defp suffix(n), do: "_" <> n.schema <> "_" <> n.prefix
  @doc false
  def render(n) do
    :spectre_mnemonic
    |> Application.app_dir("priv/templates/postgres_v1.exs.eex")
    |> File.read!()
    |> String.replace("<MODULE>", "CreateSpectreMnemonicV1" <> Macro.camelize(suffix(n)))
    |> String.replace("<VERSION>", n.version)
    |> String.replace("<RECORDS>", n.records)
    |> String.replace("<PREFIX>", n.prefix)
    |> Code.format_string!()
    |> IO.iodata_to_binary()
    |> Kernel.<>("\n")
  end
end
