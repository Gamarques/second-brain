#!/usr/bin/env bash
# Restore a Second Brain backup made by tools/backup.sh (docs/plano-backup-restore.md).
#
# Usage:
#   tools/restore.sh [--force-empty-target] [--accept-unverified-key] DUMP_FILE [-- COMPOSE COMMAND...]
#
# DUMP_FILE is second-brain-<UTC>.dump; second-brain-<UTC>.manifest.json must
# sit next to it. The compose invocation comes from the arguments after "--",
# else from SB_COMPOSE (split on whitespace), else "docker compose" in the
# current directory (see tools/backup.sh for a development example).
#
# Refuses, with a one-line reason and without changing anything, when:
#   - the dump or its manifest is missing, or the dump's SHA-256 differs;
#   - SECOND_BRAIN_CONFIG_ENCRYPTION_KEY is missing from the target env;
#   - the target's SECOND_BRAIN_CONFIG_ENCRYPTION_KEY is not the key the backup
#     was made with: the manifest's encryption_key_fingerprint (HMAC-SHA256
#     keyed with the key over "second-brain-backup-key-check-v1", computed in
#     the engine image) differs from the one recomputed on the target. A
#     manifest without a fingerprint (older backup) is refused unless
#     --accept-unverified-key is given; that flag never bypasses a mismatch;
#   - the dump's migration history is newer than (or not part of) the
#     migrations shipped in the target image;
#   - a live embedding space in the dump uses another model than the target's
#     OPENROUTER_EMBEDDING_MODEL, or other dimensions than 1536;
#   - the target database already has rows, unless --force-empty-target is
#     given AND the operator types "RESTORE <database>" on standard input.
#
# Procedure: stop engine, admin, automation-worker and auth; create a NEW
# database; pg_restore --no-owner --no-privileges --exit-on-error into it;
# check row counts against the manifest and re-check the migration ledger and
# embedding spaces inside the restored data; then, in one transaction, rename
# the live database to <db>_pre_restore_<UTC> and the new one to <db>; start
# the services that were running before. Any failure before the swap drops the
# new database and restarts the stopped services, so the previous database is
# never modified. The previous database is kept; drop it once the restore is
# verified (the command is printed at the end).
#
# Exit codes: 0 restored, 2 refused by a guard, 1 any other failure.
#
# SECURITY: the dump holds every secret in the deployment. Delete the dump and
# its manifest from every intermediate disk after use. This script never
# prints dump content, keys, or passwords.
set -euo pipefail
umask 077
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'
# docker compose run/exec read standard input; keep the operator's input on
# fd 3 for the confirmation prompt so no docker call can consume it.
exec 3<&0 </dev/null

# The vector columns and embedding_spaces_dimensions_check are fixed at 1536.
readonly TARGET_EMBEDDING_DIMENSIONS=1536
readonly DEFAULT_EMBEDDING_MODEL="google/gemini-embedding-001"
readonly STOP_SERVICES="engine admin automation-worker auth"

die() {
  printf 'restore: %s\n' "$*" >&2
  exit 1
}

refuse() {
  printf 'restore: refused: %s\n' "$*" >&2
  exit 2
}

usage() {
  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
}

force_empty_target=0
accept_unverified_key=0
dump_path=""
compose_cmd=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --force-empty-target)
      force_empty_target=1
      shift
      ;;
    --accept-unverified-key)
      accept_unverified_key=1
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    --)
      shift
      compose_cmd=("$@")
      break
      ;;
    -*) die "unknown option: $1 (see --help)" ;;
    *)
      [ -z "$dump_path" ] || die "only one dump file can be restored"
      dump_path="$1"
      shift
      ;;
  esac
done
if [ "${#compose_cmd[@]}" -eq 0 ]; then
  read -r -a compose_cmd <<<"${SB_COMPOSE:-docker compose}"
fi
[ "${#compose_cmd[@]}" -gt 0 ] || die "empty compose command"
[ -n "$dump_path" ] || die "missing DUMP_FILE (see --help)"

compose() {
  "${compose_cmd[@]}" "$@"
}

host_path() {
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -w "$1"
  else
    printf '%s\n' "$1"
  fi
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    die "sha256sum or shasum is required"
  fi
}

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\t'/\\t}"
  s="${s//$'\r'/}"
  s="${s//$'\n'/\\n}"
  printf '%s' "$s"
}

engine_field() {
  printf '%s\n' "$1" | awk -v key="$2" '
    /^[^ ]/ { in_engine = 0; next }
    /^  [^ ]/ { in_engine = ($0 == "  engine:"); next }
    in_engine {
      line = $0
      sub(/^ +/, "", line)
      if (index(line, key ": ") == 1) { print substr(line, length(key) + 3); exit }
    }' | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/"
}

# Scalar top-level value from the manifest written by backup.sh (one key per
# line). Strings keep their JSON escaping.
manifest_value() {
  sed -n "s/^  \"$1\": \(.*\)\$/\1/p" "$manifest_path" | head -n 1 | tr -d '\r' |
    sed -e 's/,$//' -e 's/^"\(.*\)"$/\1/'
}

# "name count" for each table in the manifest, sorted by name.
manifest_tables() {
  tr -d '\r' <"$manifest_path" | awk '
    /^  "tables": \{/ { inside = 1; next }
    inside && /^  \}/ { exit }
    inside {
      line = $0
      sub(/,$/, "", line)
      if (match(line, /^    "[^"]+": [0-9]+$/)) {
        split(line, parts, "\": ")
        name = parts[1]; sub(/^    "/, "", name)
        print name " " parts[2]
      }
    }' | LC_ALL=C sort
}

# "status|model|dimensions" for each embedding space in the manifest.
manifest_spaces() {
  tr -d '\r' <"$manifest_path" | awk '
    /^  "embedding_spaces": \[/ { inside = 1; next }
    inside && /^  \]/ { exit }
    inside { print }' |
    sed -n 's/.*"model": "\(\([^"\\]\|\\.\)*\)", "model_revision".*"dimensions": \([0-9]*\), "status": "\([a-z]*\)".*/\4|\1|\3/p'
}

# HMAC-SHA256 keyed with SECOND_BRAIN_CONFIG_ENCRYPTION_KEY over a fixed
# string. Runs node inside the engine image, so the key stays in the container
# environment and never reaches this shell or a command line. tools/backup.sh
# has the same function; keep both in sync.
key_fingerprint() {
  compose run --rm --no-deps -T --entrypoint node engine -e \
    "const k=process.env.SECOND_BRAIN_CONFIG_ENCRYPTION_KEY||'';if(!k)process.exit(3);process.stdout.write(require('crypto').createHmac('sha256',k).update('second-brain-backup-key-check-v1').digest('hex'))" \
    2>/dev/null | tr -d '\r'
}

is_fingerprint() {
  [[ "$1" =~ ^[0-9a-f]{64}$ ]]
}

is_uint() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# Runs SQL as the database owner inside the postgres container. $1 = database.
psql_in() {
  compose exec -T -e SB_DB="$1" postgres sh -c \
    'exec psql -X -q -At -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$SB_DB"' | tr -d '\r'
}

# ---------------------------------------------------------------- guards
# Guard: dump and manifest present.
case "$dump_path" in
  *.dump) ;;
  *) refuse "expected a .dump file, got: $dump_path" ;;
esac
manifest_path="${dump_path%.dump}.manifest.json"
[ -f "$dump_path" ] || refuse "dump file not found: $dump_path"
[ -f "$manifest_path" ] || refuse "manifest not found next to the dump: $manifest_path"
[ "$(manifest_value format)" = "second-brain-backup/v1" ] || refuse "unsupported or unreadable manifest: $manifest_path"

# Guard: SHA-256.
expected_sha="$(manifest_value dump_sha256)"
actual_sha="$(sha256_of "$dump_path")"
[ -n "$expected_sha" ] && [ "$expected_sha" = "$actual_sha" ] ||
  refuse "dump SHA-256 does not match the manifest (corrupted or wrong file)"

manifest_migrations="$(manifest_value migrations_count)"
manifest_migration_at="$(manifest_value migrations_max_created_at)"
is_uint "$manifest_migrations" && is_uint "$manifest_migration_at" ||
  refuse "manifest has no valid migration fields"
[ -n "$(manifest_tables)" ] || refuse "manifest lists no tables"

command -v docker >/dev/null 2>&1 || die "docker is not installed"

# Guard: target environment. Compose interpolation itself fails when the key
# is unset; the captured configuration is never printed.
if ! target_config="$(compose config engine 2>&1)"; then
  if printf '%s\n' "$target_config" | grep -q 'SECOND_BRAIN_CONFIG_ENCRYPTION_KEY'; then
    unset target_config
    refuse "SECOND_BRAIN_CONFIG_ENCRYPTION_KEY is missing from the target environment"
  fi
  unset target_config
  die "docker compose config failed for the target; check the compose command and its env files"
fi
[ -n "$(engine_field "$target_config" SECOND_BRAIN_CONFIG_ENCRYPTION_KEY)" ] ||
  refuse "SECOND_BRAIN_CONFIG_ENCRYPTION_KEY is missing from the target environment"
target_model="$(engine_field "$target_config" OPENROUTER_EMBEDDING_MODEL)"
unset target_config
[ -n "$target_model" ] || target_model="$DEFAULT_EMBEDDING_MODEL"

# Guard: the target must use the same encryption key as the backup, or the
# encrypted configuration in the dump is unreadable.
check_encryption_key() {
  local expected actual
  expected="$(manifest_value encryption_key_fingerprint)"
  if [ -z "$expected" ]; then
    [ "$accept_unverified_key" -eq 1 ] ||
      refuse "the manifest has no encryption_key_fingerprint (backup made before key checks); rerun with --accept-unverified-key only if the target uses the source's SECOND_BRAIN_CONFIG_ENCRYPTION_KEY"
    printf 'restore: warning: the encryption key was NOT verified (--accept-unverified-key)\n' >&2
    return 0
  fi
  is_fingerprint "$expected" || refuse "the manifest has an invalid encryption_key_fingerprint"
  actual="$(key_fingerprint)" && is_fingerprint "$actual" ||
    die "could not compute the SECOND_BRAIN_CONFIG_ENCRYPTION_KEY fingerprint in the target image"
  [ "$actual" = "$expected" ] ||
    refuse "encryption key fingerprint mismatch: the target's SECOND_BRAIN_CONFIG_ENCRYPTION_KEY is not the key the backup was made with"
}
check_encryption_key

# Guard: embedding model and dimensions. $1 = "status|model|dimensions" lines.
check_embedding_spaces() {
  local status model dimensions
  while IFS='|' read -r status model dimensions; do
    [ -n "$status" ] || continue
    case "$status" in active | preparing) ;; *) continue ;; esac
    [ "$model" = "$(json_escape "$target_model")" ] ||
      refuse "embedding model mismatch: the $1 uses '$model', the target is configured for '$target_model'"
    [ "$dimensions" = "$TARGET_EMBEDDING_DIMENSIONS" ] ||
      refuse "embedding dimensions mismatch: the $1 uses $dimensions, the target requires $TARGET_EMBEDDING_DIMENSIONS"
  done
}
check_embedding_spaces "dump" <<<"$(manifest_spaces)"

# Guard: migrations. The image's journal must contain the dump's history.
image_journal="$(compose run --rm --no-deps -T --entrypoint node migrate -e \
  "const e=JSON.parse(require('fs').readFileSync('drizzle/meta/_journal.json','utf8')).entries;console.log(e.map(x=>x.when).join(' '))" \
  2>/dev/null | tr -d '\r')" || die "could not read the migration journal from the target image"
read -r -a image_migrations <<<"$image_journal"
[ "${#image_migrations[@]}" -gt 0 ] || die "the target image has an empty migration journal"
check_migrations() { # $1 = count, $2 = newest created_at, $3 = label
  local count="$1" newest="$2" image_count="${#image_migrations[@]}"
  local image_newest="${image_migrations[$((image_count - 1))]}"
  if [ "$count" -gt "$image_count" ] || [ "$newest" -gt "$image_newest" ]; then
    refuse "the $3 has migrations newer than the target image ($count applied, newest $newest; image has $image_count, newest $image_newest); deploy a newer image first"
  fi
  [ "$count" -gt 0 ] || refuse "the $3 has no applied migrations"
  [ "${image_migrations[$((count - 1))]}" = "$newest" ] ||
    refuse "the $3 migration history ($count applied, newest $newest) is not part of the target image"
}
check_migrations "$manifest_migrations" "$manifest_migration_at" "dump"

# ------------------------------------------------------- target database
compose up -d --wait postgres >/dev/null 2>&1 || die "could not start the target postgres service"
postgres_container="$(compose ps -q postgres)"
[ -n "$postgres_container" ] || die "the target postgres service is not running"
live_db="$(compose exec -T postgres sh -c 'printf %s "$POSTGRES_DB"' | tr -d '\r')"
case "$live_db" in
  '' | *[!a-z0-9_]* | [0-9]*) die "unsupported target database name" ;;
esac

# Rows in every public table of the live database (0 when it does not exist).
count_rows_sql="SELECT coalesce(sum((xpath('/row/c/text()', query_to_xml(format('SELECT count(*) AS c FROM %I.%I', table_schema, table_name), false, true, '')))[1]::text::bigint), 0)
  FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE';"
live_exists="$(printf "SELECT count(*) FROM pg_database WHERE datname = '%s';\n" "$live_db" | psql_in postgres)"
live_rows=0
if [ "$live_exists" = "1" ]; then
  live_rows="$(printf '%s\n' "$count_rows_sql" | psql_in "$live_db")"
fi
is_uint "$live_rows" || die "could not count rows in the target database"

# Guard: target already has data.
if [ "$live_rows" -gt 0 ]; then
  [ "$force_empty_target" -eq 1 ] ||
    refuse "target database '$live_db' already has data ($live_rows rows); rerun with --force-empty-target to restore into a new database and keep the current one"
  printf 'restore: target database %s has %s rows. It will be kept as %s_pre_restore_<UTC> and replaced.\n' "$live_db" "$live_rows" "$live_db" >&2
  printf 'restore: type "RESTORE %s" to continue: ' "$live_db" >&2
  answer=""
  IFS= read -r answer <&3 || true
  [ -t 3 ] || printf '\n' >&2
  answer="${answer%$'\r'}"
  [ "$answer" = "RESTORE $live_db" ] || refuse "confirmation not given"
fi

# ------------------------------------------------------------- restore
timestamp="$(date -u +%Y%m%dT%H%M%SZ)"
suffix="$(printf '%s' "$timestamp" | tr 'TZ' 't ' | tr -d ' ')"
new_db="${live_db:0:40}_restore_${suffix}"
old_db="${live_db:0:40}_pre_restore_${suffix}"
remote_dump="/tmp/sb-restore-${suffix}.dump"

running_services="$(compose ps --services --status running 2>/dev/null | tr -d '\r' || true)"
stopped=()
for service in $STOP_SERVICES; do
  if printf '%s\n' "$running_services" | grep -qx "$service"; then
    stopped+=("$service")
  fi
done

swapped=0
new_db_created=0
on_exit() {
  local rc=$?
  compose exec -T -e SB_REMOTE="$remote_dump" postgres sh -c 'rm -f "$SB_REMOTE"' >/dev/null 2>&1 || true
  if [ "$swapped" -ne 1 ]; then
    if [ "$new_db_created" -eq 1 ]; then
      printf 'DROP DATABASE IF EXISTS "%s" WITH (FORCE);\n' "$new_db" | psql_in postgres >/dev/null 2>&1 ||
        printf 'restore: could not drop %s; drop it by hand\n' "$new_db" >&2
    fi
    if [ "${#stopped[@]}" -gt 0 ]; then
      compose up -d --no-build "${stopped[@]}" >/dev/null 2>&1 ||
        printf 'restore: could not restart %s\n' "${stopped[*]}" >&2
    fi
    [ "$rc" -eq 0 ] || printf 'restore: failed; the database %s was not changed\n' "$live_db" >&2
  fi
}
trap on_exit EXIT

if [ "${#stopped[@]}" -gt 0 ]; then
  printf 'restore: stopping %s\n' "${stopped[*]}"
  compose stop "${stopped[@]}" >/dev/null 2>&1 || die "could not stop ${stopped[*]}"
fi

printf 'CREATE DATABASE "%s";\n' "$new_db" | psql_in postgres >/dev/null || die "could not create database $new_db"
new_db_created=1

docker cp "$(host_path "$dump_path")" "${postgres_container}:${remote_dump}" >/dev/null || die "could not copy the dump into the postgres container"

# pg_restore messages can quote row data, so only a count and the first error
# line (without DETAIL) are shown.
if ! restore_log="$(compose exec -T -e SB_REMOTE="$remote_dump" -e SB_DB="$new_db" postgres sh -c \
  'chmod 600 "$SB_REMOTE" && pg_restore -U "$POSTGRES_USER" -d "$SB_DB" --no-owner --no-privileges --exit-on-error "$SB_REMOTE"' 2>&1)"; then
  first_error="$(printf '%s\n' "$restore_log" | grep -m 1 'error:' | cut -c 1-200 || true)"
  unset restore_log
  die "pg_restore failed: ${first_error:-no error line}"
fi
unset restore_log

# Verify row counts table by table.
restored_tables="$(psql_in "$new_db" <<'SQL' | LC_ALL=C sort
SELECT table_name || ' ' ||
       (xpath('/row/c/text()', query_to_xml(format('SELECT count(*) AS c FROM %I.%I', table_schema, table_name), false, true, '')))[1]::text
  FROM information_schema.tables
 WHERE table_schema = 'public' AND table_type = 'BASE TABLE';
SQL
)" || die "could not count rows in the restored database"
if [ "$restored_tables" != "$(manifest_tables)" ]; then
  mismatch="$(diff <(manifest_tables) <(printf '%s\n' "$restored_tables") | grep -c '^[<>]' || true)"
  die "row counts in the restored database differ from the manifest ($mismatch differing lines)"
fi

# Re-check the guards against the restored data, not only the manifest.
restored_ledger="$(psql_in "$new_db" <<<"SELECT count(*) || ' ' || coalesce(max(created_at)::text, '0') FROM drizzle.__drizzle_migrations;")" ||
  die "the restored database has no migration ledger"
read -r restored_count restored_newest <<<"$restored_ledger"
check_migrations "$restored_count" "$restored_newest" "restored database"
check_embedding_spaces "restored database" <<<"$(psql_in "$new_db" <<<"SELECT status || '|' || model || '|' || dimensions FROM embedding_spaces;")"

# Swap atomically; the previous database is kept under a new name.
if [ "$live_exists" = "1" ]; then
  psql_in postgres >/dev/null <<SQL || die "could not swap the databases"
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname IN ('$live_db', '$new_db') AND pid <> pg_backend_pid();
BEGIN;
ALTER DATABASE "$live_db" RENAME TO "$old_db";
ALTER DATABASE "$new_db" RENAME TO "$live_db";
COMMIT;
SQL
else
  printf 'ALTER DATABASE "%s" RENAME TO "%s";\n' "$new_db" "$live_db" | psql_in postgres >/dev/null || die "could not rename the restored database"
fi
swapped=1

if [ "${#stopped[@]}" -gt 0 ]; then
  printf 'restore: starting %s\n' "${stopped[*]}"
  compose up -d --no-build "${stopped[@]}" >/dev/null || die "restored, but could not start ${stopped[*]}; run docker compose up -d"
fi

table_count="$(printf '%s\n' "$restored_tables" | wc -l | tr -d ' ')"
printf 'restore: restored %s into %s (%s tables, row counts match the manifest)\n' "$(basename "$dump_path")" "$live_db" "$table_count"
if [ "$live_exists" = "1" ]; then
  printf 'restore: previous database kept as %s; once verified, drop it with:\n' "$old_db"
  printf '  docker compose exec postgres sh -c '\''dropdb -U "$POSTGRES_USER" %s'\''\n' "$old_db"
fi
printf 'restore: the dump is a secret; delete %s and its manifest now\n' "$dump_path"
