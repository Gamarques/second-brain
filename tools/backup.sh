#!/usr/bin/env bash
# Full PostgreSQL backup of a Second Brain deployment (docs/plano-backup-restore.md).
#
# Usage:
#   tools/backup.sh [--output-dir DIR] [-- COMPOSE COMMAND...]
#
# The compose invocation comes from the arguments after "--", else from the
# SB_COMPOSE environment variable (split on whitespace), else "docker compose"
# run in the current directory. Examples:
#
#   # VPS (/opt/second-brain, .env next to compose.yaml)
#   cd /opt/second-brain && tools/backup.sh --output-dir /var/backups/second-brain
#
#   # Local development stack (compose.yaml requires SECOND_BRAIN_PUBLIC_URL)
#   SECOND_BRAIN_PUBLIC_URL=http://127.0.0.1:8080 tools/backup.sh -- \
#     docker compose --project-name second-brain-dev --env-file .env \
#     --env-file .env.development -f compose.yaml -f compose.dev.yaml
#
# Output directory: --output-dir, else SB_BACKUP_DIR, else
# "$HOME/second-brain-backups". Keep it outside the repository.
#
# Writes two files next to each other:
#   second-brain-<UTC timestamp>.dump           pg_dump custom format (-Fc)
#   second-brain-<UTC timestamp>.manifest.json  metadata, no secrets
#
# The manifest records a fingerprint of SECOND_BRAIN_CONFIG_ENCRYPTION_KEY:
# HMAC-SHA256 keyed with the key over the fixed string
# "second-brain-backup-key-check-v1", computed inside the engine image with
# the value the engine container receives. tools/restore.sh recomputes it on
# the target and refuses another key. The key itself is never read by this
# shell, passed on a command line, printed, or stored.
#
# The dump is taken inside the postgres container and copied out with
# "docker cp" (binary data never passes through a shell pipe). The dump and
# the row counts in the manifest come from one exported snapshot, so they
# agree even while the application keeps writing.
#
# SECURITY: the dump contains everything sensitive in the deployment (content,
# password hashes, signing and cookie keys, OAuth artifacts). Files are
# created with mode 0600 where the OS supports it. Treat the dump as a secret:
# move it only over a private channel (Tailscale) and delete it when done.
# This script never prints dump content, keys, or passwords.
set -euo pipefail
umask 077
# Git Bash on Windows rewrites arguments that look like POSIX paths before
# they reach docker.exe; container paths and SQL must pass through unchanged.
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'

die() {
  printf 'backup: %s\n' "$*" >&2
  exit 1
}

usage() {
  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
}

output_dir="${SB_BACKUP_DIR:-}"
compose_cmd=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o | --output-dir)
      [ "$#" -ge 2 ] || die "--output-dir needs a value"
      output_dir="$2"
      shift 2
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
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done
if [ "${#compose_cmd[@]}" -eq 0 ]; then
  read -r -a compose_cmd <<<"${SB_COMPOSE:-docker compose}"
fi
[ "${#compose_cmd[@]}" -gt 0 ] || die "empty compose command"
[ -n "$output_dir" ] || output_dir="${HOME:?HOME is not set}/second-brain-backups"

compose() {
  "${compose_cmd[@]}" "$@"
}

# Path for docker.exe on Windows (Git Bash); unchanged elsewhere.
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

# Prints one field of the engine service from "docker compose config" output.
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

# HMAC-SHA256 keyed with SECOND_BRAIN_CONFIG_ENCRYPTION_KEY over a fixed
# string. Runs node inside the engine image, so the key stays in the container
# environment and never reaches this shell or a command line. tools/restore.sh
# has the same function; keep both in sync.
key_fingerprint() {
  compose run --rm --no-deps -T --entrypoint node engine -e \
    "const k=process.env.SECOND_BRAIN_CONFIG_ENCRYPTION_KEY||'';if(!k)process.exit(3);process.stdout.write(require('crypto').createHmac('sha256',k).update('second-brain-backup-key-check-v1').digest('hex'))" \
    2>/dev/null | tr -d '\r'
}

is_fingerprint() {
  [[ "$1" =~ ^[0-9a-f]{64}$ ]]
}

command -v docker >/dev/null 2>&1 || die "docker is not installed"
postgres_container="$(compose ps -q postgres 2>/dev/null || true)"
[ -n "$postgres_container" ] || die "the postgres service is not running in this compose project"
key_fingerprint="$(key_fingerprint)" && is_fingerprint "$key_fingerprint" ||
  die "could not compute the SECOND_BRAIN_CONFIG_ENCRYPTION_KEY fingerprint in the engine image (is the key set?)"

timestamp="$(date -u +%Y%m%dT%H%M%SZ)"
created_utc="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
name="second-brain-${timestamp}"
mkdir -p "$output_dir"
chmod 700 "$output_dir" 2>/dev/null || true
dump_path="${output_dir}/${name}.dump"
manifest_path="${output_dir}/${name}.manifest.json"
partial_dump="${dump_path}.partial"
partial_manifest="${manifest_path}.partial"
[ ! -e "$dump_path" ] && [ ! -e "$manifest_path" ] || die "${name} already exists in ${output_dir}"
remote_dump="/tmp/${name}.dump"

finished=0
cleanup() {
  compose exec -T -e SB_REMOTE="$remote_dump" postgres sh -c 'rm -f "$SB_REMOTE"' >/dev/null 2>&1 || true
  if [ "$finished" -ne 1 ]; then
    rm -f "$partial_dump" "$partial_manifest" "$dump_path" "$manifest_path"
  fi
}
trap cleanup EXIT

# One psql session holds a REPEATABLE READ snapshot, exports it, runs pg_dump
# on that snapshot, and reads the metadata inside the same transaction.
# Output lines are tagged "kind|...". pg_dump writes only to the file.
metadata="$(
  compose exec -T -e SB_REMOTE="$remote_dump" postgres sh -c '
    exec psql -X -q -At -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' <<'SQL' | tr -d '\r'
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT pg_export_snapshot() AS sb_snapshot \gset
\setenv SB_SNAPSHOT :sb_snapshot
\! umask 077 && pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc --snapshot="$SB_SNAPSHOT" -f "$SB_REMOTE" && echo 'dump|ok'
SELECT 'database|' || current_database();
SELECT 'server|' || current_setting('server_version');
SELECT CASE WHEN to_regclass('drizzle.__drizzle_migrations') IS NULL THEN 'migrations|0||'
  ELSE (SELECT 'migrations|' || count(*) || '|' || coalesce(max(id)::text, '') || '|' || coalesce(max(created_at)::text, '')
        FROM drizzle.__drizzle_migrations) END;
SELECT 'space|' || entity_type || '|' || provider || '|' || model || '|' || model_revision || '|' || dimensions || '|' || status
  FROM embedding_spaces ORDER BY entity_type, created_at, id;
SELECT 'table|' || table_name || '|' ||
       (xpath('/row/c/text()', query_to_xml(format('SELECT count(*) AS c FROM %I.%I', table_schema, table_name), false, true, '')))[1]::text
  FROM information_schema.tables
 WHERE table_schema = 'public' AND table_type = 'BASE TABLE'
 ORDER BY table_name;
COMMIT;
SQL
)" || die "reading the database failed (is the schema migrated?)"

printf '%s\n' "$metadata" | grep -qx 'dump|ok' || die "pg_dump failed inside the postgres container"
compose exec -T -e SB_REMOTE="$remote_dump" postgres sh -c 'pg_restore --list "$SB_REMOTE" >/dev/null' ||
  die "the dump produced by pg_dump is not a readable archive"
remote_sha="$(compose exec -T -e SB_REMOTE="$remote_dump" postgres sh -c 'sha256sum "$SB_REMOTE"' | tr -d '\r' | awk '{print $1}')"

docker cp "${postgres_container}:${remote_dump}" "$(host_path "$partial_dump")" >/dev/null
chmod 600 "$partial_dump" 2>/dev/null || true
dump_sha="$(sha256_of "$partial_dump")"
[ "$dump_sha" = "$remote_sha" ] || die "the copied dump does not match the dump in the container (SHA-256 differs)"
dump_bytes="$(wc -c <"$partial_dump" | tr -d ' ')"

field() {
  printf '%s\n' "$metadata" | awk -F'|' -v kind="$1" -v n="$2" '$1 == kind { print $n; exit }'
}
database_name="$(field database 2)"
server_version="$(field server 2)"
migrations_count="$(field migrations 2)"
migrations_max_id="$(field migrations 3)"
migrations_max_created_at="$(field migrations 4)"
[ "$migrations_count" -gt 0 ] 2>/dev/null || die "the database has no migration ledger; refusing to back up an unmigrated database"

# Image in use: the engine container when it runs, else what compose resolves.
image_ref=""
image_id=""
image_digest=""
if config="$(compose config engine 2>/dev/null)"; then
  image_ref="$(engine_field "$config" image)"
fi
unset config
engine_container="$(compose ps -q engine 2>/dev/null || true)"
if [ -n "$engine_container" ]; then
  image_id="$(docker inspect --format '{{.Image}}' "$engine_container" 2>/dev/null || true)"
elif [ -n "$image_ref" ]; then
  image_id="$(docker image inspect --format '{{.Id}}' "$image_ref" 2>/dev/null || true)"
fi
if [ -n "$image_id" ]; then
  image_digest="$(docker image inspect --format '{{range .RepoDigests}}{{.}} {{end}}' "$image_id" 2>/dev/null | awk '{print $1}' || true)"
fi

# Summary of the embedding model of live spaces (active or preparing).
embedding_model="$(printf '%s\n' "$metadata" | awk -F'|' '$1 == "space" && ($7 == "active" || $7 == "preparing") { print $4 }' | sort -u | paste -sd, -)"
embedding_dimensions="$(printf '%s\n' "$metadata" | awk -F'|' '$1 == "space" && ($7 == "active" || $7 == "preparing") { print $6 }' | sort -u | paste -sd, -)"

{
  printf '{\n'
  printf '  "format": "second-brain-backup/v1",\n'
  printf '  "created_utc": "%s",\n' "$created_utc"
  printf '  "dump_file": "%s",\n' "$(json_escape "${name}.dump")"
  printf '  "dump_sha256": "%s",\n' "$dump_sha"
  printf '  "dump_bytes": %s,\n' "$dump_bytes"
  printf '  "database_name": "%s",\n' "$(json_escape "$database_name")"
  printf '  "postgres_server_version": "%s",\n' "$(json_escape "$server_version")"
  printf '  "image_ref": "%s",\n' "$(json_escape "$image_ref")"
  printf '  "image_id": "%s",\n' "$(json_escape "$image_id")"
  printf '  "image_repo_digest": "%s",\n' "$(json_escape "$image_digest")"
  printf '  "migrations_count": %s,\n' "$migrations_count"
  printf '  "migrations_max_id": %s,\n' "${migrations_max_id:-0}"
  printf '  "migrations_max_created_at": %s,\n' "${migrations_max_created_at:-0}"
  printf '  "encryption_key_fingerprint": "%s",\n' "$key_fingerprint"
  printf '  "encryption_key_fingerprint_method": "hmac-sha256/second-brain-backup-key-check-v1",\n'
  printf '  "embedding_model": "%s",\n' "$(json_escape "$embedding_model")"
  printf '  "embedding_dimensions": "%s",\n' "$(json_escape "$embedding_dimensions")"
  printf '  "embedding_spaces": [\n'
  printf '%s\n' "$metadata" | awk -F'|' '$1 == "space"' | {
    first=1
    while IFS='|' read -r _ entity provider model revision dimensions status; do
      [ "$first" -eq 1 ] || printf ',\n'
      first=0
      printf '    {"entity_type": "%s", "provider": "%s", "model": "%s", "model_revision": "%s", "dimensions": %s, "status": "%s"}' \
        "$(json_escape "$entity")" "$(json_escape "$provider")" "$(json_escape "$model")" \
        "$(json_escape "$revision")" "$dimensions" "$(json_escape "$status")"
    done
    [ "$first" -eq 1 ] || printf '\n'
  }
  printf '  ],\n'
  printf '  "tables": {\n'
  printf '%s\n' "$metadata" | awk -F'|' '$1 == "table"' | {
    first=1
    while IFS='|' read -r _ table rows; do
      [ "$first" -eq 1 ] || printf ',\n'
      first=0
      printf '    "%s": %s' "$(json_escape "$table")" "$rows"
    done
    [ "$first" -eq 1 ] || printf '\n'
  }
  printf '  }\n'
  printf '}\n'
} >"$partial_manifest"
chmod 600 "$partial_manifest" 2>/dev/null || true

mv "$partial_dump" "$dump_path"
mv "$partial_manifest" "$manifest_path"
finished=1

table_count="$(printf '%s\n' "$metadata" | awk -F'|' '$1 == "table"' | wc -l | tr -d ' ')"
printf 'backup: wrote %s (%s bytes, %s tables, %s migrations)\n' "$dump_path" "$dump_bytes" "$table_count" "$migrations_count"
printf 'backup: wrote %s\n' "$manifest_path"
printf 'backup: the dump is a secret; delete it once it is copied to its destination\n'
