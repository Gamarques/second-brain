# Regression suite

Everything that existed at 1.4.0 is the frozen baseline. When you add a feature, write tests only
for the new code; the runner tells you if anything old broke.

| Command | What it does |
|---|---|
| `npm run test:regression` | Full unit suite (engine, server, admin). Fails only on failures **not** listed in `tools/test-baseline.json`. |
| `npm run test:changed` | Only tests affected by uncommitted changes (`vitest --changed`). Use while developing. |
| `node tools/test.mjs --changed=main` | Only tests affected since a git ref (use in a feature branch / PR). |
| `node tools/test.mjs --only=engine,admin` | Limit to some workspaces. |
| `npm run test:baseline` | Re-record the known failures (after fixing one, or accepting a new one on purpose). |
| `npm run test:postgres` | Real-database suite (needs Docker). Not part of the runner. |
| `bash tools/test/backup-restore.test.sh` | End-to-end test of `tools/backup.sh` and `tools/restore.sh` against Docker (needs Docker, about 10 minutes). Uses only the disposable compose project `sb-br-test` and removes it on exit. Host ports on 127.0.0.1: Postgres 55491, engine 3090, auth 3091, admin 3092 (override with `SB_TEST_POSTGRES_PORT`, `SB_TEST_HTTP_PORT`, `SB_TEST_OAUTH_PORT`, `SB_TEST_ADMIN_PORT`). Seeds the source with the non-interactive owner bootstrap and checks that auth, engine and admin become healthy on the restored data without bootstrap. `SB_TEST_BUILD=1` forces the Dockerfile build that CI uses. Not part of the runner; runs in CI as the `backup-restore` job. |

## Frozen contracts

`apps/engine/test/contract/baseline-contract.test.ts` protects the released surface:

- every capability id in `test/contract/baseline/capabilities.json` must still be in `invokta.mcp.json`
  (new ids are fine, removing or renaming one fails);
- every migration in `test/contract/baseline/migrations.json` must be byte-identical (new migrations are fine).

Accepting a deliberate breaking change means editing those JSON files in the same commit.

## Feature workflow

1. Branch, implement, add tests next to the new code.
2. `npm run test:changed` while iterating.
3. Before merging: `npm run test:regression` must report `0 NEW failure(s)`.
4. If you added capabilities, append them to `baseline/capabilities.json` once released.

Known failing tests (currently none) are tracked in `docs/TODO-BUGS.md`.
