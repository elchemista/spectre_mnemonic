defmodule SpectreMnemonic.Persistence.Store.Postgres.Setup do
  @moduledoc false
  import SpectreMnemonic.StoreError, only: [error: 3]
  @deps [{Ecto.Adapters.SQL, :ecto_sql, "~> 3.14"}, {Postgrex, :postgrex, "~> 0.23.1"}]
  @columns ~w(seq storage_id namespace scope_key family record_id payload_id operation_id batch_id dedupe_key digest envelope inserted_at expires_at group_key)
  @indexes ~w(replay lookup expiry group dedupe)

  def names(opts) do
    schema = Keyword.get(opts, :schema, "public")
    prefix = Keyword.get(opts, :table_prefix, "mnemonic")

    if valid?(schema, 63) and valid?(prefix, 36) do
      {:ok,
       %{
         schema: schema,
         prefix: prefix,
         records: ~s("#{schema}"."#{prefix}_records"),
         version: ~s("#{schema}"."#{prefix}_schema")
       }}
    else
      error(
        :invalid_identifier,
        "Invalid schema or table prefix.",
        "Use lowercase SQL identifiers up to 63 and 36 characters respectively."
      )
    end
  end

  defp valid?(s, n),
    do: is_binary(s) and byte_size(s) <= n and Regex.match?(~r/\A[a-z_][a-z0-9_]*\z/, s)

  def dependencies do
    missing = for {mod, dep, v} <- @deps, not Code.ensure_loaded?(mod), do: inspect({dep, v})

    if missing == [],
      do: :ok,
      else:
        error(
          :missing_dependencies,
          "PostgreSQL dependencies unavailable.",
          "Add #{Enum.join(missing, ", ")} to the application's mix.exs and run mix deps.get."
        )
  end

  def validate(opts, require_started \\ true) do
    repo = opts[:repo]

    with {:ok, n} <- names(opts), :ok <- dependencies() do
      unknown =
        Keyword.keys(opts) --
          [
            :storage_id,
            :namespace,
            :engine_ref,
            :repo,
            :schema,
            :table_prefix,
            :query_timeout,
            :scope,
            :retention_scope,
            :replica?,
            :data_root
          ]

      timeout = Keyword.get(opts, :query_timeout, 15_000)

      cond do
        unknown != [] ->
          error(
            :invalid_options,
            "Unknown PostgreSQL options #{inspect(unknown)}.",
            "Use repo, schema, table_prefix or query_timeout."
          )

        not (is_integer(timeout) and timeout > 0) ->
          error(
            :invalid_options,
            "Invalid query_timeout.",
            "Use a positive number of milliseconds."
          )

        true ->
          check_repo(repo, require_started, n)
      end
    end
  end

  defp postgres_repo?(repo) do
    function_exported?(repo, :__adapter__, 0) and repo.__adapter__() == Ecto.Adapters.Postgres and
      function_exported?(repo, :query, 3)
  end

  defp check_repo(repo, require_started, n) do
    cond do
      not is_atom(repo) or is_nil(repo) ->
        error(
          :repo_required,
          "PostgreSQL requires an Ecto Repo.",
          "Configure store_opts: [repo: YAT.Repo]."
        )

      not Code.ensure_loaded?(repo) ->
        error(
          :repo_not_found,
          "#{inspect(repo)} not found.",
          "Check the module name and compile the host application."
        )

      not postgres_repo?(repo) ->
        error(
          :invalid_repo,
          "Invalid PostgreSQL Repo #{inspect(repo)}.",
          "Use Ecto.Adapters.Postgres."
        )

      require_started and not is_pid(Process.whereis(repo)) ->
        error(
          :repo_not_started,
          "#{inspect(repo)} is stopped.",
          "Start the Repo before the Mnemonic Engine or Stack."
        )

      true ->
        {:ok, n}
    end
  end

  def query(opts, sql, params) do
    repo = opts[:repo]

    case repo.query(sql, params, timeout: Keyword.get(opts, :query_timeout, 15_000), log: false) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> failure(reason)
    end
  rescue
    e -> failure(e)
  catch
    :exit, _ -> failure(nil)
  end

  def failure(reason) do
    case reason do
      %{postgres: %{code: :insufficient_privilege}} ->
        error(
          :insufficient_privileges,
          "Permission denied.",
          "Check the schema, tables and sequences granted to the Repo."
        )

      %{postgres: %{code: c}}
      when c in [:invalid_password, :invalid_authorization_specification] ->
        error(:authentication_failed, "Authentication failed.", "Check the Repo credentials.")

      %{postgres: %{code: c}}
      when c in [:undefined_column, :undefined_table, :datatype_mismatch] ->
        error(
          :schema_incompatible,
          "Incompatible schema.",
          "Check the migration and run mix spectre_mnemonic.doctor."
        )

      %{postgres: %{code: c}}
      when c not in [
             :connection_exception,
             :admin_shutdown,
             :serialization_failure,
             :deadlock_detected
           ] ->
        error(
          :query_failed,
          "PostgreSQL query failed (#{c}).",
          "Check the database logs and the installed schema."
        )

      _ ->
        error(
          :connection_failed,
          "PostgreSQL is unavailable.",
          "Check the Repo connection, timeout and pool."
        )
    end
  end

  def health(opts) do
    with {:ok, n} <- validate(opts),
         {:ok, %{rows: [[schema, version, records]]}} <-
           query(
             opts,
             "SELECT to_regnamespace($1)::text,to_regclass($2)::text,to_regclass($3)::text",
             [n.schema, n.version, n.records]
           ),
         :ok <- tables(schema, version, records, opts),
         {:ok, %{rows: rows}} <- query(opts, "SELECT version FROM #{n.version}", []),
         :ok <- version(rows),
         {:ok, %{rows: columns}} <-
           query(
             opts,
             "SELECT column_name::text FROM information_schema.columns WHERE table_schema=$1 AND table_name=$2",
             [n.schema, n.prefix <> "_records"]
           ),
         :ok <- required(@columns, columns),
         {:ok, %{rows: indexes}} <-
           query(
             opts,
             "SELECT indexname::text FROM pg_indexes WHERE schemaname=$1 AND tablename=$2",
             [n.schema, n.prefix <> "_records"]
           ),
         :ok <- required(Enum.map(@indexes, &(n.prefix <> "_records_" <> &1)), indexes),
         {:ok, %{rows: [[ok]]}} <-
           query(
             opts,
             """
             SELECT has_schema_privilege($1,'USAGE') AND has_table_privilege($2,'SELECT')
             AND has_table_privilege($2,'INSERT') AND has_table_privilege($2,'DELETE')
             AND has_table_privilege($2,'UPDATE')
             AND has_sequence_privilege(pg_get_serial_sequence($2,'seq'),'USAGE')
             """,
             [n.schema, n.records]
           ) do
      if ok,
        do: {:ok, %{schema: n.schema, table_prefix: n.prefix, version: 1}},
        else: failure(%{postgres: %{code: :insufficient_privilege}})
    end
  end

  defp required(expected, rows) do
    case expected -- List.flatten(rows) do
      [] ->
        :ok

      missing ->
        error(
          :schema_incompatible,
          "Missing #{Enum.join(missing, ", ")}.",
          "Apply the correct schema migration."
        )
    end
  end

  defp version([[1]]), do: :ok

  defp version([[v]]) when v < 1,
    do: error(:schema_outdated, "Expected version 1, found #{v}.", "Apply the pending migration.")

  defp version(_),
    do:
      error(
        :schema_incompatible,
        "Expected schema version 1.",
        "Check the database and library versions."
      )

  defp tables(nil, _, _, _),
    do:
      error(
        :schema_missing,
        "PostgreSQL schema missing.",
        "Create the configured schema before migration."
      )

  defp tables(_, nil, _, opts) do
    repo = inspect(opts[:repo])

    error(
      :tables_missing,
      "Mnemonic tables missing.",
      "Run mix spectre_mnemonic.gen.migration -r #{repo} and mix ecto.migrate -r #{repo}."
    )
  end

  defp tables(_, _, nil, _),
    do: error(:schema_incompatible, "Records table missing.", "Verify the migration.")

  defp tables(_, _, _, _), do: :ok
end
