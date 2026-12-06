#!/usr/bin/env bash
# End-to-end tests for tools/backup.sh and tools/restore.sh against real Docker.
#
# Run from anywhere (Linux, macOS, or Git Bash on Windows):
#   bash tools/test/backup-restore.test.sh
#
# Requires Docker with Compose v2. Uses ONLY the disposable compose project
# "sb-br-test" (its own volume sb-br-test_postgres-data, Postgres published on
# 127.0.0.1:${SB_TEST_POSTGRES_PORT:-55491}); only postgres and the one-shot
# migrate service run. The project is removed with "down -v" on exit, also on
# failure. Throwaway credentials are generated into a directory under the OS
# temp dir; no real .env file is read.
#
# Image: SB_TEST_IMAGE (name:tag) if set, else second-brain-dev:local when it
# exists locally (read only), else the Dockerfile is built as sb-br-test:local.
#
# Every PASS/FAIL comes from the exit status of the command under test.
# Exit code: 0 when all cases pass, 1 otherwise.
set -euo pipefail
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'

readonly PROJECT="sb-br-test"
repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
readonly BACKUP="$repo_root/tools/backup.sh"
readonly RESTORE="$repo_root/tools/restore.sh"
postgres_port="${SB_TEST_POSTGRES_PORT:-55491}"

# Variables a developer shell may carry; they would override the env files.
unset SB_COMPOSE SB_BACKUP_DIR POSTGRES_DB POSTGRES_USER POSTGRES_PASSWORD POSTGRES_PORT \
  SECOND_BRAIN_CONFIG_ENCRYPTION_KEY OPENROUTER_API_KEY OPENROUTER_EMBEDDING_MODEL \
  SECOND_BRAIN_PUBLIC_URL SECOND_BRAIN_IMAGE SECOND_BRAIN_IMAGE_TAG COMPOSE_PROJECT_NAME COMPOSE_FILE

work="$(mktemp -d "${TMPDIR:-/tmp}/sb-br-test.XXXXXX")"
passed=0
failed=0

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
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

random_secret() {
  head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=\n'
}

pass() {
  passed=$((passed + 1))
  printf 'PASS  %s\n' "$1"
}

fail() {
  failed=$((failed + 1))
  printf 'FAIL  %s\n' "$1"
}

note() {
  printf '      %s\n' "$*"
}

# ------------------------------------------------------------------ setup
if [ -n "${SB_TEST_IMAGE:-}" ]; then
  test_image="$SB_TEST_IMAGE"
  build_image=0
elif docker image inspect second-brain-dev:local >/dev/null 2>&1; then
  test_image="second-brain-dev:local"
  build_image=0
else
  test_image="sb-br-test:local"
  build_image=1
fi

db_password="$(random_secret)"
encryption_key="$(random_secret)"

# write_env FILE [without-key] [EMBEDDING_MODEL]
write_env() {
  {
    printf 'POSTGRES_DB=second_brain\n'
    printf 'POSTGRES_USER=second_brain\n'
    printf 'POSTGRES_PASSWORD=%s\n' "$db_password"
    printf 'POSTGRES_BIND_ADDRESS=127.0.0.1\n'
    printf 'POSTGRES_PORT=%s\n' "$postgres_port"
    printf 'SECOND_BRAIN_BIND_ADDRESS=127.0.0.1\n'
    printf 'SECOND_BRAIN_HTTP_PORT=3090\n'
    printf 'SECOND_BRAIN_OAUTH_PORT=3091\n'
    printf 'SECOND_BRAIN_ADMIN_PORT=3092\n'
    printf 'SECOND_BRAIN_PUBLIC_URL=http://127.0.0.1:8090\n'
    printf 'OPENROUTER_API_KEY=sb-br-test-not-a-real-key\n'
    printf 'SECOND_BRAIN_IMAGE=%s\n' "${test_image%:*}"
    printf 'SECOND_BRAIN_IMAGE_TAG=%s\n' "${test_image##*:}"
    [ "${2:-}" = "without-key" ] || printf 'SECOND_BRAIN_CONFIG_ENCRYPTION_KEY=%s\n' "$encryption_key"
    [ -z "${3:-}" ] || printf 'OPENROUTER_EMBEDDING_MODEL=%s\n' "$3"
  } >"$1"
}

env_good="$work/good.env"
env_no_key="$work/no-key.env"
env_other_model="$work/other-model.env"
write_env "$env_good"
write_env "$env_no_key" without-key
write_env "$env_other_model" "" "openai/text-embedding-3-small"

compose_with() { # $1 = env file
  printf '%s\n' docker compose --project-name "$PROJECT" --env-file "$(host_path "$1")" \
    --file "$(host_path "$repo_root/compose.yaml")"
}
mapfile -t C < <(compose_with "$env_good")
mapfile -t C_NO_KEY < <(compose_with "$env_no_key")
mapfile -t C_OTHER_MODEL < <(compose_with "$env_other_model")

cleanup() {
  local rc=$?
  "${C[@]}" down -v --remove-orphans >/dev/null 2>&1 || printf 'WARNING: could not remove compose project %s\n' "$PROJECT" >&2
  rm -rf "$work"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

psql_test() { # $1 = database (default POSTGRES_DB); SQL on stdin
  "${C[@]}" exec -T -e SB_DB="${1:-}" postgres sh -c \
    'exec psql -X -q -At -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "${SB_DB:-$POSTGRES_DB}"' | tr -d '\r'
}

content_hash() {
  psql_test <<'SQL'
SELECT md5(string_agg(x, ',' ORDER BY x)) FROM (
  SELECT a::text AS x FROM accounts a
  UNION ALL SELECT e::text FROM embedding_spaces e
  UNION ALL SELECT s::text FROM automation_settings s) rows;
SQL
}

table_counts() {
  psql_test <<'SQL'
SELECT string_agg(table_name || '=' ||
  (xpath('/row/c/text()', query_to_xml(format('SELECT count(*) AS c FROM %I.%I', table_schema, table_name), false, true, '')))[1]::text,
  ',' ORDER BY table_name)
  FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE';
SQL
}

# Databases plus live content: anything a refused restore must not change.
db_state() {
  printf '%s|%s|%s\n' "$(psql_test postgres <<<"SELECT string_agg(datname, ',' ORDER BY datname) FROM pg_database;")" \
    "$(table_counts)" "$(content_hash)"
}

reset_target() {
  "${C[@]}" down -v --remove-orphans >/dev/null 2>&1
  "${C[@]}" up -d --wait postgres >/dev/null 2>&1
  "${C[@]}" run --rm migrate >/dev/null 2>&1
}

seed_source() {
  psql_test >/dev/null <<'SQL'
INSERT INTO accounts (email, password_hash, role) VALUES ('owner@example.test', 'not-a-real-hash', 'owner');
INSERT INTO embedding_spaces (entity_type, provider, model, model_revision, recipe_version, dimensions, status, promoted_at) VALUES
  ('memory', 'openrouter', 'google/gemini-embedding-001', 'provider-managed', 'v1', 1536, 'active', now()),
  ('knowledge_chunk', 'openrouter', 'google/gemini-embedding-001', 'provider-managed', 'v1', 1536, 'active', now());
-- A retired space with another model must not block a restore.
INSERT INTO embedding_spaces (entity_type, provider, model, model_revision, recipe_version, dimensions, status, promoted_at, retired_at) VALUES
  ('decision', 'openrouter', 'legacy/old-embedding', 'provider-managed', 'v0', 1536, 'retired', now(), now());
SQL
}

# run_restore OUTPUT_PREFIX STDIN_FILE RESTORE_SCRIPT ARGS... ; prints the exit code
run_restore() {
  local prefix="$1" input="$2" script="$3" rc=0
  shift 3
  bash "$script" "$@" >"$prefix.out" 2>"$prefix.err" <"$input" || rc=$?
  printf '%s\n' "$rc"
}

# expect_refusal NAME REASON EXIT DUMP [restore args...] -- COMPOSE...
# Passes when restore exits with EXIT, prints REASON, and db_state is unchanged.
expect_refusal() {
  local name="$1" reason="$2" expected_rc="$3" before after rc
  shift 3
  before="$(db_state)"
  rc="$(run_restore "$work/case" "${STDIN_FILE:-/dev/null}" "${RESTORE_SCRIPT:-$RESTORE}" "$@")"
  after="$(db_state)"
  if [ "$rc" = "$expected_rc" ] && grep -qF -- "$reason" "$work/case.err" && [ "$before" = "$after" ]; then
    pass "$name"
    note "exit $rc: $(tail -n 1 "$work/case.err")"
    return 0
  fi
  fail "$name"
  note "exit $rc (expected $expected_rc); reason expected: $reason"
  note "stderr: $(head -n 3 "$work/case.err" | tr '\n' ' ')"
  [ "$before" = "$after" ] || note "database state CHANGED"
  return 1
}

printf 'backup/restore tests: project %s, image %s, work dir %s\n' "$PROJECT" "$test_image" "$work"
docker info >/dev/null 2>&1 || {
  echo "Docker is not available" >&2
  exit 1
}
if [ "$build_image" -eq 1 ]; then
  "${C[@]}" build migrate >/dev/null
fi
# The project must read only the throwaway env file (never the repository .env).
config_check="$("${C[@]}" config engine)"
printf '%s\n' "$config_check" | grep -q 'OPENROUTER_API_KEY: sb-br-test-not-a-real-key' || {
  unset config_check
  echo "compose does not resolve the throwaway env file; aborting before touching anything" >&2
  exit 1
}
unset config_check

reset_target
seed_source
source_hash="$(content_hash)"
source_counts="$(table_counts)"
[ -n "$source_hash" ] && [ -n "$source_counts" ] || {
  echo "seeding the source database failed" >&2
  exit 1
}

# ------------------------------------------------------------------ backup
backup_dir="$work/backups"
rc=0
bash "$BACKUP" --output-dir "$backup_dir" -- "${C[@]}" >"$work/backup.out" 2>"$work/backup.err" || rc=$?
dump="$(find "$backup_dir" -maxdepth 1 -name 'second-brain-*.dump' 2>/dev/null | head -n 1)"
manifest="${dump%.dump}.manifest.json"
if [ "$rc" -eq 0 ] && [ -f "$dump" ] && [ -f "$manifest" ] &&
  grep -q "\"dump_sha256\": \"$(sha256_of "$dump")\"" "$manifest" &&
  grep -q '"accounts": 1,' "$manifest" &&
  grep -q '"embedding_model": "google/gemini-embedding-001"' "$manifest" &&
  grep -q '"migrations_count": [1-9]' "$manifest" &&
  [ "$(find "$backup_dir" -maxdepth 1 -name '*.partial' | wc -l | tr -d ' ')" = "0" ]; then
  pass "backup writes dump + manifest (SHA-256, row counts, migrations, embedding model)"
  note "$(head -n 1 "$work/backup.out")"
else
  fail "backup writes dump + manifest"
  note "exit $rc: $(head -n 2 "$work/backup.err" | tr '\n' ' ')"
  exit 1
fi

if grep -qF -e "$db_password" -e "$encryption_key" -e "not-a-real-key" "$manifest" "$work/backup.out" "$work/backup.err"; then
  fail "backup output and manifest contain no secrets"
else
  pass "backup output and manifest contain no secrets"
fi

case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) note "SKIP file mode 0600 check: no POSIX modes on Windows" ;;
  *)
    if [ "$(stat -c %a "$dump" 2>/dev/null || stat -f %Lp "$dump")" = "600" ] &&
      [ "$(stat -c %a "$manifest" 2>/dev/null || stat -f %Lp "$manifest")" = "600" ]; then
      pass "backup files have mode 0600"
    else
      fail "backup files have mode 0600"
    fi
    ;;
esac

# Guard cases run against an empty, migrated target.
reset_target

guard_dir="$work/guards"
mkdir -p "$guard_dir"
copy_backup() { # $1 = case name; prints the copied dump path
  mkdir -p "$guard_dir/$1"
  cp "$dump" "$guard_dir/$1/backup.dump"
  cp "$manifest" "$guard_dir/$1/backup.manifest.json"
  printf '%s\n' "$guard_dir/$1/backup.dump"
}

mkdir -p "$guard_dir/no-manifest"
cp "$dump" "$guard_dir/no-manifest/backup.dump"
expect_refusal "refuses when the manifest is missing" "manifest not found" 2 \
  "$guard_dir/no-manifest/backup.dump" -- "${C[@]}" || true

expect_refusal "refuses when the dump is missing" "dump file not found" 2 \
  "$guard_dir/nothing-here/backup.dump" -- "${C[@]}" || true

corrupt="$(copy_backup corrupt)"
printf '\377\377\377\377' | dd of="$corrupt" bs=1 seek=4096 conv=notrunc 2>/dev/null
expect_refusal "refuses a corrupted dump (SHA-256 mismatch)" "SHA-256 does not match" 2 \
  "$corrupt" -- "${C[@]}" || true

newer="$(copy_backup newer-migration)"
newer_manifest="${newer%.dump}.manifest.json"
sed -e 's/^  "migrations_count": \([0-9]*\),/  "migrations_count": 999,/' \
  -e 's/^  "migrations_max_created_at": [0-9]*,/  "migrations_max_created_at": 9999999999999,/' \
  "$newer_manifest" >"$newer_manifest.tmp" && mv "$newer_manifest.tmp" "$newer_manifest"
expect_refusal "refuses a dump with migrations newer than the image" "newer than the target image" 2 \
  "$newer" -- "${C[@]}" || true

foreign="$(copy_backup foreign-migration)"
foreign_manifest="${foreign%.dump}.manifest.json"
sed -e 's/^  "migrations_max_created_at": [0-9]*,/  "migrations_max_created_at": 1000,/' \
  "$foreign_manifest" >"$foreign_manifest.tmp" && mv "$foreign_manifest.tmp" "$foreign_manifest"
expect_refusal "refuses a migration history that is not part of the image" "is not part of the target image" 2 \
  "$foreign" -- "${C[@]}" || true

model_case() { # $1 = restore script; returns the case result
  RESTORE_SCRIPT="$1" expect_refusal "refuses an embedding model mismatch (target env)" "embedding model mismatch" 2 \
    "$dump" -- "${C_OTHER_MODEL[@]}"
}
model_case "$RESTORE" || true

dims="$(copy_backup dimensions)"
dims_manifest="${dims%.dump}.manifest.json"
sed -e 's/"dimensions": 1536, "status": "active"/"dimensions": 768, "status": "active"/' \
  "$dims_manifest" >"$dims_manifest.tmp" && mv "$dims_manifest.tmp" "$dims_manifest"
expect_refusal "refuses an embedding dimensions mismatch" "embedding dimensions mismatch" 2 \
  "$dims" -- "${C[@]}" || true

expect_refusal "refuses when SECOND_BRAIN_CONFIG_ENCRYPTION_KEY is missing" \
  "SECOND_BRAIN_CONFIG_ENCRYPTION_KEY is missing from the target environment" 2 \
  "$dump" -- "${C_NO_KEY[@]}" || true

# --------------------------------------------------------------- happy path
rc="$(run_restore "$work/happy" /dev/null "$RESTORE" "$dump" -- "${C[@]}")"
restored_hash="$(content_hash)"
restored_counts="$(table_counts)"
if [ "$rc" = "0" ] && [ "$restored_hash" = "$source_hash" ] && [ "$restored_counts" = "$source_counts" ]; then
  pass "round trip into an empty target: row counts and content hash equal"
  note "$(grep -m 1 'restored' "$work/happy.out")"
else
  fail "round trip into an empty target"
  note "exit $rc; hash equal: $([ "$restored_hash" = "$source_hash" ] && echo yes || echo no); counts equal: $([ "$restored_counts" = "$source_counts" ] && echo yes || echo no)"
  note "stderr: $(head -n 3 "$work/happy.err" | tr '\n' ' ')"
fi

# ------------------------------------------------------- non-empty target
expect_refusal "refuses a non-empty target without --force-empty-target" "already has data" 2 \
  "$dump" -- "${C[@]}" || true

expect_refusal "refuses --force-empty-target without confirmation" "confirmation not given" 2 \
  --force-empty-target "$dump" -- "${C[@]}" || true

printf 'yes\n' >"$work/wrong-confirmation"
STDIN_FILE="$work/wrong-confirmation" expect_refusal "refuses --force-empty-target with a wrong confirmation" \
  "confirmation not given" 2 --force-empty-target "$dump" -- "${C[@]}" || true

printf 'RESTORE second_brain\n' >"$work/confirmation"

truncated="$(copy_backup truncated)"
truncated_manifest="${truncated%.dump}.manifest.json"
head -c "$(($(wc -c <"$dump") * 2 / 3))" "$dump" >"$truncated"
sed -e "s/^  \"dump_sha256\": \"[0-9a-f]*\",/  \"dump_sha256\": \"$(sha256_of "$truncated")\",/" \
  "$truncated_manifest" >"$truncated_manifest.tmp" && mv "$truncated_manifest.tmp" "$truncated_manifest"
STDIN_FILE="$work/confirmation" expect_refusal "failure mid-restore (truncated dump) leaves the live database intact" \
  "pg_restore failed" 1 --force-empty-target "$truncated" -- "${C[@]}" || true
[ "$(content_hash)" = "$source_hash" ] || fail "content hash unchanged after the failed restore"

miscount="$(copy_backup miscount)"
miscount_manifest="${miscount%.dump}.manifest.json"
sed -e 's/^    "accounts": 1,/    "accounts": 2,/' \
  "$miscount_manifest" >"$miscount_manifest.tmp" && mv "$miscount_manifest.tmp" "$miscount_manifest"
STDIN_FILE="$work/confirmation" expect_refusal "row-count verification failure leaves the live database intact" \
  "row counts in the restored database differ" 1 --force-empty-target "$miscount" -- "${C[@]}" || true

databases_before="$(psql_test postgres <<<"SELECT count(*) FROM pg_database WHERE datname LIKE 'second_brain_pre_restore_%';")"
rc="$(run_restore "$work/forced" "$work/confirmation" "$RESTORE" --force-empty-target "$dump" -- "${C[@]}")"
databases_after="$(psql_test postgres <<<"SELECT count(*) FROM pg_database WHERE datname LIKE 'second_brain_pre_restore_%';")"
leftover="$(psql_test postgres <<<"SELECT count(*) FROM pg_database WHERE datname LIKE '%\_restore\_%' AND datname NOT LIKE '%\_pre\_restore\_%';")"
if [ "$rc" = "0" ] && [ "$(content_hash)" = "$source_hash" ] &&
  [ "$databases_after" = "$((databases_before + 1))" ] && [ "$leftover" = "0" ]; then
  pass "--force-empty-target with confirmation restores into a new database and keeps the previous one"
  note "$(grep -m 1 'previous database kept' "$work/forced.out")"
else
  fail "--force-empty-target with confirmation"
  note "exit $rc; pre_restore databases $databases_before -> $databases_after; leftover restore databases $leftover"
  note "stderr: $(head -n 3 "$work/forced.err" | tr '\n' ' ')"
fi

# ------------------------------------------------------------ mutation check
# Disable the embedding guard in a copy of restore.sh; the model case must fail.
reset_target
restore_sha_before="$(sha256_of "$RESTORE")"
mutant="$work/restore.mutant.sh"
sed 's/^\( *\)check_embedding_spaces "/\1: mutated check_embedding_spaces "/' "$RESTORE" >"$mutant"
mutations="$(grep -c ': mutated check_embedding_spaces' "$mutant" || true)"
printf '      (mutation case output follows; a FAIL line here is expected)\n'
if [ "$mutations" -lt 1 ]; then
  fail "mutation check: could not disable the embedding guard"
elif model_case "$mutant"; then
  passed=$((passed - 1))
  fail "mutation check: the test still passes with the embedding guard disabled"
else
  failed=$((failed - 1))
  pass "mutation check: disabling the embedding guard makes the model-mismatch test fail ($mutations call sites disabled)"
fi
if [ "$(sha256_of "$RESTORE")" = "$restore_sha_before" ]; then
  pass "tools/restore.sh is unchanged after the mutation check"
else
  fail "tools/restore.sh is unchanged after the mutation check"
fi

printf '\n%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
