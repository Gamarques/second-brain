# Manual steps

Steps that cannot be verified from a local machine and need a person with
access to an external account or device.

## Backup/restore CI job (phase B1)

The `backup-restore` job in `.github/workflows/ci.yml` runs
`bash tools/test/backup-restore.test.sh` on `ubuntu-latest`. It was validated
locally (PyYAML load, shellcheck step executed, the test's image-build path run
with `SB_TEST_BUILD=1`), but never on a GitHub runner.

1. Push the branch and open (or update) the pull request.
2. Run `gh pr checks` and wait for "Backup and restore end-to-end (Docker)".
3. Confirm it passes and that its log ends with `N passed, 0 failed`.
4. Note the duration of the "Run backup/restore end-to-end test" step. It
   includes building the Dockerfile without a cache, because the runner has no
   `second-brain-dev:local` image. If it approaches the 30-minute job timeout,
   raise `timeout-minutes` or add a build cache.
