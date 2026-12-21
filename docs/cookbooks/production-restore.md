---
publish: true
eleventyNavigation:
  key: Production restore
  parent: Cookbooks
---

# Restore production data

This cookbook covers restoring a verified backup onto a newly provisioned Pi and the Pi capture and local rehearsal required for cutover acceptance. For the full host replacement procedure, start with the [clean Pi rebuild cookbook](../raspberry-pi-rebuild.md). For replacing data on a trusted existing cluster, follow the [existing-cluster restore cookbook](../production-existing-cluster-restore.md).

## Contents

1. [Fresh-deployment restore](#fresh-deployment-restore)
   1. [Retrieve and verify a backup](#retrieve-and-verify-a-backup)
   2. [Restore into empty storage](#restore-into-empty-storage)
   3. [Verify and approve reopening](#verify-and-approve-reopening)
   4. [Recover from a failure](#recover-from-a-failure)
2. [Restore-owned Pi capture and local rehearsal](#restore-owned-pi-capture-and-local-rehearsal)

## Fresh-deployment restore

Restore is recovery at the backup's recorded immutable application release, not an upgrade or in-place repair. It targets explicitly identified, empty application storage on the newly provisioned Pi; the separate local k3d rehearsal appears below. Never deploy the normal application first: initialization populates databases and derived volumes. Restore itself never wipes, merges or overwrites existing data.

For an existing cluster, including a healthy idle site, a retained failed-release operation, or a failed restore, follow the [existing-cluster restore cookbook](../production-existing-cluster-restore.md). It separates failed-release closeout, explicitly approved application-data reset, and the unchanged empty-storage restore. Use that cookbook when restore reports that storage is not empty; do not bypass the check. This preserves the Pi, K3s, HTTPS state, configuration and backup authorization. Use the [Pi rebuild cookbook](../raspberry-pi-rebuild.md) instead when the host is lost or its integrity or disk is suspect.

### Retrieve and verify a backup

To retrieve the current verified backup, run this in workstation fish from the repository root. Choose a **new** destination directory under an existing parent with no symlink components:

```fish
mkdir -p "$HOME/.local/share/recipe-db"
mise run --raw retrieve-verified-backup "$HOME/.local/share/recipe-db/rehearsal-backup"
```

The command uses the operator SSH key and verified host keys under `~/.config/recipe-db/ssh/`, connecting to `piadmin@recipe-pi.home` by default; pass `--pi user@hostname` to select another Pi. Keep `--raw`: SSH may request the key's passphrase, and Mise must leave the command in the terminal foreground for that prompt. One authenticated SSH connection is shared across all steps and closed on success or failure, so the key needs unlocking only once. Its temporary control socket is kept in a private local directory; no key passphrase is saved. If sudo requires authentication, a separate `Pi sudo password` prompt requests the Pi login password, not the SSH key passphrase. The password stays in process memory for this invocation and is sent only through encrypted SSH standard input, never command arguments or files. The Pi must already have the configured backup uploader, Python 3, rclone, working Drive authorization and sudo permission.

Success prints JSON containing `backupId` and absolute `manifest` and `archive` paths. The command requires a healthy, non-overdue uploader check, selects the exact verified baseline (including for `verified-unchanged`), and streams both files from Drive through SSH without staging backup files on the Pi or copying authorization. It verifies baseline hashes, manifest identity and archive size/hash, then rechecks backup health and baseline identity before publishing the local pair. If the baseline changes, rerun the command. No manual backup-ID confirmation is needed.

The destination has mode `0700` and files have mode `0600`. Existing destinations and destination symlinks are refused; failed or interrupted transfers are not published as completed downloads. This retrieves an existing backup only: it does not capture, upload, delete, prune, restore or start a rehearsal. Drive reads may refresh the Pi's authorization. Keep these production-data files private and out of shared logs and CI artifacts.

For a selected historical restore point, first inspect the complete remote points with `--catalog`, then retrieve the exact ID directly to a new private workstation directory. This option does not require the latest uploader status to be healthy or recent, and never falls back to another point:

```fish
mise run --raw retrieve-verified-backup --catalog
set -l BACKUP_ID '<exact-backupId-from-catalog>'
mkdir -p "$HOME/.local/share/recipe-db/rehearsals"
and mise run --raw retrieve-verified-backup --backup-id "$BACKUP_ID" \
  "$HOME/.local/share/recipe-db/rehearsals/backup-$BACKUP_ID"
```

The selected package's identity and manifest are checked, and the archive and manifest are streamed over the existing authenticated SSH connection and verified before publication. Missing, ambiguous, incomplete, changed or corrupt points fail without leaving a download. Backup files are never staged on the Pi; only read-only Drive access is used, which may refresh authorization.

If the original Pi is unavailable and no verified package was downloaded beforehand, provision the replacement Pi and [authorize Drive interactively there](../google-drive-authorization.md#1-authorize-on-a-new-pi) before retrieving the backup. Recovery no longer depends on an authorized rclone config in the workstation or encrypted dotfiles.

### Restore into empty storage

For a cutover release, prepare the private backup inputs for the exact artifact and install them with `backup-configure.yml` before importing when possible; this leaves the timer disabled. Do not reopen a cutover restore until the later Pi capture and exact-package local rehearsal succeeds.

Run this on the **workstation, in fish, from the repository root**. Use the private Pi values and kubeconfig produced by the rebuild procedure, the verified backup pair, and a new private state directory:

```fish
umask 077
set -g VALUES "$HOME/.config/recipe-db/deployment/pi-values.yaml"
set -g PACKAGE_MANIFEST /absolute/path/to/backup/manifest.json
set -g PACKAGE_ARCHIVE /absolute/path/to/backup/snapshot.tar
set -g BACKUP_ID (jq -er .backupId "$PACKAGE_MANIFEST")
set -g STATE_DIRECTORY "$HOME/.config/recipe-db/backup/restore-$BACKUP_ID"
set -gx KUBECONFIG "$HOME/.config/recipe-db/kubeconfig/pi.yaml"
mise run production-k3d restore "$VALUES" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" \
  "$BACKUP_ID" "$STATE_DIRECTORY" "RESTORE-$BACKUP_ID"
```

All file arguments are absolute. The values file explicitly selects target, context, namespace, storage and workstation-held secret inputs; confirmation binds the operation to the selected backup identity. Preserve the original package/manifest pair. Restore verifies package integrity, release identity and the complete application-data inventory before modifying the target. It refuses invalid or unsafe packages and does not extract untrusted paths directly into the target.

The optional final `MAX_STAGING_BYTES` argument defaults to 8 GiB. If the selected package was prepared with a higher staging limit, pass that exact value; for a package from the [cutover package preparation procedure](../production-infrastructure-cutover-cookbook.md#3-prepare-and-rehearse-the-cutover-package-locally), use the limit recorded during preparation. This does not bypass the restore's storage-space or package-integrity checks.

The recorded release artifact and every application image must remain available. The corresponding release commit and unchanged render inputs must be present locally, and all configured secret inputs must be supplied independently; secrets are not recovered from backup. Restore verification performs no application writes and does not require an owner bearer token. No mutable image tag, replacement release, application build or implicit upgrade substitutes for a missing prerequisite. Pi restore retains the provisioning/storage-identity safeguards above; this command does not provision or reimage a device.

Restore maintains a public-access barrier through import and read verification. After successful checks, it makes the site publicly readable while GraphQL remains in maintenance and application writes remain blocked. A failed or interrupted restore retains the barrier.

Restore holds a cluster-wide operation lock, refuses populated target storage and keeps application writers stopped during import. It verifies representative recipe, search, browse and image reads without creating records; an empty recipe dataset is valid. Upstream websites are not recovery prerequisites.

Restore refuses saved zero-replica backend or infrastructure workloads, including search, because their dependencies cannot be inferred safely. It reports each affected Deployment and does not start it automatically. This preflight runs before a fresh restore acquires its Lease or creates a barrier, and before an existing-cluster reset clears storage. For an existing recovery operation, preserve its barrier, Lease, state and storage while the operator investigates; the existing reset/restore path does not override the saved replica counts. Do not retry an import or manually alter recovery state to bypass this safeguard. Zero-replica frontends retain their supported behavior; browse may run temporarily for read verification only when release metadata identifies it as a frontend.

On a fresh Pi, restore runs the guarded storage preflight and creates the retained StorageClass before applying Traefik infrastructure. HTTPS needs this class for its separate ACME certificate PVC and the private ACME contact Secret, which deploy and restore both install before starting Traefik. The Let's Encrypt certificate and ACME account key are outside the application backup; preserve them separately or allow certificate reissuance, as described in [HTTPS certificate operations and recovery](../production-kubernetes.md#https-certificate-operations-and-recovery). Certificate-challenge access is separate from application access; router forwarding need not be disabled solely for guarded restore.

### Verify and approve reopening

Successful read checks do not prove write propagation. Restore finishes in a saved `awaiting-signoff` state: GraphQL remains in maintenance, public read routes are available, and the restore Lease is retained. Inspect the saved state and live access status before taking another action:

```fish
mise run production-k3d restore-status "$VALUES" "$STATE_DIRECTORY"
```

If a read check failed after the import was confirmed complete, investigate first, then request only a read-only recheck:

```fish
mise run production-k3d restore-recheck "$VALUES" "$STATE_DIRECTORY" "RECHECK-RESTORE-$BACKUP_ID"
```

An incomplete or uncertain import cannot use this recheck; follow the existing approved reset/restore recovery path. Never import again into populated storage.

Before sign-off, manually verify the read-only site: open a recipe and its image, search for a recipe, and verify sign-in if configured. Automated read checks do not replace these operator checks.

For a cutover Pi restore, do not run `restore-reopen` yet. Complete the [restore-owned Pi capture and local rehearsal](#restore-owned-pi-capture-and-local-rehearsal), confirm the exact Pi-produced package passed its local read-only restore, and return here with the original Pi restore still awaiting sign-off.

After the required checks and any cutover rehearsal, confirm the status identifies the intended target and retained Lease, reports passed read checks, and observes GraphQL maintenance. The operator must separately approve reopening. Read the exact holder from saved state:

```fish
set -g HOLDER (jq -er .holder "$STATE_DIRECTORY/restore-state.json")
mise run production-k3d restore-reopen "$VALUES" "$STATE_DIRECTORY" "OPEN-RESTORE-$BACKUP_ID-$HOLDER"
```

The command records that writes may open before switching GraphQL to production and releases ownership only after successful completion. On failure, interruption or uncertain mode transition, inspect status; do not assume writes stayed blocked, restore the previous backup automatically, delete the Lease, or discard recovery state. Keep or re-establish the access barrier when safe. Operator-directed write checks happen only after sign-off and outside restore.

### Recover from a failure

A nonzero exit is never a partial success. Preserve the private restore state directory and Lease. Inspect `restore-status`, the saved phase, explicit target/context and `lock-status` before any operator action. Do not use `backup-exit`, ordinary deployment, a forced lock deletion or a second restore to open or overwrite a partial target. Stop any surviving operator process and isolate the failed target: stop all Deployments and restartable controllers, suspend Jobs/CronJobs, remove only stopped worker/helper Pods, and retain the public routing barrier. If the import is complete but reads failed, use the read-only recheck only after investigation; if import completion is uncertain, use the existing approved reset/restore recovery path. A pending restore may also be previewed and reset with separate approval to select another backup without opening writes. `restore-abandon` releases the exact retained Lease only after checking the saved target/configuration, workload isolation and routing barrier; it does not delete data or reopen access:

```fish
mise run production-k3d restore-abandon "$VALUES" "$STATE_DIRECTORY" \
  "$HOLDER" "ABANDON-$HOLDER-AFTER-ISOLATION"
```

Abandonment does not make partial volumes reusable. Collect any investigation evidence by hand before discarding data, then either select another genuinely fresh target or follow the separately confirmed [existing-cluster reset procedure](../production-existing-cluster-restore.md).

## Restore-owned Pi capture and local rehearsal

This procedure applies only to cutover acceptance after a clean Pi restore has reached `awaiting-signoff`. It makes one backup of the restored immutable release without signing off, reopening writes, or releasing the restore Lease. Keep the backup timer disabled. For a rebuilt host, first authorize Drive interactively using the [fresh-host procedure](../google-drive-authorization.md#1-authorize-on-a-new-pi). Use the already-installed backup inputs and immutable release reference for the exact package; if inputs are not aligned, stop because this procedure does not perform alignment.

On the **workstation fish shell**, confirm the pending restore and save the exact Lease UID. Keep `VALUES`, `STATE`, and all downloaded package files private:

Use the exact absolute values-file and state-directory paths from the original restore; replace `<original-operation>` below with its existing state directory. Do not create a new restore state directory.

```fish
set -g VALUES "$PWD/.secrets/fresh-target-values.yaml"
set -g STATE "$PWD/.backups/restore-<original-operation>"
set -gx KUBECONFIG "$HOME/.config/recipe-db/kubeconfig/pi.yaml"
umask 077
set -g RESTORE_STATUS "$STATE/restore-status.json"
mise run production-k3d restore-status "$VALUES" "$STATE" > "$RESTORE_STATUS"
and jq -e '.savedProgress.status == "awaiting-signoff"
  and .savedProgress.phase == "pending-signoff"
  and .savedProgress.readChecks.status == "passed"
  and .observed.graphql.mode == "maintenance"
  and .observed.publicRoutes.normalRoutesObserved
  and .savedStateMatchesCluster
  and (.writesMayHaveOpened | not)' "$RESTORE_STATUS"
and set -g RESTORE_ID (jq -er .backupId "$STATE/restore-state.json")
and set -g RESTORE_HOLDER (jq -er .holder "$STATE/restore-state.json")
and set -g RESTORE_ARTIFACT (jq -er .artifact "$STATE/restore-state.json")
and mise run production-k3d lock-status "$VALUES" > "$STATE/restore-lease.json"
and set -g RESTORE_LEASE_UID (jq -er --arg holder "$RESTORE_HOLDER" \
  --arg artifact "$RESTORE_ARTIFACT" '
  select(.spec.holderIdentity == $holder
    and .metadata.annotations["recipe-db/operation"] == "restore"
    and .metadata.annotations["recipe-db/release"] == $artifact
    and .metadata.annotations["recipe-db/phase"] == "awaiting-signoff")
  | .metadata.uid' "$STATE/restore-lease.json")
```

Transfer `RESTORE_ID`, `RESTORE_HOLDER`, and `RESTORE_LEASE_UID` to the operator at the Pi. On the **Raspberry Pi POSIX shell**, request the capture explicitly:

```sh
sudo /usr/local/sbin/recipe-db-backup-upload restore-capture \
  --config /etc/recipe-db/backup.json \
  --restore-id "$RESTORE_ID" \
  --restore-holder "$RESTORE_HOLDER" \
  --restore-lease-uid "$RESTORE_LEASE_UID" \
  --confirmation "CAPTURE-RESTORE-$RESTORE_ID-$RESTORE_HOLDER"
```

The capture is bound to the pending restore's exact Lease, release and storage identities. It requires the timer disabled and creates one verified off-device backup without reopening writes or pruning previous backups. A failed capture retains the restore state and access barrier; never use `backup-exit` or `restore-reopen` to recover.

If the command fails, stop and inspect status before any retry:

```sh
sudo /usr/local/sbin/recipe-db-backup-upload status --config /etc/recipe-db/backup.json
sudo systemctl is-enabled recipe-db-backup.timer
sudo systemctl is-active recipe-db-backup.timer
sudo jq -er '.maxStagingBytes // 8589934592' /etc/recipe-db/backup.json
```

If status does not confirm the capture completed successfully and the timer remains disabled, preserve the restore Lease, capture state and access barrier, and stop for operator direction. Do not retry when the phase or outcome is uncertain.

Keep the restore Lease, capture state and barrier. On the **Raspberry Pi POSIX shell**, retry only the upload of the same complete validated snapshot after an upload failure; this never recaptures:

If interruption occurred after the complete snapshot was marked `upload-pending` but before capture progress was advanced, an explicit retry can validate and upload that same snapshot without recapturing. It refuses a missing or incomplete snapshot.

Use the exact `RESTORE_ID`, `RESTORE_HOLDER`, and `RESTORE_LEASE_UID` values transferred for the original capture.

```sh
sudo /usr/local/sbin/recipe-db-backup-upload restore-upload-retry \
  --config /etc/recipe-db/backup.json \
  --restore-id "$RESTORE_ID" \
  --restore-holder "$RESTORE_HOLDER" \
  --restore-lease-uid "$RESTORE_LEASE_UID" \
  --confirmation "RETRY-UPLOAD-RESTORE-$RESTORE_ID-$RESTORE_HOLDER"
```

After a verified upload, or when returning GraphQL to maintenance was interrupted, resume using the exact same IDs and Lease UID. This also resumes an interruption during projection refresh:

```sh
sudo /usr/local/sbin/recipe-db-backup-upload restore-maintenance-resume \
  --config /etc/recipe-db/backup.json \
  --restore-id "$RESTORE_ID" \
  --restore-holder "$RESTORE_HOLDER" \
  --restore-lease-uid "$RESTORE_LEASE_UID" \
  --confirmation "RESUME-MAINTENANCE-RESTORE-$RESTORE_ID-$RESTORE_HOLDER"
```

Do not retry automatically or use either action if status or phase is uncertain. A maintenance-resume failure that leaves the cluster in backup mode requires operator direction.

After capture succeeds, verify Pi uploader status is `complete` for this restore and a distinct backup ID, then rerun the workstation `restore-status` and `lock-status` checks above. Require the same Lease UID and holder, `awaiting-signoff`, GraphQL maintenance, successful public reads, and writes still blocked. Confirm the timer remains disabled and do not sign off yet.

On the Pi, print the staging limit to carry to the workstation:

```sh
sudo jq -er '.maxStagingBytes // 8589934592' /etc/recipe-db/backup.json
```

Retrieve the **exact** new Pi backup into a new private workstation directory using the existing authenticated retrieval command:

```fish
set -g RUN_DIRECTORY "$HOME/.local/share/recipe-db/rehearsals/pi-restore-$RESTORE_ID"
mkdir -p "$HOME/.local/share/recipe-db/rehearsals"
and mkdir "$RUN_DIRECTORY"
and set -g BACKUP_DIRECTORY "$RUN_DIRECTORY/backup"
and mise run --raw retrieve-verified-backup --backup-id '<exact-new-backupId>' \
  "$BACKUP_DIRECTORY" > "$RUN_DIRECTORY/retrieval.json"
and set -g BACKUP_ID (jq -er .backupId "$RUN_DIRECTORY/retrieval.json")
```

Use the returned manifest and archive paths; keep the Pi package and receipt private. Carry the Pi's printed `maxStagingBytes` value to the workstation as `PI_MAX_STAGING_BYTES`; the final restore argument applies the same staging limit to the exact package. For the rehearsal, copy the private local-target values from `.secrets/local-values.yaml`, give them a new `recipe-db-rehearsal-<unique-suffix>` cluster/context and unused loopback HTTP/API ports, and keep the restored release's exact source revision and required local secrets available. Do not deploy application workloads first. Create the separate local cluster, then run the ordinary restore and its read-only checks against that exact Pi package:

```fish
set -g PI_MAX_STAGING_BYTES '<maxStagingBytes printed on the Pi; default is 8589934592>'
set -g LOCAL_VALUES "$RUN_DIRECTORY/local-values.yaml"
cp "$PWD/.secrets/local-values.yaml" "$LOCAL_VALUES"
and mise run create-auth-test-fixture
and set -gx AUTH_ACCOUNTS "$PWD/.secrets/auth-accounts.json"
and mise exec -- yq -i '.secrets."auth-accounts.json" = strenv(AUTH_ACCOUNTS)' "$LOCAL_VALUES"
set -gx LOCAL_CLUSTER "recipe-db-rehearsal-$RESTORE_ID"
and mise exec -- yq -i 'del(.rehearsalId) |
  .cluster = strenv(LOCAL_CLUSTER) |
  .context = "k3d-" + strenv(LOCAL_CLUSTER) |
  .httpPort = 18080 | .apiPort = 16445 |
  .origin = "http://127.0.0.1:18080"' "$LOCAL_VALUES"
and mise run production-k3d create-new "$LOCAL_VALUES"
and set -g PACKAGE_MANIFEST (jq -er .manifest "$RUN_DIRECTORY/retrieval.json")
and set -g PACKAGE_ARCHIVE (jq -er .archive "$RUN_DIRECTORY/retrieval.json")
and set -g LOCAL_STATE "$RUN_DIRECTORY/local-restore"
and mise run production-k3d --release-sources-from-git restore "$LOCAL_VALUES" \
  "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$BACKUP_ID" "$LOCAL_STATE" \
  "RESTORE-$BACKUP_ID" "$PI_MAX_STAGING_BYTES"
and mise run --raw production-k3d --release-sources-from-git restore-status "$LOCAL_VALUES" "$LOCAL_STATE" \
  > "$RUN_DIRECTORY/local-restore-status.json"
```

Require the saved status to identify this backup, a complete import, passed read checks, GraphQL maintenance and public read routes, with the restore still awaiting sign-off. Do not reopen the disposable local restore. Record the exact Pi backup ID and read-only rehearsal outcome in the [cutover acceptance record](../production-infrastructure-cutover-cookbook.md#8-sign-off-and-close-out); keep the record data-free. A local rehearsal does not prove Pi hardware, networking, HTTPS or Drive behavior.

After a successful rehearsal, remove the disposable cluster only when its data is no longer needed, using the exact confirmation procedure in [Kubernetes storage and deletion](../production-kubernetes.md#storage-pi-adaptation-and-destructive-deletion). If any command fails or status is uncertain, do not delete or reset the cluster, package or state; retain them for investigation and stop for operator direction.
