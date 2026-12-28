import Config
config :mnemonic_postgres_fixture, ecto_repos: [Fixture.Repo]

config :mnemonic_postgres_fixture, Fixture.Repo,
  socket_dir: System.fetch_env!("MNEMONIC_PG_SOCKET"),
  port: 49_239,
  username: "mn_test",
  database: "postgres",
  pool_size: 2,
  log: false
