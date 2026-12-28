defmodule Fixture.Repo do
  use Ecto.Repo, otp_app: :mnemonic_postgres_fixture, adapter: Ecto.Adapters.Postgres
end
