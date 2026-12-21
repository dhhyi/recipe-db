---
publish: true
eleventyNavigation:
  key: Bazel cache
  parent: "Guides: Development"
  order: 7
---

# Bazel disk-cache workflow artifacts

The Publish workflow reuses Bazel disk-cache snapshots to avoid repeating work in CI. This guide describes their use, trust boundaries, retention and diagnostics. The cache is separate from application release artifacts and the GHCR housekeeping workflow.

## Contents

- [Cache use](#cache-use)
- [Trust boundary](#trust-boundary)
- [Retention and cleanup](#retention-and-cleanup)
- [Cache health and diagnostics](#cache-health-and-diagnostics)
- [Related documents](#related-documents)

## Cache use

The quality-checks and ARM64 validation jobs keep separate snapshots. PR builds prefer a compatible snapshot from the same PR, then a trusted main snapshot. Main builds use an earlier main snapshot and can also reuse an eligible squash-merged PR's final-head snapshot. Unavailable, incompatible or invalid snapshots are skipped; if none is usable, the build runs with a cold cache.

Successfully uploaded snapshots can retain completed work from failed or cancelled runs. Cache failures do not replace the quality-check result or turn failed checks into successes.

## Trust boundary

Snapshots are validated before reuse. When main imports a merged PR snapshot, the PR must come from this repository and its producer must be a human collaborator with write, maintain or admin permission, Copilot, Dependabot or the repository's PR metadata bot. This is an explicit trust choice: validating snapshot contents and provenance does not prove that every cached action was honestly executed.

## Retention and cleanup

Main snapshots expire after 90 days and PR snapshots after seven days. The daily cleanup retains the newest five main snapshots per job and removes eligible snapshots for merged PRs earlier. Snapshots whose historical heads are no longer associated with their PR may also be removed early, including after a force push. Other snapshots for open or closed but unmerged PRs remain until expiry. Cleanup does not delete artifacts it cannot verify, and reports incomplete cleanup as a failure.

The cleanup workflow runs daily on main. It can also be started manually:

```sh
gh workflow run bazel-cache-cleanup.yaml --ref main
```

Successful main checks may prune older, unused cache content before upload. The current build's working set is protected. Failed or interrupted checks and PR builds preserve their cache without age or size pruning.

## Cache health and diagnostics

The main-only cache-health job reports cache failures and required pruning independently of publication. A cache-health failure can mark the workflow red without blocking publication when the required validation jobs succeed.

The Publish job logs distinguish cache misses, rejected snapshots and operational errors. They also report cache hits and executed actions. Rebuild explanations and execution logs are available as workflow artifacts, including after a build failure. Execution logs contain action commands, environment variables and cache information. A missing prior local action record on a fresh runner does not by itself establish a disk-cache miss.

## Related documents

- [Application release artifacts](production-releases.md)
- [GHCR housekeeping workflow](../../.github/workflows/ghcr-housekeeping.yaml)
