#!/usr/bin/env bash
# Office OS — one-time server setup on the VPS (Ubuntu 24.04).
#
# Run ON THE SERVER from the folder this file is in:   sudo bash install.sh
#
# It is safe to run again: it skips what is already done and never overwrites the secrets
# or the database. What it sets up:
#   * Postgres cluster "officeos" (PG 16, port 5433, localhost only) — separate from the
#     server's main Postgres, so roles and data never mix with the other apps
#   * Supabase Auth (GoTrue) on 127.0.0.1:3501 and PostgREST on 127.0.0.1:3502
#   * the functions service (office-login, ai-note) on 127.0.0.1:3503
#   * nginx site on 127.0.0.1:8095 (public, via the Cloudflare tunnel) and 127.0.0.1:8096
#     (internal only, used by the functions service)
#   * the Postgres 17 client (to copy data out of Supabase cloud, which runs PG 17)
#   * a nightly database backup
#   * Cloudflare tunnel routes for the domain
set -euo pipefail

DOMAIN="${DOMAIN:-multifruit.cloud}"
HERE="$(cd "$(dirname "$0")" && pwd)"
DEPLOY_USER="${SUDO_USER:-ops}"

AUTH_VERSION="v2.199.0"
AUTH_SHA256="caf7471bab439765aa7ce82d929a71546d2265b22cb3854949138e5c3011856f"
PGRST_VERSION="v14.18"
PGRST_SHA256="98de1c0be7787aea5f5e11a25f303ea0077634d6fc1000b687bfa825fd27d299"

PG_VER=16
PG_CLUSTER=officeos
PG_PORT=5433

OPT=/opt/officeos
ETC=/etc/officeos
WWW=/var/www/officeos
BACKUPS=/var/backups/officeos

say()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
die()  { printf '\n\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Run with sudo:  sudo bash install.sh"
grep -q 'VERSION_ID="24.04"' /etc/os-release || die "This script was written for Ubuntu 24.04."

# Ports this setup uses must be free (or already ours).
for p in 3501 3502 3503 8095 8096 $PG_PORT; do
  if ss -ltn "( sport = :$p )" | grep -q LISTEN; then
    owner="$(ss -ltnp "( sport = :$p )" | grep -o 'users:(("[^"]*' | cut -d'"' -f2 | head -1)"
    case "$owner" in auth|postgrest|node|nginx|postgres) ;; *) die "Port $p is already used by '$owner'.";; esac
  fi
done

# ---------------------------------------------------------------- packages
say "Installing packages (Postgres 17 client, tools)"
export DEBIAN_FRONTEND=noninteractive
if [ ! -f /etc/apt/sources.list.d/pgdg.sources ] && [ ! -f /etc/apt/sources.list.d/pgdg.list ]; then
  apt-get install -y -q postgresql-common
  /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y
fi
apt-get update -q
apt-get install -y -q postgresql-client-17 xz-utils curl openssl

# ---------------------------------------------------------------- service user + folders
say "Creating service user and folders"
id officeos >/dev/null 2>&1 || useradd --system --home "$OPT" --shell /usr/sbin/nologin officeos
install -d -o root -g root -m 755 "$OPT" "$OPT/bin"
install -d -o root -g officeos -m 750 "$ETC"
install -d -o "$DEPLOY_USER" -g www-data -m 755 "$WWW"
install -d -o postgres -g postgres -m 750 "$BACKUPS"

# ---------------------------------------------------------------- binaries
fetch() { # url sha256 dest
  curl -fsSL -o "$3" "$1"
  echo "$2  $3" | sha256sum -c --quiet - || die "Checksum mismatch for $1"
}
if [ ! -x "$OPT/auth/auth" ] || ! grep -qx "$AUTH_VERSION" "$OPT/auth/VERSION" 2>/dev/null; then
  say "Installing Supabase Auth $AUTH_VERSION"
  tmp="$(mktemp -d)"
  fetch "https://github.com/supabase/auth/releases/download/$AUTH_VERSION/auth-$AUTH_VERSION-x86.tar.gz" "$AUTH_SHA256" "$tmp/auth.tgz"
  rm -rf "$OPT/auth" && install -d "$OPT/auth"
  tar -xzf "$tmp/auth.tgz" -C "$OPT/auth" auth migrations
  echo "$AUTH_VERSION" > "$OPT/auth/VERSION"
  rm -rf "$tmp"
fi
if [ ! -x "$OPT/bin/postgrest" ] || ! "$OPT/bin/postgrest" --version 2>/dev/null | grep -q "${PGRST_VERSION#v}"; then
  say "Installing PostgREST $PGRST_VERSION"
  tmp="$(mktemp -d)"
  fetch "https://github.com/PostgREST/postgrest/releases/download/$PGRST_VERSION/postgrest-$PGRST_VERSION-linux-static-x86-64.tar.xz" "$PGRST_SHA256" "$tmp/pgrst.txz"
  tar -xJf "$tmp/pgrst.txz" -C "$OPT/bin" postgrest
  rm -rf "$tmp"
fi

# ---------------------------------------------------------------- secrets
SECRETS="$ETC/secrets.env"
if [ ! -f "$SECRETS" ]; then
  say "Generating secrets"
  rnd() { openssl rand -hex "$1"; }
  b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
  jwt() { # role secret
    local h p s now exp
    now=$(date +%s); exp=$((now + 10*365*24*3600))
    h=$(printf '{"alg":"HS256","typ":"JWT"}' | b64url)
    p=$(printf '{"role":"%s","iss":"officeos","iat":%s,"exp":%s}' "$1" "$now" "$exp" | b64url)
    s=$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -hmac "$2" -binary | b64url)
    printf '%s.%s.%s' "$h" "$p" "$s"
  }
  JWT_SECRET="$(rnd 32)"
  umask 077
  cat > "$SECRETS" <<EOF
JWT_SECRET=$JWT_SECRET
AUTHENTICATOR_PASSWORD=$(rnd 24)
AUTH_ADMIN_PASSWORD=$(rnd 24)
ANON_KEY=$(jwt anon "$JWT_SECRET")
SERVICE_ROLE_KEY=$(jwt service_role "$JWT_SECRET")
EOF
  umask 022
fi
chown root:officeos "$SECRETS"; chmod 640 "$SECRETS"
# shellcheck disable=SC1090
. "$SECRETS"

# ---------------------------------------------------------------- database
if ! pg_lsclusters -h | awk '{print $1"/"$2}' | grep -qx "$PG_VER/$PG_CLUSTER"; then
  say "Creating Postgres cluster $PG_VER/$PG_CLUSTER on port $PG_PORT"
  pg_createcluster "$PG_VER" "$PG_CLUSTER" --port "$PG_PORT" --start-conf auto \
    -- --auth-local=peer --auth-host=scram-sha-256
  # Small office workload: keep memory modest next to the other apps.
  cat > "/etc/postgresql/$PG_VER/$PG_CLUSTER/conf.d/officeos.conf" <<EOF
listen_addresses = 'localhost'
shared_buffers = 128MB
max_connections = 60
timezone = 'UTC'
EOF
fi
systemctl enable --now "postgresql@$PG_VER-$PG_CLUSTER"

psql_su() { sudo -u postgres psql -p "$PG_PORT" -v ON_ERROR_STOP=1 -q "$@"; }

say "Setting up database roles and schemas"
psql_su -d postgres -v authpw="$AUTHENTICATOR_PASSWORD" -v adminpw="$AUTH_ADMIN_PASSWORD" <<'SQL'
do $$ begin
  if not exists (select from pg_roles where rolname='anon')          then create role anon nologin noinherit; end if;
  if not exists (select from pg_roles where rolname='authenticated') then create role authenticated nologin noinherit; end if;
  if not exists (select from pg_roles where rolname='service_role')  then create role service_role nologin noinherit bypassrls; end if;
  if not exists (select from pg_roles where rolname='authenticator') then create role authenticator login noinherit; end if;
  if not exists (select from pg_roles where rolname='supabase_auth_admin') then create role supabase_auth_admin login noinherit createrole; end if;
end $$;
alter role authenticator with password :'authpw';
alter role supabase_auth_admin with password :'adminpw';
grant anon, authenticated, service_role to authenticator;
alter role supabase_auth_admin set search_path = auth;
SQL
psql_su -d postgres -Atc "select 1 from pg_database where datname='officeos'" | grep -q 1 \
  || psql_su -d postgres -c "create database officeos"
psql_su -d officeos <<'SQL'
create schema if not exists auth authorization supabase_auth_admin;
create schema if not exists extensions;
create extension if not exists "uuid-ossp" with schema extensions;
create extension if not exists pgcrypto   with schema extensions;
grant create, connect on database officeos to supabase_auth_admin;
grant usage on schema extensions to anon, authenticated, service_role, supabase_auth_admin;
grant usage on schema public     to anon, authenticated, service_role;
alter default privileges in schema public grant all on tables    to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
alter database officeos set search_path = public, extensions;
SQL

# ---------------------------------------------------------------- configs
say "Writing service configs"
umask 027
cat > "$ETC/auth.env" <<EOF
GOTRUE_API_HOST=127.0.0.1
GOTRUE_API_PORT=3501
PORT=3501
API_EXTERNAL_URL=https://$DOMAIN/auth/v1
GOTRUE_SITE_URL=https://$DOMAIN
GOTRUE_URI_ALLOW_LIST=https://$DOMAIN
GOTRUE_DB_DRIVER=postgres
GOTRUE_DB_DATABASE_URL=postgres://supabase_auth_admin:$AUTH_ADMIN_PASSWORD@127.0.0.1:$PG_PORT/officeos?search_path=auth
GOTRUE_DB_NAMESPACE=auth
GOTRUE_DB_MIGRATIONS_PATH=$OPT/auth/migrations
GOTRUE_JWT_SECRET=$JWT_SECRET
GOTRUE_JWT_EXP=3600
GOTRUE_JWT_AUD=authenticated
GOTRUE_JWT_DEFAULT_GROUP_NAME=authenticated
GOTRUE_JWT_ADMIN_ROLES=service_role
GOTRUE_DISABLE_SIGNUP=true
GOTRUE_EXTERNAL_EMAIL_ENABLED=true
GOTRUE_EXTERNAL_PHONE_ENABLED=false
GOTRUE_EXTERNAL_ANONYMOUS_USERS_ENABLED=false
GOTRUE_MAILER_AUTOCONFIRM=true
GOTRUE_RATE_LIMIT_HEADER=X-Real-IP
GOTRUE_MFA_TOTP_ENROLL_ENABLED=true
GOTRUE_MFA_TOTP_VERIFY_ENABLED=true
GOTRUE_MFA_MAX_ENROLLED_FACTORS=3
GOTRUE_MFA_CHALLENGE_EXPIRY_DURATION=300
GOTRUE_LOG_LEVEL=info
EOF
cat > "$ETC/postgrest.conf" <<EOF
db-uri = "postgres://authenticator:$AUTHENTICATOR_PASSWORD@127.0.0.1:$PG_PORT/officeos"
db-schemas = "public"
db-extra-search-path = "public, extensions"
db-anon-role = "anon"
db-pool = 10
db-max-rows = 50000
jwt-secret = "$JWT_SECRET"
server-host = "127.0.0.1"
server-port = 3502
log-level = "error"
EOF
cat > "$ETC/fn.env" <<EOF
PORT=3503
SITE_URL=https://$DOMAIN
SUPABASE_URL=http://127.0.0.1:8096
SERVICE_ROLE_KEY=$SERVICE_ROLE_KEY
EOF
umask 022
chown root:officeos "$ETC"/auth.env "$ETC"/postgrest.conf "$ETC"/fn.env
chmod 640 "$ETC"/auth.env "$ETC"/postgrest.conf "$ETC"/fn.env

# ---------------------------------------------------------------- functions service
say "Installing the functions service"
install -d -o root -g root -m 755 "$OPT/fn"
install -m 644 "$HERE/fn/server.mjs" "$HERE/fn/package.json" "$OPT/fn/"
[ -f "$HERE/fn/package-lock.json" ] && install -m 644 "$HERE/fn/package-lock.json" "$OPT/fn/"
( cd "$OPT/fn" && npm install --omit=dev --no-audit --no-fund --loglevel=error )

# ---------------------------------------------------------------- systemd
say "Installing systemd services"
install -m 644 "$HERE"/systemd/officeos-*.service "$HERE"/systemd/officeos-*.timer /etc/systemd/system/
install -m 755 "$HERE/backup.sh" "$OPT/bin/backup.sh"
systemctl daemon-reload
systemctl enable --now officeos-auth.service
# Auth creates its tables (and auth.jwt()) on first start; wait for that before PostgREST.
for i in $(seq 1 30); do
  curl -fs http://127.0.0.1:3501/health >/dev/null && break
  sleep 1
  [ "$i" = 30 ] && die "Supabase Auth did not start: journalctl -u officeos-auth -n 50"
done
systemctl restart officeos-auth.service
for i in $(seq 1 30); do
  [ "$(psql_su -d officeos -Atc "select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='auth' and p.proname='jwt'")" = "1" ] && break
  sleep 1
  [ "$i" = 30 ] && die "Supabase Auth did not create its tables: journalctl -u officeos-auth -n 50"
done
psql_su -d officeos -c "grant usage on schema auth to anon, authenticated, service_role"

# Database changes for the VPS (indexes etc.): each file is safe to run again.
if [ -d "$HERE/sql" ] && [ "$(psql_su -d officeos -Atc "select count(*) from pg_tables where schemaname='public'")" != "0" ]; then
  say "Applying database changes"
  for f in "$HERE"/sql/*.sql; do
    echo "  $(basename "$f")"
    psql_su -d officeos < "$f"   # via stdin: the postgres user cannot read the deploy user's home
  done
fi
systemctl enable --now officeos-rest.service officeos-fn.service officeos-backup.timer
systemctl restart officeos-rest.service officeos-fn.service

# ---------------------------------------------------------------- web page config + nginx
say "Configuring nginx"
cat > "$WWW/officeos-config.js" <<EOF
window.OFFICEOS_CONFIG = { url: window.location.origin, anonKey: "$ANON_KEY" };
EOF
chown "$DEPLOY_USER":www-data "$WWW/officeos-config.js"
[ -f "$WWW/index.html" ] || echo '<!doctype html><title>Office OS</title><p>Office OS is being set up.</p>' > "$WWW/index.html"
# Public addresses of this server (not Tailscale's 100.x / fd7a: ones).
IPV4="$(ip -4 -o addr show scope global | awk '{print $4}' | cut -d/ -f1 | grep -v '^100\.' | head -1)"
IPV6="$(ip -6 -o addr show scope global | awk '{print $4}' | cut -d/ -f1 | grep -iv '^fd' | head -1)"
[ -n "$IPV4" ] && [ -n "$IPV6" ] || die "Could not find the server's public IPv4/IPv6 address."
CERT_DIR="/etc/letsencrypt/live/$DOMAIN"

render_nginx() { # writes the site; HTTPS servers only once a certificate exists
  install -m 644 "$HERE/nginx/officeos-app.conf" /etc/nginx/snippets/officeos-app.conf
  sed -e "s/__DOMAIN__/$DOMAIN/g" -e "s/__IPV4__/$IPV4/g" -e "s/__IPV6__/$IPV6/g" "$HERE/nginx/officeos.conf" > /tmp/officeos.nginx
  if [ ! -f "$CERT_DIR/fullchain.pem" ]; then
    sed -i '/#__TLS_START__/,/#__TLS_END__/d' /tmp/officeos.nginx
  fi
  install -m 644 /tmp/officeos.nginx /etc/nginx/sites-available/officeos && rm -f /tmp/officeos.nginx
  ln -sf /etc/nginx/sites-available/officeos /etc/nginx/sites-enabled/officeos
  nginx -t
  systemctl reload nginx
}
install -d -m 755 /var/www/letsencrypt
render_nginx

# ---------------------------------------------------------------- direct HTTPS (Mumbai)
# Browsers connect straight to this server instead of via Cloudflare, which routes many
# Indian connections through Europe (~1 s per request). Only ports 80/443 open, nginx only.
say "Opening web ports 80/443 in the firewall"
ufw allow 80/tcp  comment 'Office OS (HTTP -> HTTPS, certificates)' >/dev/null
ufw allow 443/tcp comment 'Office OS (HTTPS)' >/dev/null

if [ "${SKIP_TLS:-0}" = 1 ]; then
  echo "  SKIP_TLS=1: not getting a certificate this run (site stays on the Cloudflare tunnel)."
elif [ ! -f "$CERT_DIR/fullchain.pem" ]; then
  apt-get install -y -q certbot
  say "Waiting for $DOMAIN to point at this server ($IPV4) — switch Cloudflare to 'DNS only' now"
  for i in $(seq 1 90); do
    a="$(dig +short A "$DOMAIN" @1.1.1.1 | tail -1)"
    [ "$a" = "$IPV4" ] && break
    [ $((i % 6)) = 0 ] && echo "  still waiting (DNS shows ${a:-nothing})..."
    sleep 10
  done
  [ "$(dig +short A "$DOMAIN" @1.1.1.1 | tail -1)" = "$IPV4" ] || die "$DOMAIN does not point at $IPV4 yet. Re-run this script once it does."
  say "Getting the HTTPS certificate (Let's Encrypt)"
  certbot certonly --webroot -w /var/www/letsencrypt -d "$DOMAIN" -d "www.$DOMAIN" \
    --non-interactive --agree-tos --register-unsafely-without-email --keep-until-expiring
  render_nginx
fi
# Renewals (certbot's own timer) reload nginx so the new certificate is used.
install -d /etc/letsencrypt/renewal-hooks/deploy
printf '#!/bin/sh\nsystemctl reload nginx\n' > /etc/letsencrypt/renewal-hooks/deploy/officeos-reload-nginx
chmod 755 /etc/letsencrypt/renewal-hooks/deploy/officeos-reload-nginx

# fail2ban: ban addresses that keep hitting the rate limits (e.g. PIN guessing, scraping).
if [ -d /etc/fail2ban/jail.d ]; then
  cat > /etc/fail2ban/jail.d/officeos.conf <<'EOF'
[nginx-limit-req]
enabled  = true
port     = http,https
logpath  = /var/log/nginx/error.log
findtime = 10m
maxretry = 20
bantime  = 1h
EOF
  systemctl reload fail2ban || systemctl restart fail2ban
fi

# ---------------------------------------------------------------- cloudflare tunnel
CF=/etc/cloudflared/config.yml
if [ -f "$CF" ] && ! grep -q "hostname: $DOMAIN\$" "$CF"; then
  say "Adding $DOMAIN to the Cloudflare tunnel"
  latest_bak="$CF.bak.$(date +%Y%m%d%H%M%S)"
  cp "$CF" "$latest_bak"
  # Insert our two hostnames just before the catch-all rule.
  awk -v d="$DOMAIN" '
    /^[[:space:]]*- service: http_status:404/ && !done {
      print "  - hostname: " d;        print "    service: http://127.0.0.1:8095";
      print "  - hostname: www." d;    print "    service: http://127.0.0.1:8095";
      done=1
    }
    { print }' "$latest_bak" > "$CF"
  if cloudflared tunnel --config "$CF" ingress validate; then
    systemctl restart cloudflared
  else
    cp "$latest_bak" "$CF"
    die "Cloudflare tunnel config did not validate; restored the old one."
  fi
fi
TUNNEL_ID="$(grep -E '^tunnel:' "$CF" 2>/dev/null | awk '{print $2}')"
[ -n "$TUNNEL_ID" ] || TUNNEL_ID="$(cloudflared tunnel list 2>/dev/null | awk 'NR>2{print $1; exit}')"

# ---------------------------------------------------------------- checks
say "Checking services"
ok=1
for u in "postgresql@$PG_VER-$PG_CLUSTER" officeos-auth officeos-rest officeos-fn nginx cloudflared; do
  if systemctl is-active --quiet "$u"; then echo "  ok   $u"; else echo "  FAIL $u"; ok=0; fi
done
curl -fs -o /dev/null http://127.0.0.1:8096/auth/v1/health && echo "  ok   auth through nginx" || { echo "  FAIL auth through nginx"; ok=0; }
# PostgREST needs a few seconds after a restart to load the schema.
rest_ok=0
for i in $(seq 1 20); do
  curl -fs -o /dev/null -H "Authorization: Bearer $ANON_KEY" http://127.0.0.1:8096/rest/v1/ && { rest_ok=1; break; }
  sleep 1
done
[ "$rest_ok" = 1 ] && echo "  ok   data API through nginx" || { echo "  FAIL data API through nginx"; ok=0; }
if [ -f "$CERT_DIR/fullchain.pem" ]; then
  curl -fs -o /dev/null --resolve "$DOMAIN:443:$IPV4" "https://$DOMAIN/auth/v1/health" \
    && echo "  ok   direct HTTPS on $IPV4" || { echo "  FAIL direct HTTPS on $IPV4"; ok=0; }
fi
[ "$ok" = 1 ] || die "Something did not start. See: journalctl -u officeos-auth -u officeos-rest -u officeos-fn -n 80"

cat <<EOF

Setup finished.

Next steps:
  1. Cloudflare DNS for $DOMAIN, both "DNS only" (grey cloud):
       A     @    $IPV4        AAAA  @    $IPV6
       CNAME www  $DOMAIN
     (Fallback via the tunnel: CNAME @ ${TUNNEL_ID:-<tunnel-id>}.cfargotunnel.com, proxied.)
  2. Copy the data from Supabase:   sudo bash import-data.sh
  3. From your PC, publish the page: bash vps/deploy.sh
EOF
