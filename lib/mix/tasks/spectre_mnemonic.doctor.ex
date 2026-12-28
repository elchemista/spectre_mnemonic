defmodule Mix.Tasks.SpectreMnemonic.Doctor do
  use Mix.Task
  @shortdoc "Check Mnemonic PostgreSQL dependencies, schema, indexes and grants"
  @moduledoc """
  Runs read-only checks without booting the host supervisor.

      mix spectre_mnemonic.doctor -r MyApp.Repo [--schema public] [--table-prefix mnemonic] [--format json]
  """
  alias Mix.Tasks.SpectreMnemonic.Gen.Migration
  alias SpectreMnemonic.Persistence.Store.Postgres.Setup

  @impl true
  def run(args) do
    json? = "json" in args

    result =
      with {:ok, opts, n, path} <- Migration.options(args) do
        case {check(Keyword.take(opts, [:repo, :schema, :table_prefix])),
              Migration.existing(path, n)} do
          {{:error, %{code: :tables_missing} = e}, [file | _]} ->
            {:error,
             %{
               e
               | code: :migration_pending,
                 hint: "Found #{file}. Run mix ecto.migrate -r #{inspect(opts[:repo])}."
             }}

          {other, _} ->
            other
        end
      end

    case result do
      {:ok, info} ->
        Mix.shell().info(
          if json?,
            do: JSON.encode!(Map.put(info, :ok, true)),
            else: "OK PostgreSQL #{info.schema}.#{info.table_prefix} v#{info.version}"
        )

      {:error, e} ->
        if json?,
          do:
            Mix.shell().info(
              JSON.encode!(
                Map.merge(Map.take(e, [:message, :hint, :store, :retryable?]), %{
                  ok: false,
                  code: "mnemonic.postgres.#{e.code}"
                })
              )
            )

        Mix.raise(Exception.message(e))
    end
  end

  defp check(opts) do
    repo = opts[:repo]

    with {:ok, _} <- Application.ensure_all_started(:ecto_sql),
         {:ok, _} <- Application.ensure_all_started(:postgrex) do
      if Process.whereis(repo), do: Setup.health(opts), else: temporary_repo(repo, opts)
    else
      {:error, e} -> Setup.failure(e)
    end
  rescue
    e -> Setup.failure(e)
  end

  defp temporary_repo(repo, opts) do
    case repo.start_link(pool_size: 1, log: false) do
      {:ok, pid} ->
        try do
          Setup.health(opts)
        after
          Supervisor.stop(pid)
        end

      {:error, e} ->
        Setup.failure(e)
    end
  end
end
