# Production image releases

This guide explains the immutable GHCR release artifact produced by the `Publish` workflow for maintainers and operators validating release inventory and registry access. For the ten-step release outline, existing commands and steps that are not yet supported, use the [production release cookbook](production-release-cookbook.md).

**Table of contents**

- [Get and verify a release](#get-and-verify-a-release)
- [GHCR access and permissions](#ghcr-access-and-permissions)
- [Retry and recovery](#retry-and-recovery)

After the `Publish` workflow validates a commit on `main`, it publishes one immutable release inventory to GHCR. New inventories use schema version 3; existing schema-1 and schema-2 inventories remain valid for release, deployment, backup, and recovery operations. Schema 1 has no migration metadata, which does not establish that no migration is required. Older inventories have no release-bound smoke verifier, so those checks are unavailable rather than passed. Production deployment is manual. Pull the inventory by its digest, not by the `sha-<revision>` discovery tag or an application's compatibility `latest` tag.

The inventory is `release.json`, pushed as an OCI artifact with artifact type `application/vnd.dhhyi.recipe-db.release.v1+json` and a JSON payload media type of `application/json`. The OCI artifact type is independent of the inventory's `schemaVersion`. In schema 3, `revision` is the full Git commit SHA, `images` contains exactly the backend, API, and frontend projects selected from `.project.yaml`, `migrations` is a deterministic array derived from validated migrator manifests, and `smokeTest` identifies the verifier built for that release. Each image is an immutable repository digest whose index has runnable `linux/amd64` and `linux/arm64` manifests. Other non-runnable descriptors, such as attestations, may also be present.

```json
{
  "schemaVersion": 3,
  "revision": "<full-commit-SHA>",
  "smokeTest": "ghcr.io/dhhyi/recipe-db-smoke-test@sha256:<image-index-digest>",
  "images": {
    "<project-name>": "ghcr.io/dhhyi/recipe-db-<project-name>@sha256:<image-index-digest>"
  },
  "migrations": [
    {
      "service": "images",
      "fromVersion": 1,
      "toVersion": 2,
      "timeoutSeconds": 300,
      "image": "ghcr.io/dhhyi/recipe-db-migrator-images-1-to-2@sha256:<image-index-digest>"
    }
  ]
}
```

The example omits application entries and abbreviates SHAs/digests; the inventory contains the complete application membership and migration array (empty when no migrators are declared). Each migrator image reference and its service/version/timeout values must match the validated source manifest. Migrators are declared only as `migrators/<unique-safe-directory>/migration.json` with a regular sibling `Dockerfile`; the directory is the image-name suffix, not a transition selector. The manifest contains exactly `service`, `fromVersion`, `toVersion`, and `timeoutSeconds`: `service` matches `^[a-z][a-z0-9-]*$`, source and timeout are positive integers, target is at least 2 and exactly one greater than source. Repository validation requires an existing versioned storage owner (`authoritative-read-only` or `cleanup-participant`) and rejects duplicate transitions or unsafe paths. Migrator images are self-contained and use `/data` for the one service data volume; they are not `.project.yaml` projects, are excluded from development/demo generation, and do not install dependencies or mount checkout scripts at runtime. Run `mise run test-migrator-packaging` to build and execute the isolated fixture image with external data and version-marker assertions; the Publish workflow runs this validation through the cacheable `//:migrator_packaging_validation` Bazel target as part of `//:all`.

Published migrator indexes include the repository source and full revision metadata plus stable labels for artifact kind, service, source version, and target version. These labels support inventory but do not alone authorize deletion. The [weekly GHCR housekeeping workflow](../.github/workflows/ghcr-housekeeping.yaml) automatically removes eligible _versions_, never packages or source: it keeps build-cache and production versions from the last seven days, each current cache reference, the latest 20 final GitHub Releases plus any newer final releases from the last seven days, and every image manifest referenced by a retained release inventory. It also retains the latest inventoried version of each package. It inspects registry metadata and manifests without pulling images or checking live deployments, and does not coordinate with publishing. Its report lists retained/deleted versions and failures, not actual storage reclaimed. Migrator source removal remains a separate action after release closeout; arbitrary historical-backup upgrades are not guaranteed.

Housekeeping requires the `GHCR_INVENTORY_TOKEN` Actions secret: a classic personal access token belonging to the package owner with `read:packages` access. It uses this token only to inventory packages; the repository's `GITHUB_TOKEN` retains responsibility for version access and deletion. Manual workflow runs, including runs from branches, perform real deletions under the same retention policy.

Release protection verifies up to six image manifest graphs concurrently and reuses registry pull tokens. Registry reads retry transient failures at most twice; persistent failures still disable the affected deletions. GitHub API rate limits pause requests using `Retry-After` first, or `X-RateLimit-Reset` when `X-RateLimit-Remaining` is zero, then retry once. The log identifies the limit, response headers, chosen wait and any abort reason. Missing or invalid wait guidance, a repeated limit, or a wait exceeding the shared 3-hour-55-minute API budget aborts the entire run; the job timeout is 4 hours. Rerun after the limit resets; completed deletions are not rolled back. If publishing moves a cache's `latest` reference after inventory, housekeeping refreshes that package's complete version inventory once and requires the active reference to match before deleting anything in that package. Progress is streamed to the Actions log.

The workflow publishes the artifact only after validating every application, migrator, and smoke verifier image and platform. The equivalent ORAS push is:

```sh
oras push \
  --artifact-type application/vnd.dhhyi.recipe-db.release.v1+json \
  --annotation org.opencontainers.image.source=https://github.com/dhhyi/recipe-db \
  --annotation "org.opencontainers.image.revision=$revision" \
  "ghcr.io/dhhyi/recipe-db-releases:sha-$revision" \
  release.json:application/json
```

## Get and verify a release

Use the exact `ghcr.io/dhhyi/recipe-db-releases@sha256:...` reference printed by the successful workflow. The `sha-<full-SHA>` tag is only a discovery aid:

```sh
revision=<full-commit-SHA>
oras manifest fetch --descriptor "ghcr.io/dhhyi/recipe-db-releases:sha-$revision"
oras pull ghcr.io/dhhyi/recipe-db-releases@sha256:<artifact-digest> --output release
jq -e --arg revision "$revision" \
  '(.schemaVersion == 1 or (.schemaVersion == 2 and (.migrations | type == "array")))
   and .revision == $revision and (.images | type == "object")' \
  release/release.json
```

In a checkout, `sh .scripts/validate-production-release.sh release/release.json "$revision"` additionally checks exact category-derived application membership, migration/source consistency, and immutable GHCR digest references. Pull either platform explicitly:

```sh
jq -r '(.images[]), (.migrations[]?.image)' release/release.json | while IFS= read -r image; do
  docker pull --platform linux/amd64 "$image"
  docker pull --platform linux/arm64 "$image"
done
```

Routine publication already performs these inventory and platform checks, verifies public access, and reuses a complete immutable artifact rather than overwriting it; use this procedure when independently inspecting an artifact. Candidate staging renders migrator Jobs suspended with no retries. Staging never activates them; migration selection and execution belong to the separate guarded release step.

The successful workflow verifies the inventory, both image platforms, and anonymous artifact/image access before reporting the exact artifact digest. Use that digest for deployment. For manual artifact inspection and validation details, see the workflow implementation and validation scripts.

## GHCR access and permissions

The workflow requires `packages: write` to publish the application images and release artifact. This alone does not make packages public. In the GitHub Packages settings, set every `ghcr.io/dhhyi/recipe-db-*` application package and `ghcr.io/dhhyi/recipe-db-releases` to public, and confirm anonymous pulls before relying on a release. Newly created packages may need to be made public manually; a failed anonymous verification must be fixed and the workflow rerun.

## Retry and recovery

After `quality-checks` and `arm64-validation` succeed on `main`, `publish-devcontainers` and `publish-release` run in parallel. Each publishing job can be retried independently; a failed devcontainer build does not block or invalidate a production release. The overall workflow can fail even when the production release succeeded, so inspect the individual job results.

Rerun the failed job for the same commit after correcting a failed build or registry permission. Before building AMD64 production images or changing production image tags, `publish-release` freshly checks for an existing release rather than relying on the earlier ARM64 lookup. If a valid complete inventory already exists for that revision, the job verifies its inventory, both image platforms, and anonymous access, then reuses it without rebuilding or republishing. A missing inventory tag allows publication to proceed, including the first push that creates the release package; authentication and network failures still abort the lookup. An invalid existing inventory fails closed for investigation. Incomplete staging image uploads do not create a release inventory.

Compatibility `latest` tags are updated only after the release inventory is complete and verified, and only while that revision is still the `main` head. GHCR updates each application's tag independently, not atomically; if a tag update fails partway through, rerun the workflow to finish it. Deployment inputs remain the artifact and image digests, not these tags. Digests do not prevent package deletion or guarantee indefinite registry retention.
