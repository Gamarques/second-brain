# TODO-BUGS

## Open

### TODO-005: Deploy workflow fails on every push to main when no VPS is configured
- Found: 2026-10-22 by GitHub Actions run 39830628333 (Deploy) after merging PR #1, `.github/workflows/deploy.yml`
- Evidence: `/home/runner/.ssh/config line 2: no argument after keyword "hostname"` then exit 255 (secrets VPS_HOST / VPS_USER / VPS_SSH_KEY are unset)
- Expected / acceptance criteria:
  - Deploy is skipped (not failed) while `vars.DEPLOY_ENABLED != 'true'`, and runs normally when it is set.
  - No change to the production deploy steps themselves.
  - Documented in `docs/plano-branches-e-ambientes.md` section 4.
- Severity: low (noise now, becomes production deploy once a VPS exists)
- Status: open

### TODO-006: release-please cannot open its release PR
- Found: 2026-10-22 by GitHub Actions run 39833325177 (Release), `.github/workflows/release.yml`
- Evidence: `release-please failed: GitHub Actions is not permitted to create or approve pull requests`; it left the branch `release-please--branches--main--components--second-brain` behind.
- Expected / acceptance criteria:
  - Repo setting "Allow GitHub Actions to create and approve pull requests" enabled (Settings -> Actions -> General), or a PAT configured for release-please.
  - Re-running the Release workflow on main opens a release PR instead of failing.
  - The orphan branch is reused by release-please or deleted.
- Severity: low
- Status: open

### TODO-007: post-bootstrap command points to a path the CI deploy never creates
- Found: 2026-10-30 by doc review, `deploy/vps-setup.sh` (next step 6) and `deploy/DEPLOYMENT.md` ("Restart the model runtimes")
- Evidence: both say `cd /opt/second-brain && SECOND_BRAIN_DEPLOY_MODE=wait-engine bash deploy/deploy.sh`, but `.github/workflows/deploy.yml` copies the script with `scp compose.yaml deploy/deploy.sh vps:/opt/second-brain/`, i.e. to `/opt/second-brain/deploy.sh`. On a registry (CI) install `deploy/deploy.sh` does not exist; it only exists in build mode (full source tree uploaded).
- Expected / acceptance criteria:
  - The documented command works for both install modes (e.g. CI also places it at `deploy/deploy.sh`, or docs use the path that exists in each mode).
  - `vps-setup.sh` and `DEPLOYMENT.md` agree.
- Severity: low
- Status: open

### TODO-008: Docker Compose does not forward the AI_* provider variables
- Found: 2026-10-22 by P3 review, `compose.yaml` (`x-model-environment` forwards only `OPENROUTER_*` and requires `OPENROUTER_API_KEY`)
- Evidence: registry mode (`AI_PROVIDERS`, `AI_PROVIDER_<NAME>_*`, `AI_<ROLE>`) works when the engine runs on the host (verified against `dist/runtime-config.js`) but those variables never reach the `engine`, `auth`, `admin` and `automation-worker` containers. Profile variable names are dynamic, so a fixed `environment:` list cannot cover them.
- Expected / acceptance criteria:
  - Registry-mode variables reach all four runtime services in a Compose deployment, without exposing unrelated secrets to services that do not need them (decide: `env_file` with an allowlist vs. a generated override file).
  - `OPENROUTER_API_KEY` stays required for legacy installs (no setting AI_* means today's behavior) but not for registry-only installs.
  - A deployment test covers legacy and registry mode.
  - Legacy installs (OPENROUTER_* only) work unchanged.
- Severity: medium (blocks provider alternation in Docker; legacy Docker installs unaffected)
- Status: open

### TODO-009: first `npm run dev` on a fresh database prints a failure and skips the next-step hint
- Found: 2026-11-04 by the user's first local run (screenshot of the terminal), `tools/local-dev.mjs` (`up`, lines ~166-196)
- Evidence: with an empty database `docker compose up --detach --build` ends with `Container ...-engine-1 Error dependency engine failed to start` / `...-admin-1 ... failed to start` / `dependency failed to start: container second-brain-dev-engine-1 is unhealthy`, then `The local Docker Compose command failed.` and exit 1. engine/admin/worker log "Active embedding spaces are missing... Bootstrap the owner account before the engine can start." which is expected until `npm run dev:bootstrap` runs. `runCompose` aborts via `fail()` before the hint "finish the one-time owner setup with npm run dev:bootstrap" is printed.
- Expected / acceptance criteria:
  - On a fresh database the command explains that the failure is the expected "owner not created yet" state and prints the exact next command (`npm run dev:bootstrap`) before exiting, or exits 0 with that hint.
  - Real failures (build error, postgres unhealthy, migration failure) still exit non-zero with the original message.
  - A test or manual check covers fresh-database and already-bootstrapped runs.
- Severity: low (confusing first-run UX, no functional defect)
- Status: open

### TODO-010: password recovery via email (feature)
- Found: 2026-12-04, when the owner could not sign in to the local instance and `npm run dev:bootstrap` answered "The bootstrap state does not match this request." (the repo has no password reset path; the only fix was wiping the database).
- Evidence: `apps/server/src/services/auth/bootstrap-account.ts` and `user-store.ts` only create/verify the owner; no reset flow, no mail sender found in the repo.
- Expected / acceptance criteria:
  - A "forgot password" flow on the OAuth sign-in page: the user submits an email, receives a single-use, expiring (short TTL) reset link, and sets a new password.
  - Same response whether or not the email exists (no account enumeration); rate limits per email and per IP; token stored hashed; token invalidated after use; existing sessions/refresh tokens revoked after a reset.
  - Mail transport is configurable by env (SMTP) and optional: with no SMTP set, the flow is disabled, and an operator CLI reset (`npm run dev:reset-password`, interactive, never prints the password) covers local/VPS.
  - Works for local (`127.0.0.1`) and production (`SECOND_BRAIN_PUBLIC_URL`) links; documented in `deploy/DEPLOYMENT.md` and the getting-started docs; migration frozen in the contract tests.
  - Tests: token expiry, reuse, wrong token, rate limit, no enumeration.
  - Needs a short plan doc (`docs/plano-recuperacao-senha.md`) reviewed before implementation.
- Severity: medium (feature; blocks recovering an owner account without data loss)
- Status: open

### TODO-011: Claude Code cannot authenticate over loopback (invalid_redirect_uri with client ID metadata document)
- Found: 2026-12-04 while connecting Claude Code 2.1.295 to `http://127.0.0.1:8080/mcp`
- Evidence: `error=invalid_redirect_uri ... did not match any of the client's registered redirect_uris`. Claude Code uses `client_id=https://claude.ai/oauth/claude-code-client-metadata`, whose document lists `http://localhost/callback` and `http://127.0.0.1/callback` (no port), but it sends `redirect_uri=http://localhost:<random port>/callback`. Reproduced with curl against `/auth`: port 39373 -> 400, no port -> 303. oidc-provider treats the client as `application_type: web` (not set in the document), so loopback ports are matched exactly (RFC 8252 section 7.3 says to allow any port).
- Expected / acceptance criteria:
  - A client whose metadata document (CIMD) or DCR registration lists a loopback redirect URI without a port may authenticate with any loopback port, on `localhost`, `127.0.0.1` and `[::1]`; non-loopback and https redirects stay exact-match.
  - Regression test for both the CIMD and DCR paths; contract tests stay green; no weakening of `safeClientMetadataUrl`.
  - Documented in `docs/getting-started.*` section 4.
- Workaround (verified): register a DCR client with `redirect_uris:["http://localhost:39373/callback"]` and `claude mcp add --transport http -s local --client-id <id> --callback-port 39373 second-brain <url>`.
- Severity: medium (blocks the documented Claude Code flow locally; production https is unaffected only if the client registers an https redirect, unverified)
- Status: open

### TODO-012: Brain Pack import stays in "indexing"; worker job fails in ~25 ms with BRAIN_PACK_IMPORT_FAILED and no logged cause
- Found: 2026-12-05 during the local export/import rehearsal (dev stack, 2 documents, 1.9 KB pack exported from the same brain and re-imported into a new folder).
- Evidence: export completed and the archive is valid (SHA-256 equals the UI fingerprint). Import validated and previewed ("2 new"), review frozen, Publish clicked; the run sits at `indexing`, progress `{"stage":"queued","processedItems":0}`. Worker log: `job_started` then `job_retry_scheduled code=BRAIN_PACK_IMPORT_FAILED` 20-30 ms later, attempts 1-3 (19:58:30, 19:59:00, 20:00:00). Network from the worker to openrouter.ai returned 200 at the time, the 2 documents typed in the UI embedded fine, and `embedding_spaces` has an active `knowledge_chunk` space, so it is not an obvious provider/TLS failure.
- Root cause not found: `brain-pack-runner.ts` `failure()` collapses any untyped error from `service.index()` into `BRAIN_PACK_IMPORT_FAILED` and the original `cause` is never logged, so the real exception is invisible.
- Expected / acceptance criteria:
  - The worker logs the sanitized cause class/code of an untyped failure (no content, no keys) so this is diagnosable.
  - Root cause identified and fixed; importing a pack that was exported from the same brain reaches `completed` with documents, revisions and embeddings published.
  - Regression test for the failing path.
- Severity: high (blocks the Brain Pack plan for moving knowledge to the VPS)
- Status: open

### TODO-013: admin home question-box test times out under CPU load (flaky)
- Found: 2026-12-06 while running `node tools/test.mjs` in parallel with the Docker backup/restore end-to-end test (Windows 11, Git Bash).
- Evidence: `admin :: src/routes/home.test.tsx :: answers from the home question box and cancels a stale request` failed with `Error: Test timed out in 5000ms.` (took 5154 ms; the other 6 tests in the file passed). An immediate rerun of `node tools/test.mjs` alone reported `1171/1171 tests passed`. No admin code was changed in that branch.
- Expected / acceptance criteria:
  - The test does not depend on wall-clock speed (fake timers, or an explicit timeout sized for slow CI machines), and passes repeatedly under load, e.g. `npx vitest run src/routes/home.test.tsx` while another CPU-heavy job runs.
- Severity: low (test-only; can produce a false NEW failure in the regression runner)
- Status: open

## Done

### TODO-001: admin deployment test asserts POSIX file mode 0600 on Windows
- Found: 2026-10-22 by regression baseline run (Windows 11, Node 26.7), `apps/server/test/admin-deployment.test.ts` ("generates a missing configuration encryption key before Compose interpolates it")
- Evidence: `AssertionError: expected 438 to be 384` (438 = 0o666, 384 = 0o600; Windows has no POSIX modes)
- Expected / acceptance criteria:
  - The mode assertion is skipped or adapted only on `win32` (still enforced on POSIX); the key-generation behaviour stays asserted everywhere.
  - `cd apps/server && npx vitest run test/admin-deployment.test.ts` passes on Windows.
  - Production code (`deploy/deploy.sh`) is not weakened.
- Severity: low
- Status: done (Jev 3.83, 2026-10-22)

### TODO-002: admin server config test hardcodes POSIX paths
- Found: 2026-10-22 by regression baseline run, `apps/server/test/admin-main.test.ts` ("uses safe local defaults and accepts explicit deployment values")
- Evidence: `assetsDirectory` received `C:\workspace\admin-ui`, expected `/workspace/admin-ui` (`readAdminServerConfiguration({}, "/workspace")`)
- Expected / acceptance criteria:
  - Expected values are built with `path.resolve`/`path.join` (or the test is otherwise OS-independent) without changing `readAdminServerConfiguration` behaviour on POSIX.
  - `cd apps/server && npx vitest run test/admin-main.test.ts` passes on Windows.
- Severity: low
- Status: done (Jev 3.80, 2026-10-22)

### TODO-003: release source archive includes secret-looking files on Windows
- Found: 2026-10-22 by regression baseline run, `apps/server/test/release-artifact.test.ts:364` ("builds a deterministic source archive with a security-conscious layout")
- Evidence: archive entry names contain `leak-claude-state`, `leak-env`, `leak-service-account` (fixtures that must be excluded). Likely cause: exclusion rules in `apps/server/src/release/artifact.ts` compare POSIX-style paths/separators.
- Expected / acceptance criteria:
  - Root cause identified; the exclusion works on Windows AND POSIX (this is a security control: `.env`, service accounts and Claude state must never ship in a release archive).
  - `cd apps/server && npx vitest run test/release-artifact.test.ts` passes on Windows; test is not weakened (the forbidden-names assertion stays).
  - No change that makes the archive non-deterministic.
- Severity: low (was high; premise disproved)
- Status: done (Jev 3.68 after 3 rounds, 2026-10-22)
- Resolution: root cause was the Windows-only test fixture (`ln -s` copies files under Git Bash), NOT the archive builder; real Windows release builds were never affected. Fixture now stages mode 120000 symlinks in the git index. Mutation check (disabling the symlink exclusion) makes the test fail with the original leak names; PR #1 CI on ubuntu/Node 22 passes. Severity downgraded to low.

### TODO-004: admin tests fail on Node >= 25 (global localStorage shadows jsdom)
- Found: 2026-10-22 by `npx vitest run` in `apps/admin` on Node 26.7
- Evidence: 116 failures, `TypeError: Cannot read properties of undefined (reading 'clear')`; passes with `NODE_OPTIONS=--no-experimental-webstorage`.
- Expected / acceptance criteria:
  - `cd apps/admin && npx vitest run` (no env var) passes on Node 26 — e.g. a setup-file/vitest config fix — without breaking Node 22.
  - `tools/test.mjs` workaround can then be removed or left harmless.
- Severity: medium
- Status: done (Jev 3.31 after 2 rounds, 2026-10-22)
