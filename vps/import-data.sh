#!/usr/bin/env bash
# Office OS — copy the data from Supabase cloud into the VPS database.
#
# Run ON THE SERVER after install.sh:   sudo bash import-data.sh
#
# You will be asked for the Supabase database password of project "CA Office". Nothing is stored.
# Forgot it? Supabase dashboard > Project Settings > Database > Reset database password.
#
# Only Office OS's tables (schema "public") are copied. The "udbhav" schema stays on Supabase.
# Staff logins need no copying: the office-login function creates them on first sign-in.
#
# Running it again replaces the VPS data with a fresh copy (for the final switch-over).
set -euo pipefail

PG_PORT=5433
PG17=/usr/lib/postgresql/17/bin

die() { printf '\n\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "Run with sudo:  sudo bash import-data.sh"
[ -x "$PG17/pg_dump" ] || die "Postgres 17 client missing. Run install.sh first."
systemctl is-active --quiet officeos-auth || die "officeos-auth is not running. Run install.sh first."

work="$(mktemp -d)"; chmod 700 "$work"
trap 'rm -rf "$work"' EXIT

# A ready export can be given instead of a password:  sudo DUMP_FILE=/path/file.sql bash import-data.sh
if [ -n "${DUMP_FILE:-}" ]; then
  [ -s "$DUMP_FILE" ] || die "Export file $DUMP_FILE not found or empty."
  cp "$DUMP_FILE" "$work/public.sql"
else
  SRC="host=aws-1-ap-northeast-1.pooler.supabase.com port=5432 dbname=postgres user=postgres.xeebucvvaxyglwjkkfvr sslmode=require"
  printf 'Supabase database password (typing is hidden): '
  read -rs PGPASSWORD; echo
  [ -n "$PGPASSWORD" ] || die "No password given."
  export PGPASSWORD
  echo "Copying data from Supabase (read only)..."
  PGCONNECT_TIMEOUT=15 "$PG17/pg_dump" "$SRC" \
    --schema=public --no-owner --no-privileges --no-publications --no-subscriptions \
    --format=plain --file="$work/public.sql"
  unset PGPASSWORD
fi

# Supabase runs Postgres 17; this server runs 16. Drop the few 17-only settings, and the
# "create schema public" line (the schema already exists here).
sed -i -E '/^SET transaction_timeout/d; /^CREATE SCHEMA public;/d; /^COMMENT ON SCHEMA public /d' "$work/public.sql"
chown postgres "$work" "$work/public.sql"

psql_su() { sudo -u postgres psql -p "$PG_PORT" -d officeos -v ON_ERROR_STOP=1 -q "$@"; }

if [ "$(psql_su -Atc "select count(*) from pg_tables where schemaname='public'")" != "0" ]; then
  stamp="$(date +%Y%m%d-%H%M)"
  echo "The VPS already has Office OS data. Saving it to /var/backups/officeos/before-import-$stamp.dump"
  sudo -u postgres pg_dump -p "$PG_PORT" -d officeos --format=custom --file="/var/backups/officeos/before-import-$stamp.dump"
fi

echo "Loading into the VPS database..."
psql_su <<SQL
begin;
drop schema if exists public cascade;
create schema public;
grant usage on schema public to anon, authenticated, service_role;
alter default privileges in schema public grant all on tables    to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
\i $work/public.sql
grant all on all tables    in schema public to anon, authenticated, service_role;
grant all on all sequences in schema public to anon, authenticated, service_role;
grant all on all functions in schema public to anon, authenticated, service_role;
commit;
SQL
# Re-apply the VPS-only database rules (indexes, 2FA requirement): the import replaced them.
for f in "$(dirname "$0")"/sql/*.sql; do
  [ -f "$f" ] && { echo "  applying $(basename "$f")"; psql_su < "$f"; }
done
psql_su -c "notify pgrst, 'reload schema'"

echo
echo "Row counts on the VPS:"
psql_su -At -F $'\t' <<'SQL'
select t.relname, (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from public.%I', t.relname), false, true, '')))[1]::text::int
from pg_class t join pg_namespace n on n.oid = t.relnamespace
where n.nspname = 'public' and t.relkind = 'r' order by 1;
SQL
echo
echo "Done. Check these numbers against Supabase, then test https://multifruit.cloud"
