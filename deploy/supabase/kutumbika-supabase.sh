#!/usr/bin/env bash
# Runs Kutumbika's own Supabase on the VPS and moves the cloud project into it.
# Guide: docs/deploy/SUPABASE-SELF-HOST.md
#
#   install <api-domain> <email>   set up the server (the cloud project is not touched)
#   secrets                        enter the Edge Function secrets
#   copy                           trial copy; can be repeated, the cloud project is only read
#   backup-cloud                   save the cloud project's database and files as one archive to keep
#   go-live                        stop the cloud project, final copy, switch scheduled jobs on
#   undo-go-live                   open the cloud project again
#   update                         after a deploy: back up, run new database changes, update the Edge Functions
#   lock-tables | unlock-tables    let only logged-in people read the data, or undo that
#   erase-passwords                erase the readable copies of all passwords (cannot be undone)
#   backup | restore <folder> | update-functions | status
#
# Run it as root:  sudo bash deploy/supabase/kutumbika-supabase.sh <command>
set -euo pipefail
umask 077
exec 3<&0 </dev/null   # answers are read from fd 3, so that docker commands cannot swallow what is typed

STACK="${STACK:-/opt/kutumbika-supabase}"
BACKUPS="${BACKUPS:-/var/backups/kutumbika}"
API_PORT="${API_PORT:-8100}"
SITE_URL="${SITE_URL:-https://kutumbika.brandzaha.in}"
CLOUD_REF=cyydprpucjeiscetrdfa
CLOUD_ADDRESS="https://$CLOUD_REF.supabase.co"
CLOUD_URL="${CLOUD_URL:-$CLOUD_ADDRESS}"   # where the files are downloaded from; only rehearsals change it
SUPABASE_REF="${SUPABASE_REF:-self-hosted/v0.8.7}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SECRET_NAMES="FIREBASE_SERVICE_ACCOUNT_JSON FIREBASE_API_KEY FIREBASE_PROJECT_ID RESEND_API_KEY RESEND_FROM
WHATSAPP_ACCESS_TOKEN WHATSAPP_PHONE_NUMBER_ID CLOUDFLARE_ACCOUNT_ID CLOUDFLARE_AI_TOKEN
CASHFREE_APP_ID CASHFREE_SECRET_KEY
RECAPTCHA_ENTERPRISE_SITE_KEY RECAPTCHA_MIN_SCORE RECAPTCHA_SERVICE_ACCOUNT_JSON REQUIRE_RECAPTCHA_FOR_SEND_OTP
BACKUP_EMAIL FEEDBACK_ALERT_EMAIL MAINTENANCE_BILL_AUDIO_URL ONESIGNAL_REST_API_KEY"

say() { echo "==> $*"; }
die() { echo; echo "STOPPED: $*" >&2; exit 1; }
envval() { grep -m1 "^$1=" "$STACK/.env" | cut -d= -f2-; }
setenv() { # setenv KEY VALUE, in the stack's .env
  local v; v="$(printf '%s' "$2" | sed 's/[&|\\]/\\&/g')"
  if grep -q "^$1=" "$STACK/.env"; then sed -i "s|^$1=.*|$1=$v|" "$STACK/.env"; else echo "$1=$2" >> "$STACK/.env"; fi
}
dc() { (cd "$STACK" && docker compose "$@"); }
# SQL on this server. supabase_admin is the superuser of the self-hosted image.
new_sql() { dc exec -T db psql -X -q -U supabase_admin -d postgres -v ON_ERROR_STOP=1 "$@"; }
cloud_env() {
  # shellcheck disable=SC1091
  . "$STACK/.cloud"
  export PGPASSWORD="$CLOUD_DB_PASSWORD" PGSSLMODE="${CLOUD_SSLMODE:-require}"
}
cloud_run() { dc exec -T -e PGPASSWORD -e PGSSLMODE db "$@"; }
cloud_sql() { cloud_run psql -X -q -d "$CLOUD_DB_URL" -v ON_ERROR_STOP=1 "$@"; }
need_stack() { [ -f "$STACK/.env" ] || die "not installed yet. Run the install step first."; }
is_live() { [ -f "$STACK/.live" ]; }
confirm() { # confirm WORD
  local answer; printf 'Type %s to continue: ' "$1"; read -r answer <&3 || true
  [ "$answer" = "$1" ] || die "nothing was changed."
}

wait_healthy() {
  say "Waiting until every service is healthy"
  local bad="" _
  for _ in $(seq 1 60); do
    bad="$(dc ps -a --format '{{.Service}} {{.State}} {{.Health}}' | awk '!($2=="running" && ($3=="healthy" || $3==""))')"
    [ -z "$bad" ] && return 0
    sleep 5
  done
  echo "$bad"; die "these services did not become healthy. See: cd $STACK && docker compose logs --tail 50"
}

# ---------------------------------------------------------------- install
cmd_install() {
  local domain="${1:?usage: install <api-domain> <email>}" email="${2:?usage: install <api-domain> <email>}"
  local cv free_gb mem_mb other t src
  command -v docker >/dev/null || die "Docker is not installed."
  cv="$(docker compose version --short 2>/dev/null | tr -d v)" || die "the Docker Compose plugin is missing."
  [ "$(printf '%s\n2.24.4\n' "$cv" | sort -V | head -1)" = 2.24.4 ] || die "Docker Compose $cv is too old; 2.24.4 or newer is needed."
  for t in git openssl curl ss; do command -v "$t" >/dev/null || die "$t is not installed."; done

  if [ ! -f "$STACK/.env" ]; then
    mem_mb="$(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo)"
    free_gb="$(df -BG --output=avail "$(dirname "$STACK")" | tail -1 | tr -dc 0-9)"
    echo "Available memory: ${mem_mb} MB. Free disk: ${free_gb} GB."
    [ "$mem_mb" -ge 2500 ] || die "at least 2500 MB of available memory is needed, so the other sites are not slowed down. Nothing was changed."
    [ "$free_gb" -ge 15 ] || die "at least 15 GB of free disk is needed. Nothing was changed."
    if ss -ltnH "sport = :$API_PORT" | grep -q .; then
      die "port $API_PORT is already used. Run again with another one in front, e.g. sudo API_PORT=8110 bash ... Nothing was changed."
    fi
    if docker ps -a --format '{{.Names}}' | grep -qxE 'kutumbika-(db|api-gw)|realtime-dev\.supabase-realtime'; then
      die "another Supabase already runs in Docker here (container names clash). Nothing was changed."
    fi
  fi
  if [ -z "${SKIP_HTTPS:-}" ]; then
    command -v nginx >/dev/null && command -v certbot >/dev/null || die "nginx and certbot are needed (deploy/vps/setup-server.sh installs them)."
    getent ahostsv4 "$domain" >/dev/null || die "$domain has no DNS record yet. Add the A record, wait a few minutes and run this again. Nothing was changed."
    other="$(grep -rlF "$domain" /etc/nginx/sites-enabled/ /etc/nginx/conf.d/ 2>/dev/null | grep -v '/kutumbika-api.conf$' || true)"
    [ -z "$other" ] || die "another nginx file already mentions $domain: $other. Nothing was changed."
  fi

  if [ ! -f "$STACK/.env" ]; then
    say "Downloading Supabase ($SUPABASE_REF)"
    src="$(mktemp -d)"
    git -c advice.detachedHead=false clone -q --depth 1 --filter=blob:none --sparse --branch "$SUPABASE_REF" https://github.com/supabase/supabase "$src/s"
    git -C "$src/s" sparse-checkout set docker
    mkdir -p "$STACK"; chmod 755 "$STACK"
    cp -r "$src/s/docker/." "$STACK/"
    rm -rf "${src:?}"
    # The containers do not run as root, so they must be able to read the mounted files.
    chmod -R u=rwX,go=rX "$STACK/volumes"
    say "Generating passwords and keys"
    cp "$STACK/.env.example" "$STACK/.env"
    if ! (cd "$STACK" && sh utils/generate-keys.sh --update-env >/dev/null); then
      rm -f "${STACK:?}/.env"; die "could not generate the keys."
    fi
    rm -f "${STACK:?}/.env.old"
  fi
  cp "$HERE/docker-compose.kutumbika.yml" "$STACK/"
  setenv COMPOSE_FILE docker-compose.yml:docker-compose.kutumbika.yml
  setenv SITE_URL "$SITE_URL"
  setenv SUPABASE_PUBLIC_URL "${API_URL:-https://$domain}"
  setenv API_EXTERNAL_URL "${API_URL:-https://$domain}/auth/v1"
  setenv API_GW_HTTP_PORT "$API_PORT"
  setenv DASHBOARD_USERNAME kutumbika
  setenv STUDIO_DEFAULT_ORGANIZATION Brandzaha
  setenv STUDIO_DEFAULT_PROJECT Kutumbika
  setenv ENABLE_ANONYMOUS_USERS true     # needed by the per-society login rules
  setenv ENABLE_EMAIL_SIGNUP false       # the app does not use Supabase email accounts
  setenv FUNCTIONS_VERIFY_JWT false      # the app has its own login, same as supabase/config.toml
  setenv FUNCTIONS_MEMORY_LIMIT 1g
  [ -f "$STACK/functions.env" ] || echo "PUBLIC_SITE_URL='$SITE_URL'" > "$STACK/functions.env"
  copy_functions

  say "Starting the services (the first time downloads a few GB)"
  dc up -d --quiet-pull
  wait_healthy

  if [ -z "${SKIP_HTTPS:-}" ]; then setup_https "$domain" "$email"; fi

  if [ -z "${SKIP_CRON:-}" ]; then
    say "Nightly backup at 02:30 server time, kept for 14 days in $BACKUPS"
    install -m 755 "$HERE/kutumbika-supabase.sh" /usr/local/sbin/kutumbika-supabase
    printf 'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n30 2 * * * root STACK=%s BACKUPS=%s kutumbika-supabase backup >> /var/log/kutumbika-backup.log 2>&1\n' \
      "$STACK" "$BACKUPS" > /etc/cron.d/kutumbika-backup
    chmod 644 /etc/cron.d/kutumbika-backup
  fi

  echo; echo "Installed. The live app still uses the cloud project."
  show_public
  echo "To see the dashboard login (do not share it):  sudo grep ^DASHBOARD_ $STACK/.env"
}

setup_https() {
  local domain="$1" email="$2" conf=/etc/nginx/sites-available/kutumbika-api.conf log
  say "HTTPS address https://$domain"
  if ! grep -q 'listen .*443' "$conf" 2>/dev/null; then
    sed -e "s/__API_DOMAIN__/$domain/g" -e "s/__API_PORT__/$API_PORT/g" "$HERE/nginx/kutumbika-api.conf" > "$conf"
    chmod 644 "$conf"
    [ -e /proc/net/if_inet6 ] || sed -i '/listen \[::\]/d' "$conf"
    ln -sfn "$conf" /etc/nginx/sites-enabled/kutumbika-api.conf
    if ! log="$(nginx -t 2>&1)"; then
      # Never leave a broken file enabled: it would block the next reload of every other site.
      rm -f /etc/nginx/sites-enabled/kutumbika-api.conf
      echo "$log"; die "nginx rejected the new site, so it was switched off again. Your other sites are unaffected."
    fi
    systemctl reload nginx
  fi
  certbot --nginx -d "$domain" --non-interactive --agree-tos --keep-until-expiring -m "$email" --redirect
}

show_public() {
  echo "These two values are public, so they can be sent in chat:"
  echo "  API address: $(envval SUPABASE_PUBLIC_URL)"
  echo "  Public key:  $(envval ANON_KEY)"
}

copy_functions() {
  local src="$HERE/../../supabase/functions" f
  [ -d "$src" ] || die "the supabase/functions folder is missing. Run this from a full copy of the repository."
  if is_live && [ -n "$(pending_migrations)" ]; then
    die "the new Edge Functions need database changes first. Run the update step instead."
  fi
  for f in "$src"/*/; do
    f="$(basename "$f")"
    rm -rf "${STACK:?}/volumes/functions/${f:?}"
    cp -r "$src/$f" "$STACK/volumes/functions/$f"
  done
  chmod -R u=rwX,go=rX "$STACK/volumes/functions"
}

cmd_update_functions() {
  need_stack; copy_functions
  dc up -d functions; dc restart functions
  say "Edge Functions updated"
}

# ---------------------------------------------------------------- database changes
# The data came from the cloud project with every change up to this one. Later ones are recorded when they are run.
MIGRATED_BY_COPY=20261014120000

pending_migrations() { # the files that were not run on this server yet, oldest first
  local dir="$HERE/../../supabase/migrations" done_list f v
  [ -d "$dir" ] || die "the supabase/migrations folder is missing. Run this from a full copy of the repository."
  done_list=""
  if [ "$(new_sql -Atc "select to_regclass('supabase_migrations.schema_migrations') is not null")" = t ]; then
    done_list="$(new_sql -Atc "select version from supabase_migrations.schema_migrations")"
  fi
  for f in "$dir"/*.sql; do
    v="$(basename "$f")"; v="${v%%_*}"
    if [[ "$v" > "$MIGRATED_BY_COPY" ]] && ! grep -qxF "$v" <<<"$done_list"; then echo "$f"; fi
  done
}

run_migration() { # run_migration <file>: the change and its record are one transaction, so an error changes nothing
  local name version
  name="$(basename "$1" .sql)"; version="${name%%_*}"
  say "Database change: $name"
  {
    echo "set client_min_messages = warning; set role postgres;"   # postgres owns the app's tables
    echo "create schema if not exists supabase_migrations;"
    echo "create table if not exists supabase_migrations.schema_migrations (version text primary key, statements text[], name text);"
    cat "$1"; echo
    echo "insert into supabase_migrations.schema_migrations (version, name) values ('$version', '${name#*_}');"
    echo "notify pgrst, 'reload schema';"
  } | new_sql --single-transaction >/dev/null || die "$name could not be run. It changed nothing."
}

cmd_update() {
  need_stack
  is_live || die "this server is not live yet."
  local pending f
  pending="$(pending_migrations)"
  say "Backup first"; cmd_backup
  if [ -z "$pending" ]; then echo "No new database changes."; fi
  while read -r f; do [ -z "$f" ] || run_migration "$f"; done <<<"$pending"
  cmd_update_functions
  wait_healthy
  say "Update finished"
}

need_login_rules() {
  need_stack
  [ "$(new_sql -Atc "select to_regprocedure('private.lock_tables()') is not null")" = t ] || die "run the update step first."
}
cmd_lock_tables() {
  need_login_rules
  echo "From now on only logged-in people can read the data. Everyone has to log in once more, and app versions from before 2.0 show no data."
  confirm LOCK
  new_sql -c "set role postgres" -c "select private.lock_tables()" >/dev/null
  say "Closed. To undo: unlock-tables"
}
cmd_unlock_tables() {
  need_login_rules
  new_sql -c "set role postgres" -c "select private.unlock_tables()" >/dev/null
  say "Open again"
}
cmd_erase_passwords() {
  need_login_rules
  echo "This erases the readable copies of all passwords. Logins keep working in the new versions of the web app and the app only."
  echo "It cannot be undone. Check first that every kind of login works in the new versions."
  confirm ERASE
  say "Backup first"; cmd_backup
  new_sql -c "set role postgres" -c "select private.retire_plaintext_credentials()" >/dev/null
  say "Erased. The backups of the last 14 days still contain them"
}

# ---------------------------------------------------------------- secrets
cmd_secrets() {
  need_stack
  local name val
  echo "Paste each value and press Enter. It is not shown. Press Enter alone to skip a value or keep it as it is."
  for name in $SECRET_NAMES; do
    echo
    if grep -q "^$name=" "$STACK/functions.env"; then echo "$name (already set)"; else echo "$name (not set)"; fi
    case "$name" in
      *_JSON)
        echo "Type the path of the JSON file on this server:"; read -r val <&3 || true
        [ -n "$val" ] || continue
        [ -f "$val" ] || { echo "No such file, skipped."; continue; }
        val="$(tr -d '\r\n' < "$val")"
        case "$val" in \{*\}) ;; *) echo "That is not a JSON file, skipped."; continue ;; esac ;;
      *) read -rs val <&3 || true; [ -n "$val" ] || continue ;;
    esac
    case "$val" in *\'*) echo "Values that contain ' are not supported, skipped."; continue ;; esac
    { grep -v "^$name=" "$STACK/functions.env" || true; printf "%s='%s'\n" "$name" "$val"; } > "$STACK/functions.env.new"
    mv "$STACK/functions.env.new" "$STACK/functions.env"
    echo "Saved."
  done
  dc up -d functions
  say "Edge Functions restarted with these values"
}

# ---------------------------------------------------------------- what to copy
SYSTEM_SCHEMAS="information_schema auth storage realtime _realtime extensions graphql graphql_public vault pgbouncer
supabase_functions cron net pgsodium pgsodium_masks pgtle pgmq _analytics _supavisor"
SYSTEM_SQL="$(printf "'%s'," $SYSTEM_SCHEMAS)''"
APP_SCHEMAS_SQL="select nspname from pg_namespace where nspname !~ '^pg_' and nspname not in ($SYSTEM_SQL) order by nspname <> 'public', nspname"
COUNTS_SQL="select format('%I.%I', schemaname, tablename) || ' ' ||
    (xpath('/row/c/text()', query_to_xml(format('select count(*) c from %I.%I', schemaname, tablename), false, true, '')))[1]
  from pg_tables where schemaname !~ '^pg_' and schemaname not in ($SYSTEM_SQL) order by 1"
FILES_WHERE="from storage.objects where name !~ '(^|/)[.]emptyFolderPlaceholder\$'"
FILES_SQL="select json_build_object('bucket', bucket_id, 'name', name, 'type', metadata->>'mimetype', 'cache', metadata->>'cacheControl') $FILES_WHERE"
HAVE_SQL="select json_build_object('bucket', bucket_id, 'name', name, 'have', true) $FILES_WHERE"
# The parts below live outside the app's own schemas, so a dump of those schemas does not include them.
CRON_SQL="select format('select cron.schedule(%L, %L, %L);', coalesce(jobname, 'job-' || jobid), schedule, command) from cron.job"
EXT_SQL="select format('create extension if not exists %I with schema %I;', e.extname, n.nspname)
  from pg_extension e join pg_namespace n on n.oid = e.extnamespace
  where e.extname not in ('plpgsql', 'pg_cron', 'pg_net', 'pg_graphql', 'supabase_vault', 'pgsodium', 'pgjwt')"
PUBLICATION_SQL="select format('alter publication supabase_realtime add table %I.%I;', schemaname, tablename)
  from pg_publication_tables where pubname = 'supabase_realtime' and schemaname !~ '^realtime'"
POLICY_SQL="select format('drop policy if exists %1\$I on storage.%2\$I; create policy %1\$I on storage.%2\$I as %3\$s for %4\$s to %5\$s%6\$s%7\$s;',
    policyname, tablename, permissive, cmd,
    (select string_agg(case when r = 'public' then 'public' else quote_ident(r) end, ', ') from unnest(roles) r),
    ' using (' || qual || ')', ' with check (' || with_check || ')')
  from pg_policies where schemaname = 'storage'"
BUCKET_SQL="select format('insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values (%L, %L, %L, %L, %L)
    on conflict (id) do update set public = excluded.public, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;',
    id, name, public, file_size_limit, allowed_mime_types) from storage.buckets"

# Builds the SQL that replaces the app's schemas on this server. It is run as one transaction, so an error changes nothing.
build_load() { # build_load <out> <dump.sql> <ext.sql> <extra.sql> <schemas...>
  local out="$1" dump="$2" ext="$3" extra="$4" s; shift 4
  {
    echo "set client_min_messages = warning;"
    for s in "$@"; do echo "drop schema if exists \"$s\" cascade;"; done
    echo "create schema public authorization pg_database_owner;"
    echo "create extension if not exists pg_net with schema extensions;"
    cat "$ext"
    # Create everything as postgres, like in the cloud. Only a superuser may set supabase_admin's defaults, and nothing needs them.
    echo "set role postgres;"
    sed -e '/^CREATE SCHEMA public;$/d' -e '/^ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin /d' \
      -e '/^ALTER PUBLICATION supabase_realtime ADD TABLE /d' "$dump"   # those come from $extra
    echo "reset role; reset search_path; reset row_security;"
    # A stopped cloud project has no usage grant, and new tables must stay reachable like before the move.
    cat <<'SQL'
grant usage on schema public to postgres, anon, authenticated, service_role;
alter default privileges for role postgres in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges for role postgres in schema public grant all on sequences to anon, authenticated, service_role;
alter default privileges for role postgres in schema public grant all on functions to anon, authenticated, service_role;
SQL
    cat "$extra"
    echo "notify pgrst, 'reload schema';"
  } > "$out"
}

load_cron() { # load_cron <cron.sql>: replaces the scheduled jobs
  new_sql -c "set client_min_messages = warning" -c "create extension if not exists pg_cron" -c "select cron.unschedule(jobid) from cron.job" >/dev/null
  { echo "set role postgres;"; cat "$1"; } | new_sql >/dev/null
}
set_cron_active() { new_sql -c "select cron.alter_job(jobid, active := $1) from cron.job" >/dev/null; }

# ---------------------------------------------------------------- copy
ask_cloud() {
  if [ ! -f "$STACK/.cloud" ]; then
    local url pw key
    echo "Three values from the dashboard of the old Supabase project. They stay on this server."
    echo "1. Connect > Session pooler: paste the connection string (postgresql://...:5432/postgres)"; read -r url <&3
    # Whatever stands between the user name and the last @ is a placeholder or a password: it is asked for separately.
    url="$(sed -E 's#^[[:space:]]*(postgres(ql)?://[^:@/]+):.*@#\1@#; s#[[:space:]]+$##' <<<"$url")"
    [[ "$url" =~ ^postgres(ql)?://[^:@/]+@[^/@]+/[a-z]+ ]] || die "that is not a connection string. It starts with postgresql:// and is under Connect > Session pooler."
    echo "2. Database password (it is not shown while you type)"; read -rs pw <&3
    echo "3. service_role or secret key, from Project Settings > API Keys (not shown)"; read -rs key <&3
    { [ -n "$pw" ] && [ -n "$key" ]; } || die "the password and the key are both needed."
    printf 'CLOUD_DB_URL=%q\nCLOUD_DB_PASSWORD=%q\nCLOUD_SERVICE_KEY=%q\n' "$url" "$pw" "$key" > "$STACK/.cloud"
  fi
  cloud_env
  if ! cloud_sql -Atc 'select 1' >/dev/null; then
    is_live || [ -s "$STACK/.cloud-jobs" ] || rm -f "${STACK:?}/.cloud"
    die "could not sign in to the old database. Check the connection string and the password, then run this again."
  fi
}

cmd_copy() {
  need_stack
  ! is_live || die "this server is already live. Copying again would erase its data."
  ask_cloud
  copy_from_cloud
  echo; echo "Trial copy finished and checked. The live app still uses the cloud project."
  echo "Scheduled jobs stay switched off here until go-live, so residents do not get anything twice."
  show_public
}

copy_from_cloud() {
  local w="$STACK/migration" ver users new_url s args=() schemas=()
  mkdir -p "$w"
  new_url="$(envval SUPABASE_PUBLIC_URL)"
  ver="$(cloud_sql -Atc 'show server_version_num')"
  [ "$ver" -lt 180000 ] || die "the cloud database is a newer PostgreSQL ($ver) than the 17 on this server."
  mapfile -t schemas < <(cloud_sql -Atc "$APP_SCHEMAS_SQL")
  [ "${schemas[0]:-}" = public ] || die "could not read the list of schemas."
  users="$(cloud_sql -Atc 'select count(*) from auth.users')"
  [ "$users" = 0 ] || echo "NOTE: the cloud project has $users Supabase Auth accounts. The app does not use them, so they are not copied."
  for s in "${schemas[@]}"; do args+=(-n "$s"); done

  say "Exporting the cloud database (${schemas[*]})"
  cloud_run pg_dump -d "$CLOUD_DB_URL" --no-owner "${args[@]}" > "$w/dump.sql"
  cloud_sql -At > "$w/ext.sql" <<<"$EXT_SQL;"
  cloud_sql -At > "$w/extra.sql" <<<"$PUBLICATION_SQL; $BUCKET_SQL; $POLICY_SQL;"
  : > "$w/cron.sql"
  if [ "$(cloud_sql -Atc "select to_regclass('cron.job') is not null")" = t ]; then cloud_sql -At > "$w/cron.sql" <<<"$CRON_SQL;"; fi
  cloud_sql -At > "$w/files.jsonl" <<<"$FILES_SQL;"
  # Rows and jobs hold full addresses of the old project. Database jobs reach the functions inside Docker.
  sed -i -e "s|$CLOUD_ADDRESS/functions/v1|http://api-gw:8000/functions/v1|g" -e "s|$CLOUD_ADDRESS|$new_url|g" "$w/dump.sql" "$w/cron.sql"

  say "Loading it into this server"
  build_load "$w/load.sql" "$w/dump.sql" "$w/ext.sql" "$w/extra.sql" "${schemas[@]}"
  new_sql --single-transaction < "$w/load.sql" > /dev/null
  load_cron "$w/cron.sql"
  set_cron_active false
  new_sql -c analyze

  say "Copying $(wc -l < "$w/files.jsonl") files"
  new_sql -At > "$w/have.jsonl" <<<"$HAVE_SQL;"
  cat "$w/files.jsonl" "$w/have.jsonl" | copy_files || die "some files could not be copied. Run this step again."

  say "Checking"
  cloud_sql -At > "$w/counts-cloud.txt" <<<"$COUNTS_SQL;"
  new_sql -At > "$w/counts-new.txt" <<<"$COUNTS_SQL;"
  if ! diff "$w/counts-cloud.txt" "$w/counts-new.txt"; then
    [ -z "${FINAL:-}" ] || die "row counts differ (< cloud, > this server)."
    echo "Row counts differ (< cloud, > this server). In a trial copy that is normal if someone used the app meanwhile."
  fi
  new_sql -At > "$w/have.jsonl" <<<"$HAVE_SQL;"
  [ "$(wc -l < "$w/files.jsonl")" = "$(wc -l < "$w/have.jsonl")" ] || die "the number of files differs."
  s="select count(*) from pg_policies where schemaname = 'storage'"
  [ "$(new_sql -Atc "$s")" -ge "$(cloud_sql -Atc "$s")" ] || die "storage rules are missing."
  if grep -qF "$CLOUD_REF" "$w/load.sql"; then
    echo "NOTE: these lines still mention the old project:"; grep -nF "$CLOUD_REF" "$w/load.sql" | cut -c1-200 | head
  fi
  echo "$(wc -l < "$w/counts-new.txt") tables, $(awk '{s+=$NF} END {print s+0}' "$w/counts-new.txt") rows and $(wc -l < "$w/have.jsonl") files match the cloud project."
  # The export holds personal data: only the counts are kept.
  rm -f "${w:?}"/dump.sql "${w:?}"/load.sql "${w:?}"/ext.sql "${w:?}"/extra.sql "${w:?}"/cron.sql "${w:?}"/files.jsonl "${w:?}"/have.jsonl
}

copy_files() { # file lists on stdin; Node comes from the postgres-meta image
  OLD_URL="$CLOUD_URL" OLD_KEY="$CLOUD_SERVICE_KEY" \
  NEW_URL="http://127.0.0.1:$(envval API_GW_HTTP_PORT)" NEW_KEY="$(envval SERVICE_ROLE_KEY)" \
    docker run --rm -i --network host -e OLD_URL -e OLD_KEY -e NEW_URL -e NEW_KEY --entrypoint node \
    "$(docker inspect -f '{{.Config.Image}}' kutumbika-meta)" --input-type=module -e "$(cat "$HERE/storage-copy.mjs")"
}

# ---------------------------------------------------------------- backup of the cloud project
# An archive for the owner to keep. Nothing in it is changed, so addresses still point to the cloud project.
cmd_backup_cloud() {
  need_stack
  ask_cloud
  local name d s t args=() schemas=() out="${CLOUD_BACKUPS:-/root}"
  name="kutumbika-old-supabase-$(date +%F_%H%M%S)"; d="$out/$name"
  mkdir -p "$d/files"
  # shellcheck disable=SC2064
  trap "rm -rf '${d:?}'" EXIT   # only a complete archive stays
  mapfile -t schemas < <(cloud_sql -Atc "$APP_SCHEMAS_SQL")
  [ "${schemas[0]:-}" = public ] || die "could not read the list of schemas."
  for s in "${schemas[@]}"; do args+=(-n "$s"); done

  say "Saving the database (${schemas[*]})"
  cloud_run pg_dump -d "$CLOUD_DB_URL" --no-owner "${args[@]}" > "$d/database.sql"
  # Supabase's own tables: only the data, and only of the tables that the project's owner may read.
  args=()
  while read -r t; do args+=(-t "$t"); done < <(cloud_sql -Atc "select format('%I.%I', n.nspname, c.relname) from pg_class c
    join pg_namespace n on n.oid = c.relnamespace where n.nspname in ('auth', 'storage') and c.relkind in ('r', 'p') and has_table_privilege(c.oid, 'select')")
  [ "${#args[@]}" -gt 0 ] || die "could not read the accounts and the file list."
  cloud_run pg_dump -d "$CLOUD_DB_URL" --no-owner --data-only "${args[@]}" > "$d/accounts-and-file-list.sql"
  { echo "$EXT_SQL;"; echo "$PUBLICATION_SQL; $BUCKET_SQL; $POLICY_SQL;"; } | cloud_sql -At > "$d/extensions-buckets-rules.sql"
  if [ "$(cloud_sql -Atc "select to_regclass('cron.job') is not null")" = t ]; then cloud_sql -At > "$d/scheduled-jobs.sql" <<<"$CRON_SQL;"; fi

  say "Saving the files"
  cloud_sql -At > "$d/file-list.jsonl" <<<"select json_build_object('bucket', bucket_id, 'name', name, 'size', metadata->>'size') $FILES_WHERE;"
  OLD_URL="$CLOUD_URL" OLD_KEY="$CLOUD_SERVICE_KEY" docker run --rm -i --user 0 --network host -e OLD_URL -e OLD_KEY -v "$d/files:/out" --entrypoint node \
    "$(docker inspect -f '{{.Config.Image}}' kutumbika-meta)" --input-type=module -e "$(cat "$HERE/storage-download.mjs")" < "$d/file-list.jsonl" \
    || die "some files could not be saved. Run this again."

  say "Checking"
  for t in database accounts-and-file-list; do
    tail -n 5 "$d/$t.sql" | grep -q '^-- PostgreSQL database dump complete' || die "$t.sql is not complete. Run this again."
  done
  cloud_sql -At <<<"$COUNTS_SQL;" | LC_ALL=C sort > "$d/row-counts.txt"
  awk 'n == "" && /^COPY / {t = $2; n = 0; next} n != "" && /^\\\.$/ {print t, n; n = ""; next} n != "" {n++}' "$d/database.sql" \
    | LC_ALL=C sort | diff "$d/row-counts.txt" - \
    || die "the backup and the database differ (< database, > backup). Someone may have used the app meanwhile: run this again."
  [ "$(find "$d/files" -type f | wc -l)" = "$(wc -l < "$d/file-list.jsonl")" ] || die "the number of files differs. Run this again."
  s="$(wc -l < "$d/row-counts.txt") tables, $(awk '{s+=$NF} END {print s+0}' "$d/row-counts.txt") rows and $(wc -l < "$d/file-list.jsonl") files"
  tar -czf "$d.tar.gz" -C "$out" "$name"
  gzip -t "$d.tar.gz"
  echo; echo "Backup complete: $s match the cloud project."
  echo "$d.tar.gz ($(du -h "$d.tar.gz" | cut -f1))"
  echo "It holds personal data and passwords. Keep it private."
}

# ---------------------------------------------------------------- go live / undo
# Without USAGE on the schema, the old project's API, functions and database functions stop answering the apps,
# while its data stays as it is. One GRANT opens it again.
CLOUD_ROLES="public, anon, authenticated, service_role"
unfreeze_cloud() {
  cloud_sql -c "grant usage on schema public to $CLOUD_ROLES"
  if [ -s "$STACK/.cloud-jobs" ]; then
    cloud_sql -c "select cron.alter_job(jobid, active := true) from cron.job where jobid in ($(paste -sd, "$STACK/.cloud-jobs"))" >/dev/null
  fi
  rm -f "${STACK:?}/.cloud-jobs"
}

cmd_go_live() {
  need_stack
  ! is_live || die "this server is already live."
  [ -f "$STACK/.cloud" ] || die "run a trial copy first."
  ask_cloud
  echo "The old project stops answering now, so the app is offline until the new version of the site is deployed."
  echo "Anything entered on this server while testing is replaced by the cloud data."
  confirm MOVE

  say "Stopping the old project"
  : > "$STACK/.cloud-jobs"
  if [ "$(cloud_sql -Atc "select to_regclass('cron.job') is not null")" = t ]; then
    cloud_sql -Atc "select jobid from cron.job where active" > "$STACK/.cloud-jobs"
  fi
  trap 'echo; echo "The move did not finish. Opening the old project again."; unfreeze_cloud && echo "The app works on the old project as before."' EXIT
  if [ -s "$STACK/.cloud-jobs" ]; then
    cloud_sql -c "select cron.alter_job(jobid, active := false) from cron.job" >/dev/null
  fi
  cloud_sql -c "revoke usage on schema public from $CLOUD_ROLES"
  [ "$(cloud_sql -Atc "select has_schema_privilege('anon', 'public', 'usage') or has_schema_privilege('service_role', 'public', 'usage')")" = f ] \
    || die "the old project could not be stopped."
  sleep 5   # let requests that already started finish

  FINAL=1 copy_from_cloud
  set_cron_active true
  touch "$STACK/.live"
  trap - EXIT
  say "First backup"
  cmd_backup
  echo; echo "This server now holds the live data. The web app must be deployed with these values:"
  show_public
}

cmd_undo_go_live() {
  need_stack
  [ -f "$STACK/.cloud" ] || die "the old project's sign-in details are no longer saved here."
  cloud_env
  echo "The old project will answer again. Anything entered since go-live exists only on this server."
  confirm UNDO
  set_cron_active false
  unfreeze_cloud
  rm -f "${STACK:?}/.live"
  echo "Done. The web app must be deployed with the old address and key again."
}

# ---------------------------------------------------------------- backup / restore
cmd_backup() {
  need_stack
  local d tmp
  d="$BACKUPS/$(date +%F_%H%M%S)"; tmp="$d.partial"
  mkdir -p "$tmp"
  dc exec -T db pg_dump -U supabase_admin -d postgres -Fc > "$tmp/db.dump"
  new_sql -At > "$tmp/ext.sql" <<<"$EXT_SQL;"
  new_sql -At > "$tmp/extra.sql" <<<"$PUBLICATION_SQL; $POLICY_SQL;"
  : > "$tmp/cron.sql"
  if [ "$(new_sql -Atc "select to_regclass('cron.job') is not null")" = t ]; then new_sql -At > "$tmp/cron.sql" <<<"$CRON_SQL where active;"; fi
  # Storage keeps each file's type in extended attributes, so a plain tar would lose it.
  tar --xattrs --xattrs-include='*' -czf "$tmp/storage.tgz" -C "$STACK/volumes" storage
  cp "$STACK/.env" "$tmp/env"
  cp "$STACK/functions.env" "$tmp/functions.env"
  mv "$tmp" "$d"
  find "${BACKUPS:?}" -mindepth 1 -maxdepth 1 -type d -name '20*' -mtime +14 -exec rm -rf {} +
  echo "$(date '+%F %T') backup saved in $d ($(du -sh "$d" | cut -f1))"
}

cmd_restore() {
  need_stack
  local d="${1:?usage: restore <backup folder>}" w s tables args=() schemas=()
  { [ -s "$d/db.dump" ] && [ -s "$d/storage.tgz" ]; } || die "$d is not a complete backup."
  d="$(cd "$d" && pwd)"
  echo "This replaces all data on this server with the backup in $d."
  confirm RESTORE
  say "Backing up the current state first"; cmd_backup
  w="$(mktemp -d)"
  mapfile -t schemas < <(dc exec -T db pg_restore -l < "$d/db.dump" | awk '$4 == "SCHEMA" && $5 == "-" {print $6}' | grep -vxE "$(echo $SYSTEM_SCHEMAS | tr ' ' '|')" | grep -vx public)
  schemas=(public "${schemas[@]}")
  for s in "${schemas[@]}"; do args+=(-n "$s"); done
  # pg_restore -n leaves out the schemas themselves and their grants, so those come first from the full list.
  dc exec -T db pg_restore -l < "$d/db.dump" | grep -E " (SCHEMA -|(ACL|COMMENT) - SCHEMA) ($(IFS='|'; echo "${schemas[*]}")) " > "$w/schemas.list"
  dc cp "$w/schemas.list" db:/tmp/schemas.list
  dc exec -T db pg_restore --no-owner -f - -L /tmp/schemas.list < "$d/db.dump" > "$w/dump.sql"
  dc exec -T db pg_restore --no-owner -f - "${args[@]}" < "$d/db.dump" >> "$w/dump.sql"
  build_load "$w/load.sql" "$w/dump.sql" "$d/ext.sql" "$d/extra.sql" "${schemas[@]}"
  tables="$(new_sql -Atc "select string_agg(format('%I.%I', schemaname, tablename), ', ') from pg_tables where schemaname in ('auth', 'storage') and tablename not in ('schema_migrations', 'migrations')")"
  {
    # Also those that a later database change added, or that change would count as already run.
    for s in "${schemas[@]}" $(new_sql -Atc "$APP_SCHEMAS_SQL"); do echo "drop schema if exists \"$s\" cascade;"; done
    # Accounts and the file list go back first, because app tables can refer to them.
    echo "truncate $tables cascade;"
    echo "set client_min_messages = warning; set session_replication_role = replica;"
    dc exec -T db pg_restore --data-only -n auth -n storage -f - < "$d/db.dump" \
      | awk '/^COPY (auth\.schema_migrations|storage\.migrations) /{skip = 1} !skip {print} skip && /^\\\.$/ {skip = 0}'
    echo "reset session_replication_role; reset search_path; reset row_security;"
    cat "$w/load.sql"
  } > "$w/all.sql"
  new_sql --single-transaction < "$w/all.sql" >/dev/null || die "the backup could not be loaded. The data on this server was not changed."
  load_cron "$d/cron.sql"
  dc stop storage
  find "${STACK:?}/volumes/storage" -mindepth 1 -delete
  tar --xattrs --xattrs-include='*' -xzf "$d/storage.tgz" -C "$STACK/volumes"
  dc up -d; dc restart rest auth storage
  wait_healthy
  rm -rf "${w:?}"
  say "Restored from $d"
}

cmd_status() {
  need_stack
  dc ps --format 'table {{.Service}}\t{{.Status}}'
  if is_live; then echo "Live: yes"; else echo "Live: no, the app still uses the cloud project"; fi
  # shellcheck disable=SC2046
  docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}' $(dc ps -q)
  echo "Latest backups:"; find "$BACKUPS" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -r | head -3
  show_public
}

[ "$(id -u)" -eq 0 ] || die "run this with sudo."
c="${1:-}"; shift || true
case "$c" in
  install) cmd_install "$@" ;;
  secrets) cmd_secrets ;;
  copy) cmd_copy ;;
  backup-cloud) cmd_backup_cloud ;;
  go-live) cmd_go_live ;;
  undo-go-live) cmd_undo_go_live ;;
  backup) cmd_backup ;;
  restore) cmd_restore "$@" ;;
  update) cmd_update ;;
  update-functions) cmd_update_functions ;;
  lock-tables) cmd_lock_tables ;;
  unlock-tables) cmd_unlock_tables ;;
  erase-passwords) cmd_erase_passwords ;;
  status) cmd_status ;;
  *) sed -n '2,16p' "$0"; exit 1 ;;
esac
