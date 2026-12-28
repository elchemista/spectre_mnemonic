#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
base="$(mktemp -d)"
export MNEMONIC_PG_SOCKET="$base"
trap 'pg_ctl -D "$base/data" -m fast -w stop || true; rm -rf "$base"' EXIT
initdb -D "$base/data" --encoding=UTF8 --no-locale --auth-local=trust --auth-host=reject -U mn_test > /dev/null
pg_ctl -D "$base/data" -l "$base/log" -o "-k $base -h '' -p 49239" -w start
mix deps.get --check-locked
mix compile --warnings-as-errors
mix spectre_mnemonic.gen.migration -r Fixture.Repo --dry-run > "$base/preview"
mix spectre_mnemonic.gen.migration -r Fixture.Repo
mix spectre_mnemonic.gen.migration | grep "Already generated"
if mix spectre_mnemonic.doctor --format json > "$base/before" 2>&1; then exit 1; fi
grep "migration_pending" "$base/before"
db=(psql -v ON_ERROR_STOP=1 -h "$base" -p 49239 -U mn_test -d postgres)
"${db[@]}" -c "CREATE SCHEMA yacht"
mix ecto.migrate -r Fixture.Repo
mix spectre_mnemonic.doctor --format json
"${db[@]}" -c "UPDATE mnemonic_schema SET version=2"
if mix spectre_mnemonic.doctor --format json > "$base/version" 2>&1; then exit 1; fi
grep "schema_incompatible" "$base/version"
"${db[@]}" -c "UPDATE mnemonic_schema SET version=1"
"${db[@]}" -c "DROP INDEX mnemonic_records_expiry"
if mix spectre_mnemonic.doctor > "$base/index" 2>&1; then exit 1; fi
grep "mnemonic_records_expiry" "$base/index"
mix ecto.rollback --all
mix ecto.migrate
mix spectre_mnemonic.gen.migration --schema yacht --table-prefix booking
mix ecto.migrate
mix spectre_mnemonic.doctor --schema yacht --table-prefix booking
mix run check.exs write
mix run check.exs read
mix run check.exs resume
if mix ecto.rollback --all > "$base/rollback" 2>&1; then exit 1; fi
grep "rollback refused" "$base/rollback"
mix spectre_mnemonic.doctor
