#!/usr/bin/env bash
# GraphQL operation strings intentionally keep their variables literal.
# shellcheck disable=SC2016
set -Eeuo pipefail
set +x
umask 077

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
upload="$root/provisioning/files/backup-upload.py"
validator="$root/.scripts/validate-backup-package.py"
# shellcheck source=.scripts/lib/rehearsal-k3d.sh
source "$root/.scripts/lib/rehearsal-k3d.sh"
# shellcheck source=.scripts/lib/project-metadata.sh
source "$root/.scripts/lib/project-metadata.sh"

die() {
  failure_reason=$*
  printf 'Upgrade rehearsal: %s\n' "$failure_reason" >&2
  exit 1
}

[[ $# == 5 ]] || die 'usage: mise run production-upgrade-rehearsal-k3d <backup-manifest> <backup-archive> <maintenance-retrieval.json> <candidate-release@sha256:digest> <new-absolute-result-directory>'
input_manifest=$1
input_archive=$2
retrieval_receipt=$3
candidate=$4
result_directory=$5
[[ $candidate =~ ^ghcr\.io/dhhyi/recipe-db-releases@sha256:[a-f0-9]{64}$ ]] \
  || die 'candidate must be an immutable recipe-db release artifact'
[[ $input_manifest == /* && $input_archive == /* ]] \
  || die 'backup manifest and archive paths must be absolute'

check_private_file() {
  local path=$1 mode
  [[ -f $path && ! -L $path && $(realpath -e "$path") == "$path" ]] \
    || die "required private input is not a regular canonical file: $path"
  [[ $(stat -c %u "$path") == "$EUID" ]] || die "private input is not owned by the current user: $path"
  mode=$(stat -c %a "$path")
  (((8#$mode & 077) == 0)) || die "private input must not be accessible by group or others: $path"
  local parent
  parent=$(dirname "$path")
  [[ $(stat -c %u "$parent") == "$EUID" ]] || die "private input directory is not owned by the current user: $parent"
  mode=$(stat -c %a "$parent")
  (((8#$mode & 077) == 0)) || die "private input directory must not be accessible by group or others: $parent"
}

check_private_file "$input_manifest"
check_private_file "$input_archive"
check_private_file "$retrieval_receipt"
[[ $(dirname "$input_manifest") == "$(dirname "$input_archive")" ]] \
  || die 'backup manifest and archive must be in the same private directory'
[[ $(basename "$input_manifest") == "$(basename "${input_archive%.tar.gz}").manifest.json" ]] \
  || die 'backup manifest must be the sibling manifest for the supplied archive'

[[ $result_directory == /* && ! -e $result_directory && ! -L $result_directory ]] \
  || die 'result directory must be a new absolute path'
result_parent=$(dirname "$result_directory")
result_name=$(basename "$result_directory")
[[ $result_name != . && $result_name != .. && $(realpath -e "$result_parent") == "$result_parent" ]] \
  || die 'result directory parent must exist without symlink traversal'
[[ $(stat -c %u "$result_parent") == "$EUID" ]] \
  || die 'result directory parent must be owned by the current user'
parent_mode=$(stat -c %a "$result_parent")
(((8#$parent_mode & 077) == 0)) \
  || die 'result directory parent must not be accessible by group or others'
[[ $(dirname "$input_manifest") == "$result_parent" &&
$(dirname "$input_archive") == "$result_parent" ]] \
  || die 'copy the backup pair into the private result parent; successful runs remove only those copies'
case "$result_directory/" in
  "$root/"* | "$HOME/.config/"* | /var/lib/rancher/*)
    die 'results must be outside the checkout, operator configuration and runtime storage'
    ;;
esac
for tool in curl docker git jq k3d kubectl mise openssl oras python3 sha256sum stat yq; do
  command -v "$tool" > /dev/null || die "required tool not found: $tool"
done

backup_id=$(jq -er '.backupId | select(type == "string" and test("^backup-[0-9]+-[0-9]+$"))' "$input_manifest") \
  || die 'backup manifest has no valid backup ID'
source_release=$(jq -er '.source.artifact |
  select(test("^ghcr[.]io/dhhyi/recipe-db-releases@sha256:[a-f0-9]{64}$"))' "$input_manifest") \
  || die 'backup manifest does not identify an immutable recipe-db source release'
source_revision=$(jq -er '.source.revision |
  select(type == "string" and test("^[a-f0-9]{40}$"))' "$input_manifest") \
  || die 'backup manifest does not identify its source revision'
jq -e '.source.target == "pi" and .source.cluster == "recipe-db-pi"
  and .source.context == "recipe-db-pi" and .source.namespace == "recipe-db"' \
  "$input_manifest" > /dev/null || die 'backup package is not from the documented Pi production target'
[[ $candidate != "$source_release" ]] || die 'candidate must differ from the backup source release'
jq -e --arg id "$backup_id" --arg manifest "$input_manifest" \
  --arg archive "$input_archive" --arg artifact "$source_release" \
  --arg revision "$source_revision" --arg capturedAt "$(jq -r .capturedAt "$input_manifest")" '
  .backupId == $id and .manifest == $manifest and .archive == $archive
  and .maintenanceOperation.backupId == $id
  and .maintenanceOperation.status == "captured"
  and .maintenanceOperation.phase == "captured"
  and (.maintenanceOperation.uploadStatus == "verified-upload"
    or .maintenanceOperation.uploadStatus == "verified-unchanged")
  and .maintenanceOperation.capturedAt == $capturedAt
  and .maintenanceOperation.source.artifact == $artifact
  and .maintenanceOperation.source.revision == $revision
' "$retrieval_receipt" > /dev/null \
  || die 'retrieval receipt does not identify this exact backup and retained maintenance operation'
maintenance_operation_status=$(jq -r '.maintenanceOperation.status' "$retrieval_receipt")
maintenance_operation_phase=$(jq -r '.maintenanceOperation.phase' "$retrieval_receipt")
backup_status=$(jq -r '.maintenanceOperation.uploadStatus' "$retrieval_receipt")
backup_archive_sha=$(jq -er '.archive.sha256 | select(test("^[a-f0-9]{64}$"))' "$input_manifest") \
  || die 'backup manifest has no valid archive digest'
backup_captured_at=$(jq -er '.capturedAt | select(type == "string" and length > 0)' "$input_manifest") \
  || die 'backup manifest has no capture timestamp'

reference_file="$HOME/.config/recipe-db/backup/backup-release-ref"
check_private_file "$reference_file"
mapfile -t release_references < "$reference_file"
[[ ${#release_references[@]} == 1 && ${release_references[0]} == "$source_release" ]] \
  || die 'backup source release does not match the documented local backup-release-ref'
git -C "$root" cat-file -e "$source_revision^{commit}" 2> /dev/null \
  || die 'backup source revision is not available in this checkout; fetch it before rehearsing'

mkdir -m 700 -- "$result_directory"
work="$result_directory/.private"
mkdir -m 700 -- "$work"
started_at=$(date -u +%FT%TZ)
started_epoch=$(date +%s)
phase=preflight
failure_reason=''
rehearsal_status=failed
remote_status_independently_verified=false
cleanup_status=not-run
private_data_removed=false
input_copies_removed=false
cluster_created=false
cluster=''
cluster_driver=''
cluster_values=''
source_worktree=''
candidate_worktree=''
source_worktree_created=false
candidate_worktree_created=false
run_id=$(openssl rand -hex 8)
port_offset=$((16#${run_id:0:4} % 8000))
http_port=$((20000 + port_offset))
api_port=$((30000 + port_offset))
source_sample_file="$work/source-sample.json"
request="$work/request.json"
response="$work/response.json"
curl_config="$work/curl.conf"
owner_token="$work/owner-token"
accounts_file="$work/auth-accounts.json"
fake_remote="$work/fake-remote"
fake_bin="$work/bin"
phases_file="$result_directory/.phases.json"
deleted_clusters=()
cluster_check_count=0
actual_versions='[]'
candidate_images='{}'
candidate_revision=''
candidate_migrations='[]'
candidate_migration_count=0
sample_relations_verified=false
source_package_status='not-checked'
input_package_validation_status=not-run
success_upgrade_status=not-started
candidate_smoke_outcome=not-run
migration_outcome=not-started
failure_recovery_status=not-started
post_backup_id=''
post_backup_upload_status=not-run
post_backup_restore_status=not-run
local_restore_reopens='[]'
post_backup_verification_status=not-started
release_acceptance_status=not-started
local_finalization_status=not-started
local_publication_evidence=not-used
release_lease_released=false

deployed_release=''
deployed_revision=''
deployed_identity_verified=false
deployed_image_inventory_verified=false
backup_storage_versions='[]'
source_storage_versions='[]'
backup_storage_versions_match_source=false
live_storage_workloads_ready=false
host_cpu_count=0
docker_memory_bytes=0
available_disk_bytes_before=0
available_disk_bytes_after=0
printf '[]\n' > "$phases_file"

# shellcheck disable=SC2329
remove_input_copies() {
  rm -- "$input_manifest" "$input_archive" "$retrieval_receipt" \
    && [[ ! -e $input_manifest && ! -e $input_archive && ! -e $retrieval_receipt ]]
}

# These functions are reached indirectly through the EXIT trap.
# shellcheck disable=SC2329
write_result() {
  local success=$1 finished elapsed cluster_name retained_worktrees result_status
  result_status=failed
  [[ $success != true ]] || result_status=passed
  [[ $success == true ]] || result_status=$rehearsal_status
  finished=$(date -u +%FT%TZ)
  elapsed=$(($(date +%s) - started_epoch))
  cluster_name=$cluster
  retained_worktrees=$(jq -nc --arg source "$source_worktree" --arg candidate "$candidate_worktree" \
    --argjson sourceCreated "$source_worktree_created" --argjson candidateCreated "$candidate_worktree_created" '
      [(if $sourceCreated then $source else empty end),
       (if $candidateCreated then $candidate else empty end)]')
  jq -n --arg status "$result_status" \
    --arg phase "$phase" --arg failure "$failure_reason" \
    --arg started "$started_at" --arg finished "$finished" --argjson elapsed "$elapsed" \
    --arg backupId "$backup_id" --arg backupRelease "$source_release" \
    --arg backupRevision "$source_revision" --arg backupArchiveSha256 "$backup_archive_sha" \
    --arg backupCapturedAt "$backup_captured_at" \
    --arg maintenanceStatus "$maintenance_operation_status" \
    --arg maintenancePhase "$maintenance_operation_phase" \
    --arg backupStatus "$backup_status" \
    --arg inputPackageStatus "$input_package_validation_status" \
    --arg candidate "$candidate" --arg candidateRevision "$candidate_revision" \
    --arg deployedRelease "$deployed_release" --arg deployedRevision "$deployed_revision" \
    --argjson deployedImagesVerified "$deployed_image_inventory_verified" \
    --argjson backupStorageVersions "$backup_storage_versions" \
    --argjson sourceStorageVersions "$source_storage_versions" \
    --argjson backupStorageMatchesSource "$backup_storage_versions_match_source" \
    --argjson liveStorageWorkloadsReady "$live_storage_workloads_ready" \
    --arg sourcePackageStatus "$source_package_status" \
    --arg successUpgradeStatus "$success_upgrade_status" \
    --arg candidateSmokeOutcome "$candidate_smoke_outcome" \
    --arg migrationOutcome "$migration_outcome" \
    --argjson sampleRelationsVerified "$sample_relations_verified" \
    --arg failureRecoveryStatus "$failure_recovery_status" \
    --arg postBackupId "$post_backup_id" --arg postBackupUploadStatus "$post_backup_upload_status" \
    --arg postBackupRestoreStatus "$post_backup_restore_status" \
    --argjson localRestoreReopens "${local_restore_reopens:-[]}" \
    --arg postBackupVerificationStatus "${post_backup_verification_status:-not-started}" \
    --arg releaseAcceptanceStatus "${release_acceptance_status:-not-started}" \
    --arg localFinalizationStatus "${local_finalization_status:-not-started}" \
    --arg localPublicationEvidence "${local_publication_evidence:-not-used}" \
    --argjson releaseLeaseReleased "${release_lease_released:-false}" \
    --arg currentCluster "$cluster_name" --argjson deletedClusters "$(printf '%s\n' "${deleted_clusters[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))')" \
    --argjson candidateImages "$candidate_images" --argjson candidateMigrations "$candidate_migrations" \
    --argjson actualVersions "$actual_versions" --argjson remoteStatusVerified "$remote_status_independently_verified" \
    --argjson deployedIdentityVerified "$deployed_identity_verified" \
    --argjson cpuCount "$host_cpu_count" --argjson dockerMemoryBytes "$docker_memory_bytes" \
    --argjson diskBefore "$available_disk_bytes_before" --argjson diskAfter "$available_disk_bytes_after" \
    --arg cleanupStatus "$cleanup_status" --argjson privateDataRemoved "$private_data_removed" \
    --argjson inputCopiesRemoved "$input_copies_removed" \
    --argjson retainedWorktrees "$retained_worktrees" \
    --slurpfile phases "$phases_file" \
    '{schemaVersion:1,status:$status,phase:$phase,
      startedAt:$started,finishedAt:$finished,elapsedSeconds:$elapsed,
      failureReason:(if $failure == "" then null else $failure end),
      backup:{backupId:$backupId,capturedAt:$backupCapturedAt,
        sourceRelease:$backupRelease,sourceRevision:$backupRevision,
        archiveSha256:$backupArchiveSha256,operatorProvided:true,
        remoteUploadStatusIndependentlyVerified:$remoteStatusVerified,
        maintenanceOperation:{status:$maintenanceStatus,phase:$maintenancePhase,
          uploadStatus:$backupStatus},
        verifiedUploadStatus:$backupStatus,
        retrievedFromMaintenanceOperation:true,
        packageValidation:$inputPackageStatus,
        rehearsalCaptureStatus:$sourcePackageStatus},
      deployedIdentity:{release:$deployedRelease,revision:$deployedRevision,
        matchesBackupSource:$deployedIdentityVerified,
        imagesMatchSourceArtifact:$deployedImagesVerified},
      storageVersionEvidence:{backup:$backupStorageVersions,
        sourceRequirements:$sourceStorageVersions,
        backupMatchesSourceRequirements:$backupStorageMatchesSource,
        liveStatefulWorkloadsReadyAtSourceRelease:$liveStorageWorkloadsReady,
        liveMarkersDirectlyRead:false},
      candidate:{artifact:$candidate,revision:$candidateRevision,
        images:$candidateImages,migrations:$candidateMigrations,
        migratorImages:[$candidateMigrations[]?.image]},
      successfulUpgrade:{status:$successUpgradeStatus,migrationOutcome:$migrationOutcome,
        smokeVerifierOutcome:$candidateSmokeOutcome,
        representativeRecipeLinkedDataVerified:$sampleRelationsVerified,
        actualStorageVersions:$actualVersions,
        finalization:{backupVerification:$postBackupVerificationStatus,
          acceptance:$releaseAcceptanceStatus,status:$localFinalizationStatus,
          publicationEvidence:$localPublicationEvidence,
          githubPublicationVerified:false,leaseReleased:$releaseLeaseReleased}},
      postReleaseBackup:{backupId:(if $postBackupId == "" then null else $postBackupId end),
        uploadStatus:$postBackupUploadStatus,restoreResult:$postBackupRestoreStatus},
      localRestoreReopens:$localRestoreReopens,
      failureRecovery:{status:$failureRecoveryStatus,
        verification:(if $failureRecoveryStatus == "passed"
          then "guarded complete recovery; internal data/readiness checks; public barrier remained closed"
          else null end),
        injectedFailure:(if $failureRecoveryStatus == "in-progress"
          or $failureRecoveryStatus == "passed"
          then "synthetic missing-job-after-activation-intent; no candidate migration was executed"
          else null end)},
      cleanup:{status:$cleanupStatus,activeCluster:$currentCluster,
        deletedClusters:$deletedClusters,retainedWorktrees:$retainedWorktrees,
        privateDataRemoved:$privateDataRemoved,inputCopiesRemoved:$inputCopiesRemoved},
      capacity:{hostCpuCount:$cpuCount,dockerMemoryBytes:$dockerMemoryBytes,
        availableDiskBytesBefore:$diskBefore,availableDiskBytesAfter:$diskAfter},
      phases:$phases[0]}' > "$result_directory/result.json" \
    && chmod 600 "$result_directory/result.json"
}

# shellcheck disable=SC2329
finish() {
  local status=$?
  trap - EXIT ERR INT TERM
  set +e
  if ((status == 0)); then
    phase=cleanup
    if $cluster_created; then
      if lifecycle "$cluster_driver" false delete "$cluster_values" \
        "DELETE-$cluster-AND-ALL-DATA" > "$work/logs/cluster-delete.log" 2>&1; then
        cluster_created=false
        deleted_clusters+=("$cluster")
      else
        status=1
        rehearsal_status=cleanup-failed
        cleanup_status=cleanup-failed
        failure_reason='owned rehearsal cluster could not be deleted; diagnostics are retained'
      fi
    fi
  fi
  if ((status == 0)); then
    if $source_worktree_created; then
      if git -C "$root" worktree remove --force "$source_worktree" \
        > "$work/logs/source-worktree-remove.log" 2>&1; then
        source_worktree_created=false
      else
        status=1
        rehearsal_status=cleanup-failed
        cleanup_status=cleanup-failed
      fi
    fi
    if $candidate_worktree_created; then
      if git -C "$root" worktree remove --force "$candidate_worktree" \
        > "$work/logs/candidate-worktree-remove.log" 2>&1; then
        candidate_worktree_created=false
      else
        status=1
        rehearsal_status=cleanup-failed
        cleanup_status=cleanup-failed
      fi
    fi
    if ((status != 0)); then
      failure_reason='a rehearsal worktree could not be removed; diagnostics are retained'
    fi
  fi
  if ((status == 0)); then
    phase=cleanup
    cleanup_status=passed
    rehearsal_status=passed
    if remove_input_copies; then
      input_copies_removed=true
    else
      status=1
      rehearsal_status=cleanup-failed
      cleanup_status=cleanup-failed
      failure_reason='private backup input copies could not be removed'
    fi
  fi
  if ((status == 0)); then
    rm -rf -- "$work"
    if [[ ! -e $work && ! -L $work ]]; then
      private_data_removed=true
      phase=complete
    else
      status=1
      rehearsal_status=cleanup-failed
      cleanup_status=cleanup-failed
      failure_reason='private rehearsal data could not be removed'
    fi
  fi
  if ((status != 0)); then
    if [[ $rehearsal_status != cleanup-failed ]]; then
      cleanup_status=preserved-for-investigation
      [[ $rehearsal_status == interrupted ]] || rehearsal_status=failed
    fi
    write_result false || true
  else
    if ! write_result true; then
      status=1
      rehearsal_status=cleanup-failed
      failure_reason='private result.json could not be written'
      cleanup_status=cleanup-failed
      write_result false || true
    fi
  fi
  if ((status == 0)); then
    rm -f -- "$phases_file" || {
      status=1
      rehearsal_status=cleanup-failed
      failure_reason='temporary phase record could not be removed'
      cleanup_status=cleanup-failed
      private_data_removed=false
      write_result false || true
    }
  fi
  if ((status == 0)); then
    printf 'Upgrade rehearsal passed. Private result: %s/result.json\n' "$result_directory"
  else
    printf 'Upgrade rehearsal stopped during %s. Private evidence retained at %s\n' \
      "$phase" "$result_directory" >&2
    if $cluster_created; then
      printf 'Inspect the owned local target: (cd %q && mise run --raw production-k3d status %q)\n' \
        "$cluster_driver" "$cluster_values" >&2
      printf 'After inspection, remove only that target: (cd %q && mise run --raw production-k3d delete %q %q)\n' \
        "$cluster_driver" "$cluster_values" "DELETE-$cluster-AND-ALL-DATA" >&2
    fi
    if $source_worktree_created; then
      printf 'After cluster cleanup, remove retained source worktree: git -C %q worktree remove --force %q\n' \
        "$root" "$source_worktree" >&2
    fi
    if $candidate_worktree_created; then
      printf 'After cluster cleanup, remove retained candidate worktree: git -C %q worktree remove --force %q\n' \
        "$root" "$candidate_worktree" >&2
    fi
    printf 'This private evidence directory may contain production backup data; keep it private and inspect before removal.\n' >&2
    if [[ -e $input_manifest || -e $input_archive ]]; then
      printf 'After review, remove only the supplied private backup copies: rm -f -- %q %q\n' \
        "$input_manifest" "$input_archive" >&2
    fi
    printf 'After review, remove only this run-owned evidence directory: rm -rf -- %q\n' \
      "$result_directory" >&2
  fi
  exit "$status"
}

trap finish EXIT
trap 'failure_reason="command failed at line $LINENO during $phase"; printf "Upgrade rehearsal command failed at line %s during %s\n" "$LINENO" "$phase" >&2' ERR
trap 'rehearsal_status=interrupted; failure_reason="interrupted by SIGINT during $phase"; exit 130' INT
trap 'rehearsal_status=interrupted; failure_reason="interrupted by SIGTERM during $phase"; exit 143' TERM
mkdir -m 700 -- "$work/logs" "$work/packages" "$work/state" \
  "$work/uploader" "$fake_remote" "$fake_bin"
export FAKE_RCLONE_ROOT=$fake_remote
cp "$root/.scripts/tests/fixtures/rclone-local" "$fake_bin/rclone"
chmod 700 "$fake_bin/rclone"
export PATH="$fake_bin:$PATH"

manifest="$work/packages/$(basename "$input_manifest")"
archive="$work/packages/$(basename "$input_archive")"
cp -- "$input_manifest" "$manifest"
cp -- "$input_archive" "$archive"
chmod 600 "$manifest" "$archive"

mark() {
  jq --arg phase "$phase" '. + [$phase]' "$phases_file" > "$phases_file.next"
  mv "$phases_file.next" "$phases_file"
}

run_logged() {
  local log=$1
  shift
  "$@" > "$log" 2>&1 || {
    failure_reason="$phase failed; private diagnostics retained"
    printf 'Upgrade rehearsal failed during %s; private log retained\n' "$phase" >&2
    return 1
  }
}

run_logged_json() {
  local output=$1 diagnostics=$2
  shift 2
  "$@" > "$output" 2> "$diagnostics" || {
    failure_reason="$phase failed; private diagnostics retained"
    printf 'Upgrade rehearsal failed during %s; private diagnostics retained\n' "$phase" >&2
    return 1
  }
}

lifecycle() {
  local checkout=$1 from_git=$2
  shift 2
  if $cluster_created; then
    cluster_check_count=$((cluster_check_count + 1))
    if ! (cd "$root" && mise run --raw production-k3d verify "$cluster_values") \
      > "$work/logs/cluster-ownership-$cluster_check_count.log" 2>&1; then
      die "owned rehearsal cluster identity changed before $*; no further operation was attempted"
    fi
    checkout=$root
    case "$1" in
      restore | maintenance-enter | maintenance-restore | backup-enter | backup-capture) from_git=true ;;
    esac
  fi
  if [[ $from_git == true ]]; then
    (cd "$checkout" && mise run --raw production-k3d --release-sources-from-git "$@")
  else
    (cd "$checkout" && mise run --raw production-k3d "$@")
  fi
}

approve_restore() {
  local values=$1 state=$2 expected_backup=$3 label=$4
  local status_log="$work/logs/$label-restore-status.log"
  local status_diagnostics="$work/logs/$label-restore-status.stderr.log" holder
  run_logged_json "$status_log" "$status_diagnostics" lifecycle "$root" true \
    restore-status "$values" "$state"
  jq -e --arg id "$expected_backup" '
    .savedProgress.status == "awaiting-signoff"
    and .savedProgress.backupId == $id
    and .savedProgress.import.status == "complete"
    and (.savedProgress.readChecks.status == "passed"
      or .savedProgress.readChecks.status == "unavailable")
    and .lease.ownedByRestore
    and .observed.graphql.mode == "maintenance"
    and .observed.graphql.maintenanceQuery == true
    and .observed.publicRoutes.normalRoutesObserved
    and (.writesMayHaveOpened | not)
  ' "$status_log" > /dev/null || die "$label restore status is not safe for operator-approved reopening"
  holder=$(jq -er .holder "$state/restore-state.json")
  run_logged "$work/logs/$label-restore-reopen.log" lifecycle "$root" true restore-reopen \
    "$values" "$state" "OPEN-RESTORE-$expected_backup-$holder"
  jq -e --arg id "$expected_backup" '.backupId == $id
    and .status == "succeeded" and .phase == "operator-reopened"
    and .writesMayHaveOpened == true' "$state/restore-state.json" > /dev/null \
    || die "$label restore did not record explicit reopening"
  verify_reopened_restore "$values" "$state" "$expected_backup" "$label" || return 1
}

prepare_legacy_smoke() {
  local harness=$1 path
  mkdir -m 700 -- "$harness" || return 1
  mkdir -m 700 -- "$harness/.scripts" "$harness/graphql-test" \
    "$harness/graphql-test/fixtures" "$harness/browse-maintenance" || return 1
  for path in .scripts/smoke-production-k3d.sh graphql-test/fixtures/test.jpg browse-maintenance/unavailable.html; do
    git -C "$source_worktree" show "$source_revision:$path" > "$harness/$path" || return 1
  done
  {
    printf '#!/usr/bin/env bash\n'
    printf 'case "${1:-}" in\n'
    printf '  deploy) exec bash %q --release-sources-from-git "$@" ;;\n' "$root/.scripts/production-k3d.sh"
    printf '  verify|status|kubectl) exec bash %q "$@" ;;\n' "$root/.scripts/production-k3d.sh"
    printf '  *) printf "Unsupported legacy smoke driver operation\\n" >&2; exit 1 ;;\n'
    printf 'esac\n'
  } > "$harness/.scripts/production-k3d.sh"
}

verify_reopened_restore() {
  local values=$1 state=$2 expected_backup=$3 label=$4
  local status_log="$work/logs/$label-reopened-status.log"
  local status_diagnostics="$work/logs/$label-reopened-status.stderr.log"
  local smoke_result="$work/$label-reopened-smoke.json"
  local artifact restore_cluster smoke_outcome verifier_outcome verification_kind=bundled-smoke verification_revision=''
  artifact=$(jq -er .artifact "$state/restore-state.json")
  restore_cluster=$(yq -r '.cluster' "$values")
  run_logged_json "$status_log" "$status_diagnostics" lifecycle "$root" true \
    restore-status "$values" "$state"
  jq -e --arg id "$expected_backup" '
    .savedProgress.backupId == $id
    and .savedProgress.status == "succeeded"
    and .savedProgress.phase == "operator-reopened"
    and .savedProgress.import.status == "complete"
    and (.savedProgress.readChecks.status == "passed"
      or .savedProgress.readChecks.status == "unavailable")
    and .savedProgress.writesMayHaveOpened == true
    and .savedStateMatchesCluster
    and (.lease.present | not) and (.lease.ownedByRestore | not)
    and .observed.graphql.mode == "production"
    and .observed.graphql.maintenanceQuery == false
    and .observed.publicRoutes.normalRoutesObserved
    and .writesMayHaveOpened
  ' "$status_log" > /dev/null \
    || die "$label reopen did not durably release its Lease and restore production reads"
  run_logged "$work/logs/$label-reopened-smoke.log" \
    bash -c 'cd "$1" && mise run --raw production-smoke --release-sources-from-git "$2" "$3" "$4" "$5"' \
    _ "$root" "$values" "$artifact" "$owner_token" "$smoke_result" || return 1
  verifier_outcome=$(smoke_result_outcome "$smoke_result" "$artifact") || verifier_outcome=failed
  smoke_outcome=$verifier_outcome
  if [[ $verifier_outcome == unavailable && $label == source && $artifact == "$source_release" ]]; then
    if ! jq -e --arg revision "$source_revision" '
      type == "object" and (.schemaVersion == 1 or .schemaVersion == 2)
      and .revision == $revision and (has("smokeTest") | not)
    ' "$work/source-artifact/release.json" > /dev/null \
      || [[ $(git -C "$source_worktree" rev-parse HEAD) != "$source_revision" ]] \
      || ! git -C "$source_worktree" cat-file -e "$source_revision:.scripts/smoke-production-k3d.sh" \
      || ! git -C "$source_worktree" diff --quiet "$source_revision" \
      || [[ ! -f $source_worktree/.scripts/smoke-production-k3d.sh ]] \
      || [[ $cluster_created != true || $(yq -r '.target' "$values") != local ||
      $(yq -r '.target' "$cluster_values") != local || $restore_cluster != "$cluster" ||
      $cluster != "$(yq -r '.cluster' "$cluster_values")" ]]; then
      failure_reason="$label legacy verifier identity or local target is invalid"
      printf '%s\n' "$failure_reason" >&2
      return 1
    fi
    run_logged "$work/logs/$label-legacy-ownership.log" lifecycle "$root" false verify "$values" \
      || return 1
    local legacy_result="$work/$label-reopened-legacy-smoke.json"
    local legacy_harness="$work/$label-legacy-smoke"
    prepare_legacy_smoke "$legacy_harness" || return 1
    run_logged "$work/logs/$label-reopened-legacy-smoke.log" \
      bash -c 'cd "$1" && mise exec -- bash "$2/.scripts/smoke-production-k3d.sh" "$3" "$4" "$5" "$6"' \
      _ "$root" "$legacy_harness" "$cluster_values" "$source_release" "$owner_token" "$legacy_result" || return 1
    if ! jq -e --arg artifact "$source_release" --arg revision "$source_revision" '
      .success == true and .cleanupSucceeded == true and .phase == "complete"
      and .artifact == $artifact and .revision == $revision
      and (.checks | type == "array" and index("recipe-create-read-update") != null
        and index("search-and-browse") != null)
    ' "$legacy_result" > /dev/null; then
      failure_reason="$label legacy reopen smoke evidence is invalid"
      printf '%s\n' "$failure_reason" >&2
      return 1
    fi
    smoke_outcome=passed
    verification_kind=legacy-source-smoke
    verification_revision=$source_revision
  fi
  if [[ $smoke_outcome != passed ]]; then
    failure_reason="$label reopen smoke checks did not pass"
    printf '%s\n' "$failure_reason" >&2
    return 1
  fi
  local_restore_reopens=$(jq -cn \
    --argjson previous "${local_restore_reopens:-[]}" \
    --arg label "$label" --arg id "$expected_backup" \
    --arg artifact "$artifact" --arg cluster "$restore_cluster" --arg smokeOutcome "$smoke_outcome" \
    --arg verifierOutcome "$verifier_outcome" --arg verificationKind "$verification_kind" \
    --arg verificationRevision "$verification_revision" '
    $previous + [{label:$label,backupId:$id,artifact:$artifact,cluster:$cluster,
      status:$smokeOutcome,verifierOutcome:$verifierOutcome,
      verificationKind:$verificationKind,verificationRevision:(if $verificationRevision == "" then null else $verificationRevision end),
      leaseReleased:true,graphqlProduction:true,
      writeSearchPropagation:$smokeOutcome}]')
}

smoke_result_outcome() {
  jq -er --arg artifact "$2" '
    if .artifact != $artifact then "failed"
    elif .outcome == "unavailable" then "unavailable"
    elif .success == true and .cleanupSucceeded == true
      and (.outcome == null or .outcome == "passed") then "passed"
    else "failed" end
  ' "$1"
}

create_worktree() {
  local revision=$1 destination=$2 label=$3
  git -C "$root" worktree add --detach "$destination" "$revision" \
    > "$work/logs/$label-worktree.log" 2>&1
  if [[ $label == source ]]; then
    source_worktree_created=true
  else
    candidate_worktree_created=true
  fi
  run_logged "$work/logs/$label-mise-install.log" \
    bash -c 'cd "$1" && mise install' _ "$destination"
  [[ -z $(git -C "$destination" status --porcelain --untracked-files=all) ]] \
    || die "$label release worktree is not clean after pinned-tool installation"
}

validate_release_inventory() {
  local checkout=$1 release_file=$2 revision=$3 schema_version=$4 label=$5
  case "$schema_version" in
    1)
      run_logged "$work/logs/$label-release-validation.log" \
        bash -c 'cd "$1" && sh .scripts/validate-production-release.sh "$2" "$3"' \
        _ "$checkout" "$release_file" "$revision"
      ;;
    2 | 3)
      run_logged "$work/logs/$label-release-validation.log" \
        bash -c 'cd "$1" && sh .scripts/validate-production-release.sh "$2" "$3" "$1"' \
        _ "$checkout" "$release_file" "$revision"
      ;;
    *)
      die "$label release inventory uses unsupported schema version $schema_version"
      ;;
  esac
}

candidate_release_schema() {
  jq -er --arg revision "$2" '
    select((.schemaVersion == 2 or .schemaVersion == 3)
      and .revision == $revision and (.migrations | type == "array"))
    | .schemaVersion
  ' "$1"
}

source_release_schema() {
  jq -er '.schemaVersion | select(. == 1 or . == 2 or . == 3)' "$1"
}

backup_storage_versions_from_manifest() {
  local manifest=$1
  jq -c '
    [.snapshotManifest.inventory[] as $pvc | $pvc.files[]
      | select(.path == "storage-version")
      | {service:$pvc.service,version:.storageVersion}] | sort_by(.service)
  ' "$manifest"
}

source_storage_versions_from_projects() {
  local projects=$1
  # TODO remove storageVersion.value compatibility after historical release metadata is retired.
  jq -sc '
    [.[] | select(.storageVersion != null)
      | {service:.name,
         version:(if (.storageVersion | type) == "object"
           then .storageVersion.value else .storageVersion end)}]
    | sort_by(.service)
  ' "$projects"
}

deployed_release_images_match_inventory() {
  local deployments=$1 release_file=$2
  jq -e --slurpfile release "$release_file" '
    . as $actual |
    all($release[0].images | to_entries[];
      . as $expected |
      [$actual.items[] | select(.metadata.name == $expected.key)
        | .spec.template.spec.containers[] | select(.name == $expected.key) | .image]
      == [$expected.value])
  ' "$deployments" > /dev/null
}

workload_image_inventory_matches_rendered() {
  local deployments=$1 rendered=$2 expected="$work/rendered-deployment-images.json"
  local actual="$work/live-deployment-images.json"
  yq -o=json eval-all '[select(.kind == "Deployment")]' "$rendered" \
    | jq 'map({
      name:.metadata.name,
      containers:([.spec.template.spec.containers[]? | {name,image}] | sort_by(.name)),
      initContainers:([.spec.template.spec.initContainers[]? | {name,image}] | sort_by(.name))
    }) | sort_by(.name)' > "$expected" || return 1
  jq '
    [.items[] | {
      name: .metadata.name,
      containers:([.spec.template.spec.containers[]? | {name, image}] | sort_by(.name)),
      initContainers:([.spec.template.spec.initContainers[]? | {name, image}] | sort_by(.name))
    }] | sort_by(.name)
  ' "$deployments" > "$actual" || return 1
  jq -e --slurpfile expected "$expected" '. == $expected[0]' "$actual" > /dev/null
}

graphql_at() {
  local values=$1 query=$2 variables=${3:-'{}'} origin status
  local retry=()
  graphql_http_status=''
  [[ $query != query* ]] || retry=(--retry 5 --retry-delay 2 --retry-max-time 30 --retry-connrefused)
  origin=$(yq -r '.origin' "$values")
  jq -n --arg query "$query" --argjson variables "$variables" \
    '{query:$query,variables:$variables}' > "$request"
  status=$(curl --silent --show-error --connect-timeout 5 --max-time 30 \
    "${retry[@]}" --config "$curl_config" --header 'Content-Type: application/json' \
    --data-binary "@$request" --output "$response" --write-out '%{http_code}' "$origin/graphql") || return 1
  graphql_http_status=$status
  [[ $status == 200 ]] && jq -e '(.errors // [] | length) == 0 and .data != null' \
    "$response" > /dev/null
}

recipe_sample_query() {
  local values=$1 category
  if graphql_at "$values" 'query { __typename tags @skip(if: true) { category } }'; then
    category='category'
  elif [[ $graphql_http_status == 200 ]] && jq -e '
    .data == null and (.errors | length == 1) and
    .errors[0].message == "Field \"category\" of type \"TagCategory\" must have a selection of subfields"
  ' "$response" > /dev/null; then
    category='category { id }'
  else
    return 1
  fi
  printf 'query($id: ID!) { recipe(id: $id) { id name method image { url thumbUrl } inspirations { url } rating { average count } tags { id %s name } } }' "$category"
}

normalize_sample() {
  jq -Sc '.data.recipe | .tags |= map(.category |=
    if type == "string" then ascii_downcase | gsub("_"; "-") else .id end)' "$response"
}

take_sample() {
  local values=$1 deadline candidate_id found_sample=false recipe_ids="$work/recipe-ids.txt"
  local search='query($options: JSON!) { searchRecipes(options: $options) { recipes { id } found } }'
  local recipe
  local variables
  recipe=$(recipe_sample_query "$values") || die 'could not determine tag category schema'
  variables=$(jq -nc '{options:{q:"*",query_by:"name",per_page:100}}')
  deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    if graphql_at "$values" "$search" "$variables" \
      && jq -e '(.data.searchRecipes.recipes | length) > 0' "$response" > /dev/null; then
      break
    fi
    sleep 2
  done
  jq -e '(.data.searchRecipes.recipes | length) > 0' "$response" > /dev/null \
    || die 'restored production backup contains no recipe for read-only compatibility verification'
  jq -r '.data.searchRecipes.recipes[].id' "$response" > "$recipe_ids"
  while IFS= read -r candidate_id; do
    graphql_at "$values" "$recipe" "$(jq -nc --arg id "$candidate_id" '{id:$id}')" \
      || die "could not read restored recipe $candidate_id"
    jq -e --arg id "$candidate_id" '
      .data.recipe.id == $id
      and (.data.recipe.image.url | type == "string" and length > 0)
      and (.data.recipe.image.thumbUrl | type == "string" and length > 0)
      and (.data.recipe.rating.average | type == "number")
      and (.data.recipe.rating.count | type == "number" and . > 0)
      and (.data.recipe.inspirations | type == "array" and length > 0
        and all(.[]; .url | type == "string" and length > 0))
      and (.data.recipe.tags | type == "array" and length > 0
        and all(.[]; (.id | type == "string" and length > 0)
          and (.category | if type == "string" then length > 0 else .id | type == "string" and length > 0 end)
          and (.name | type == "string" and length > 0)))
    ' "$response" > /dev/null || continue
    sample_id=$candidate_id
    found_sample=true
    break
  done < "$recipe_ids"
  $found_sample || die 'no restored recipe has populated image, rating, inspiration and tag relations for compatibility verification'
  normalize_sample > "$source_sample_file"
}

verify_sample() {
  local values=$1 label=$2 recipe
  recipe=$(recipe_sample_query "$values") || die "$label could not determine tag category schema"
  sample_id=$(jq -er .id "$source_sample_file")
  graphql_at "$values" "$recipe" "$(jq -nc --arg id "$sample_id" '{id:$id}')" \
    || die "$label could not read the representative restored recipe"
  jq -e --arg id "$sample_id" '.data.recipe.id == $id' "$response" > /dev/null \
    || die "$label lost the representative restored recipe"
  normalize_sample > "$work/$label-sample.json"
  cmp -s "$source_sample_file" "$work/$label-sample.json" \
    || die "$label changed the representative recipe across the release"
  sample_relations_verified=true
}

write_values() {
  local cluster_name=$1 port=$2 output=$3
  rehearsal_write_values "$root" "$cluster_name" "$port" "$((port + 10000))" \
    "$accounts_file" "$output" "$deployment_values"
}

write_cluster_values() {
  local operational_values=$1 output=$2
  REHEARSAL_ID="$run_id" yq '.rehearsalId = strenv(REHEARSAL_ID)' \
    "$operational_values" > "$output"
  chmod 600 "$output"
}

rehearsal_cluster_name() {
  local rehearsal_id=$1 suffix=$2
  printf 'recipe-db-rehearsal-%s-%s' "${rehearsal_id:0:10}" "$suffix"
}

wait_for_rehearsal_traefik() {
  local values=$1 timeout deadline remaining resource resource_log
  timeout=$(yq -r '.timeoutSeconds' "$values")
  [[ $timeout =~ ^[1-9][0-9]*$ && $timeout -le 3600 ]] \
    || die 'local Traefik readiness timeout is invalid or exceeds the supported bound'
  deadline=$((SECONDS + timeout))

  for resource in service/traefik deployment/traefik; do
    remaining=$((deadline - SECONDS))
    ((remaining > 0)) || die 'timed out waiting for K3s Traefik before restore'
    resource_log=${resource//\//-}
    run_logged "$work/logs/traefik-$resource_log-create.log" \
      lifecycle "$root" false kubectl "$values" --namespace kube-system \
      wait --for=create "$resource" "--timeout=${remaining}s" \
      || die "K3s Traefik resource $resource did not become available before restore"
  done

  remaining=$((deadline - SECONDS))
  ((remaining > 0)) || die 'timed out waiting for K3s Traefik before restore'
  run_logged "$work/logs/traefik-deployment-rollout.log" \
    lifecycle "$root" false kubectl "$values" --namespace kube-system \
    rollout status deployment/traefik "--timeout=${remaining}s" \
    || die 'K3s Traefik did not become ready before restore'
}

new_cluster() {
  local suffix=$1 values=$2 expected_cluster
  cluster=$(rehearsal_cluster_name "$run_id" "$suffix")
  expected_cluster=$cluster
  cluster_driver=$root
  cluster_values=$values
  if ! run_logged "$work/logs/$suffix-create.log" lifecycle "$root" false create-new "$values"; then
    if grep -Fq 'fresh rehearsal creation refuses a pre-existing cluster' "$work/logs/$suffix-create.log"; then
      cluster=''
    elif lifecycle "$root" false verify "$values" \
      > "$work/logs/$suffix-create-ownership-check.log" 2>&1; then
      cluster_created=true
    else
      cluster=''
      printf 'No cleanup attempted for unverified cluster %s; inspect its identity before any removal.\n' \
        "$expected_cluster" >&2
    fi
    die "could not create isolated rehearsal cluster $expected_cluster"
  fi
  cluster_created=true
  wait_for_rehearsal_traefik "$values"
}

prepare_fake_upload() {
  local label=$1 source_snapshot=$2 source_values=$3 deployment_id capture
  [[ $source_snapshot == "$work/uploader/$label/maintenance" ]] \
    || die "$label rehearsal snapshot does not match the retained uploader operation"
  deployment_id="issue-251-$run_id-$label"
  capture="$work/$label-capture-existing-snapshot"
  {
    printf '#!/bin/bash\nset -eu\n'
    printf 'export PATH=%q HOME=%q\n' "$PATH" "$HOME"
    for variable in DOCKER_HOST DOCKER_CONTEXT DOCKER_CONFIG DOCKER_TLS DOCKER_TLS_VERIFY \
      DOCKER_CERT_PATH DOCKER_API_VERSION XDG_CONFIG_HOME XDG_RUNTIME_DIR SSH_AUTH_SOCK; do
      if [[ ${!variable+x} ]]; then
        printf 'export %s=%q\n' "$variable" "${!variable}"
      fi
    done
    printf '[[ $# == 2 && $1 == maintenance-restore ]] || exit 2\ncd %q\nexec %q exec -- bash %q --release-sources-from-git maintenance-restore %q "$2"\n' \
      "$root" "$(command -v mise)" "$root/.scripts/production-k3d.sh" "$source_values"
  } > "$capture"
  chmod 700 "$capture"
  printf '{}\n' > "$work/$label-rclone.conf"
  jq -n --arg config "$work/$label-rclone.conf" --arg state "$work/uploader/$label" \
    --arg staging "$work/uploader/staging-$label" --arg capture "$capture" \
    --arg deployment "$deployment_id" '{
      deploymentId:$deployment,remote:"fake-e2e:recipe-db-backups",
      rcloneConfig:$config,stateDirectory:$state,stagingDirectory:$staging,
      captureCommand:$capture,captureTimeoutSeconds:600,maxStagingBytes:8589934592
    }' > "$work/$label-backup-config.json"
  chmod 600 "$work/$label-backup-config.json"
  mkdir -p -- "$work/uploader/$label" "$work/uploader/staging-$label"
  run_logged "$work/logs/$label-upload.log" \
    python3 "$upload" nightly --config "$work/$label-backup-config.json"
  jq -e '.status == "verified-upload"' "$work/uploader/$label/status.json" > /dev/null \
    || die "$label rehearsal snapshot was not verified by the fake remote"
  local package_id archive_name manifest_name
  package_id=$(jq -er .backupId "$work/uploader/$label/baseline.json")
  archive_name=$(jq -er .archive "$work/uploader/$label/baseline.json")
  manifest_name=$(jq -er .manifest "$work/uploader/$label/baseline.json")
  mkdir -m 700 -- "$work/packages/$label"
  cp -- "$fake_remote/recipe-db-backups/$deployment_id/$archive_name" "$work/packages/$label/$archive_name"
  cp -- "$fake_remote/recipe-db-backups/$deployment_id/$manifest_name" "$work/packages/$label/$manifest_name"
  local package_archive="$work/packages/$label/$archive_name"
  local package_manifest="$work/packages/$label/$manifest_name"
  jq -e --arg release "$source_release" --arg revision "$source_revision" \
    '.source.artifact == $release and .source.revision == $revision' \
    "$package_manifest" > /dev/null || die "$label rehearsal package does not match the old release"
  local projects="$work/$label-projects.jsonl"
  application_project_metadata_to_jsonl "$source_worktree" "$projects"
  python3 "$validator" "$package_manifest" "$package_archive" \
    "$work/$label-validated-package" "$projects" "$package_id" \
    > "$work/$label-validated-package.json" 2> "$work/logs/$label-package-validation.log"
}

run_migration_sequence() {
  local values=$1 state=$2 timeout migration_timeout deadline iteration execution_status
  timeout=$(yq -r '.timeoutSeconds' "$values")
  [[ $timeout =~ ^[1-9][0-9]*$ && $timeout -le 3600 ]] \
    || die 'local release timeout is invalid or exceeds the supported bound'
  migration_timeout=$(jq '[.migrations[].timeoutSeconds] | add // 0' "$work/candidate-artifact/release.json")
  deadline=$((SECONDS + migration_timeout + timeout * 3))
  iteration=0
  while ((SECONDS < deadline)); do
    iteration=$((iteration + 1))
    run_logged "$work/logs/migration-next-$iteration.log" lifecycle "$candidate_worktree" true \
      release-migration-next "$values" "$state" "$candidate"
    if jq -e '.migrationResult.outcome == "migration-succeeded"
      or .migrationResult.outcome == "no-migration-required"' "$state/backup-state.json" > /dev/null; then
      return 0
    fi
    execution_status=$(jq -er '.migrationExecution.status' "$state/backup-state.json")
    [[ $execution_status != failed && $execution_status != uncertain ]] \
      || die "candidate migration entered the guarded $execution_status state"
    run_logged "$work/logs/migration-status-$iteration.log" lifecycle "$candidate_worktree" true \
      release-migration-status "$values" "$state" "$candidate"
    sleep 10
  done
  die 'sequential candidate migration exceeded its manifest-derived bounded wait; inspect retained state'
}

successful_migration_outcome_is_valid() {
  local state=$1 expected_candidate=$2
  jq -e --arg candidate "$expected_candidate" '
    .migrationResult.artifact == $candidate
    and (.migrationResult.outcome == "no-migration-required"
      or .migrationResult.outcome == "migration-succeeded")
    and (.migrationExecution.versions | type == "array" and length > 0)
    and all(.migrationExecution.versions[];
      .currentVersion == .requiredVersion)
  ' "$state" > /dev/null
}

complete_recovery_state_is_verified() {
  local state=$1 expected_candidate=$2 expected_backup_id=$3
  jq -e --arg candidate "$expected_candidate" --arg backupId "$expected_backup_id" '
    .status == "recovered" and .phase == "migration-recovered"
    and .migrationRecovery.status == "verified"
    and .migrationRecovery.candidateAborted == true
    and .migrationRecovery.abortedCandidate == $candidate
    and .backupVerification.backupId == $backupId
  ' "$state" > /dev/null
}

delete_scenario_cluster() {
  local label=$1
  phase="$label-delete-rehearsal-cluster"
  if ! lifecycle "$cluster_driver" false delete "$cluster_values" "DELETE-$cluster-AND-ALL-DATA" \
    > "$work/logs/$label-cluster-delete.log" 2>&1; then
    cleanup_status=cleanup-failed
    rehearsal_status=cleanup-failed
    failure_reason="could not delete owned rehearsal cluster $cluster"
    printf 'Upgrade rehearsal: %s\n' "$failure_reason" >&2
    return 1
  fi
  cluster_created=false
  deleted_clusters+=("$cluster")
  cluster=''
  mark
}

capture_post_release_backup() {
  local label=$1 candidate_values=$2 state=$3 package_id=$4
  local package_manifest package_archive variable capture="$work/post-release-capture-command"
  local reference="$work/post-release-reference" config="$work/$label-backup-config.json"
  local website_notes website_confirmation
  phase=post-release-backup-capture
  if [[ $candidate_smoke_outcome == unavailable ]]; then
    website_notes='Read-write verifier unavailable; website behavior was not verified'
    website_confirmation="WEBSITE-$package_id-unavailable"
  else
    website_notes='Local rehearsal smoke checks passed'
    website_confirmation="WEBSITE-$package_id-passed"
  fi
  run_logged "$work/logs/post-release-website-result.log" lifecycle "$candidate_worktree" true \
    release-website-result "$candidate_values" "$state" "$candidate" "$candidate_smoke_outcome" \
    "$website_notes" "$website_confirmation"
  if [[ $candidate_smoke_outcome == unavailable ]]; then
    printf 'Upgrade rehearsal: website behavior was not verified; explicit partial-failure disposition is required\n' >&2
    return 1
  fi
  printf '%s\n' "$candidate" > "$reference"
  jq --arg artifact "$candidate" --arg revision "$candidate_revision" \
    '.backupAlignment={artifact:$artifact,revision:$revision}' \
    "$state/backup-state.json" > "$state/backup-state.next"
  mv "$state/backup-state.next" "$state/backup-state.json"
  {
    printf '#!/bin/bash\nset -Eeuo pipefail\n'
    printf 'export PATH=%q HOME=%q\n' "$PATH" "$HOME"
    for variable in DOCKER_HOST DOCKER_CONTEXT DOCKER_CONFIG DOCKER_TLS DOCKER_TLS_VERIFY \
      DOCKER_CERT_PATH DOCKER_API_VERSION XDG_CONFIG_HOME XDG_RUNTIME_DIR SSH_AUTH_SOCK; do
      if [[ ${!variable+x} ]]; then
        printf 'export %s=%q\n' "$variable" "${!variable}"
      fi
    done
    printf '[[ $# == 3 && $1 == release-capture && $2 == %q && $3 == %q ]]\n' "$state" "$candidate"
    printf 'cd %q\n' "$root"
    printf 'mise run --raw production-k3d verify %q > %q 2>&1\n' \
      "$cluster_values" "$work/logs/post-release-cluster-ownership.log"
    printf 'exec mise run --raw production-k3d --release-sources-from-git release-backup-capture %q "$2" "$3" > %q 2>&1\n' \
      "$candidate_values" "$work/logs/post-release-capture.log"
  } > "$capture"
  chmod 700 "$capture"
  jq --arg capture "$capture" '.captureCommand=$capture | .captureTimeoutSeconds=5400' \
    "$config" > "$config.next"
  chmod 600 "$config.next"
  mv "$config.next" "$config"
  post_backup_upload_status=failed
  if ! run_logged "$work/logs/post-release-upload.log" python3 -c '
import importlib.util
import pathlib
import sys

spec = importlib.util.spec_from_file_location("backup_upload", sys.argv[1])
uploader = importlib.util.module_from_spec(spec)
spec.loader.exec_module(uploader)
uploader.RELEASE_REFERENCE_PATH = pathlib.Path(sys.argv[2])
sys.argv = [sys.argv[1], "nightly", "--config", sys.argv[3]]
sys.exit(uploader.main())
' "$upload" "$reference" "$config"; then
    post_backup_id=$(jq -r '.postReleaseBackup.backupId // ""' "$state/backup-state.json") || true
    if [[ -f $work/uploader/$label/status.json ]]; then
      post_backup_upload_status=$(jq -r --arg id "$post_backup_id" '
        if $id != "" and .backupId == $id then .status // "failed" else "failed" end
      ' "$work/uploader/$label/status.json") || true
    fi
    return 1
  fi
  post_backup_id=$(jq -er '.postReleaseBackup.backupId |
    select(type == "string" and test("^backup-[0-9]+-[0-9]+$"))' "$state/backup-state.json") \
    || die 'post-release capture did not record a valid backup ID'
  mark
  phase=post-release-backup-upload
  post_backup_upload_status=$(jq -er '.status' "$work/uploader/$label/status.json")
  jq -e --arg id "$post_backup_id" \
    '.status == "verified-upload" and .backupId == $id' "$work/uploader/$label/status.json" > /dev/null \
    || die 'post-release backup was not verified-upload for the captured backup ID'
  jq -e --arg id "$post_backup_id" \
    '.backupId == $id' "$work/uploader/$label/baseline.json" > /dev/null \
    || die 'post-release upload baseline does not identify the captured backup'
  package_manifest=$(jq -er .manifest "$work/uploader/$label/baseline.json")
  package_archive=$(jq -er .archive "$work/uploader/$label/baseline.json")
  package_manifest="$fake_remote/recipe-db-backups/issue-251-$run_id-$label/$package_manifest"
  package_archive="$fake_remote/recipe-db-backups/issue-251-$run_id-$label/$package_archive"
  mark
  phase=post-release-backup-validation
  jq -e --arg release "$candidate" --arg revision "$candidate_revision" \
    '.source.artifact == $release and .source.revision == $revision' "$package_manifest" > /dev/null \
    || die 'post-release package does not identify the candidate release'
  jq -e --argjson actual "$actual_versions" --argjson backup "$(backup_storage_versions_from_manifest "$package_manifest")" '
    ($actual | length) > 0
    and ([ $actual[] | {service,version:.currentVersion} ] | sort_by(.service)) == $backup
  ' > /dev/null <<< '{}' || die 'post-release package storage versions do not match the migrated candidate'
  application_project_metadata_to_jsonl "$candidate_worktree" "$work/post-release-projects.jsonl"
  run_logged "$work/logs/post-release-package-validation.log" python3 "$validator" \
    "$package_manifest" "$package_archive" "$work/post-release-validated-package" \
    "$work/post-release-projects.jsonl" "$post_backup_id"
  mark
}

install_synthetic_github_api() {
  local candidate=$1 tag=$2 real_curl artifact_link
  real_curl=$(command -v curl)
  [[ $real_curl != "$fake_bin/curl" ]] || die "could not resolve the real curl executable"
  artifact_link="https://ghcr.io/v2/dhhyi/recipe-db-releases/manifests/${candidate##*@}"
  jq -n --arg tag "$tag" --arg revision "$candidate_revision" \
    --arg candidate "$candidate" --arg artifactLink "$artifact_link" '
    {tag_name:$tag,target_commitish:$revision,draft:false,prerelease:false,
      published_at:"2026-01-01T00:00:00Z",
      html_url:("https://github.com/dhhyi/recipe-db/releases/tag/" + $tag),
      body:("Synthetic local rehearsal publication for " + $candidate + " " + $artifactLink)}
  ' > "$work/synthetic-github-release.json"
  jq -s '.' "$work/synthetic-github-release.json" > "$work/synthetic-github-releases.json"
  export REHEARSAL_REAL_CURL="$real_curl"
  export REHEARSAL_GITHUB_RELEASE="$work/synthetic-github-release.json"
  export REHEARSAL_GITHUB_RELEASES="$work/synthetic-github-releases.json"
  export REHEARSAL_GITHUB_API_LOG="$work/synthetic-github-api.log"
  : > "$REHEARSAL_GITHUB_API_LOG"
  cat > "$fake_bin/curl" << 'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
url=${*: -1}
printf '%s\n' "$url" >> "$REHEARSAL_GITHUB_API_LOG"
case "$url" in
  https://api.github.com/repos/dhhyi/recipe-db/releases/tags/v1)
    cat "$REHEARSAL_GITHUB_RELEASE"
    ;;
  'https://api.github.com/repos/dhhyi/recipe-db/releases?per_page=100&page=1')
    cat "$REHEARSAL_GITHUB_RELEASES"
    ;;
  https://api.github.com/*)
    printf 'unexpected external GitHub API request denied by local rehearsal\n' >&2
    exit 1
    ;;
  *)
    exec "$REHEARSAL_REAL_CURL" "$@"
    ;;
esac
SH
  chmod 700 "$fake_bin/curl"
}

finalize_successful_upgrade() {
  local values=$1 state=$2 package_id=$3 tag=v1
  local_finalization_status=failed
  phase=successful-upgrade-backup-verification
  run_logged "$work/logs/success-backup-verify.log" lifecycle "$candidate_worktree" true \
    release-backup-verify "$values" "$state" "$candidate" verified-upload \
    "UPLOADED-$post_backup_id-verified-upload" || return 1
  post_backup_verification_status=passed
  phase=successful-upgrade-release-acceptance
  run_logged "$work/logs/success-release-accept.log" lifecycle "$candidate_worktree" true \
    release-accept "$values" "$state" "$candidate" "ACCEPT-$package_id" || return 1
  release_acceptance_status=passed
  phase=successful-upgrade-local-publication-evidence
  local_publication_evidence=synthetic-local-github-api
  install_synthetic_github_api "$candidate" "$tag" || return 1
  phase=successful-upgrade-release-finalization
  run_logged "$work/logs/success-release-finalize.log" lifecycle "$candidate_worktree" true \
    release-finalize "$values" "$state" "$candidate" "$tag" \
    "PUBLISHED-$package_id-$tag" || return 1
  jq -Rn --arg tag "$tag" '[inputs]' "$REHEARSAL_GITHUB_API_LOG" \
    | jq -e --arg tag "$tag" '
    length == 2
    and .[0] == ("https://api.github.com/repos/dhhyi/recipe-db/releases/tags/" + $tag)
    and .[1] == "https://api.github.com/repos/dhhyi/recipe-db/releases?per_page=100&page=1"
  ' > /dev/null \
    || die "release finalization did not use only the synthetic local publication API"
  [[ ! -e $state/backup-state.json && ! -e $state ]] \
    || die "release finalization did not remove the accepted local operation state"
  run_logged_json "$work/logs/success-finalized-lease.log" \
    "$work/logs/success-finalized-lease.stderr.log" \
    lifecycle "$root" false lock-status "$values" || return 1
  [[ ! -s $work/logs/success-finalized-lease.log ]] \
    || die "release finalization left the local operation Lease"
  release_lease_released=true
  local_finalization_status=passed
}

run_scenario() {
  local label=$1 source_values=$2 candidate_values=$3
  local state package_id
  local package_manifest package_archive migration_digest migration_image job lease transition
  mkdir -p -- "$work/uploader/$label"
  state="$work/uploader/$label/maintenance"
  take_sample "$source_values"

  phase="$label-capture-maintenance-snapshot"
  run_logged "$work/logs/$label-maintenance-enter.log" lifecycle "$source_worktree" false \
    maintenance-enter "$source_values" "$source_release" "$state"
  run_logged "$work/logs/$label-maintenance-capture.log" lifecycle "$source_worktree" false \
    backup-capture "$source_values" "$state"
  [[ -s $state/manifest.json ]] || die "$label maintenance snapshot has no complete manifest"
  prepare_fake_upload "$label" "$state" "$source_values"
  source_package_status=$(jq -r '.status' "$work/uploader/$label/status.json")
  mark

  phase="$label-stage-candidate"
  package_id=$(jq -er .backupId "$work/uploader/$label/baseline.json")
  run_logged "$work/logs/$label-stage.log" lifecycle "$candidate_worktree" true \
    release-stage "$candidate_values" "$state" "$candidate" verified-upload \
    "VERIFIED-$package_id-verified-upload"
  jq -e --arg candidate "$candidate" \
    '.status == "candidate-staged" and .phase == "candidate-staged"
      and .candidate.artifact == $candidate' "$state/backup-state.json" > /dev/null \
    || die "$label candidate staging state does not match the immutable candidate"
  lifecycle "$candidate_worktree" false kubectl "$candidate_values" get deployments -o json \
    > "$work/$label-staged-deployments.json"
  jq -e 'all(.items[]; (.spec.replicas // 0) == 0 and (.status.replicas // 0) == 0)' \
    "$work/$label-staged-deployments.json" > /dev/null \
    || die "$label candidate staging left a workload running"
  mark

  if [[ $label == successful-upgrade ]]; then
    phase=successful-upgrade-sequential-migration
    run_logged "$work/logs/success-migration-plan.log" lifecycle "$candidate_worktree" true \
      release-migration-plan "$candidate_values" "$state" "$candidate"
    run_migration_sequence "$candidate_values" "$state"
    successful_migration_outcome_is_valid "$state/backup-state.json" "$candidate" \
      || die 'candidate migration outcome was not explicitly verified against actual storage markers'
    migration_outcome=$(jq -er '.migrationResult.outcome' "$state/backup-state.json")
    actual_versions=$(jq -c '.migrationExecution.versions' "$state/backup-state.json")
    mark
    phase=successful-upgrade-start-and-read-only-check
    run_logged "$work/logs/success-start.log" lifecycle "$candidate_worktree" true \
      release-start "$candidate_values" "$state" "$candidate"
    jq -e '.status == "release-ready" and .phase == "ready"' "$state/backup-state.json" \
      > /dev/null || die 'candidate did not reach guarded release-ready state'
    verify_sample "$candidate_values" successful-upgrade-read-only || return 1
    run_logged "$work/logs/success-read-only-result.log" lifecycle "$candidate_worktree" true \
      release-readonly-result "$candidate_values" "$state" "$candidate" passed \
      'Representative restored recipe and linked data match the source.' "READONLY-$package_id-passed"
    phase=successful-upgrade-reopen-local-route
    run_logged "$work/logs/success-reopen.log" lifecycle "$candidate_worktree" true \
      release-reopen "$candidate_values" "$state" "$candidate" "OPEN-$package_id"
    verify_sample "$candidate_values" successful-upgrade
    if ! run_logged "$work/logs/success-smoke.log" \
      bash -c 'cd "$1" && mise run --raw production-smoke "$2" "$3" "$4" "$5" --release-state "$6"' \
      _ "$root" "$candidate_values" "$candidate" "$owner_token" \
      "$work/success-smoke-result.json" "$state"; then
      return 1
    fi
    candidate_smoke_outcome=$(smoke_result_outcome "$work/success-smoke-result.json" "$candidate") \
      || candidate_smoke_outcome=failed
    if [[ $candidate_smoke_outcome == failed ]]; then
      printf 'local candidate route and production smoke checks did not pass\n' >&2
      return 1
    fi
    verify_sample "$candidate_values" successful-upgrade-after-smoke
    jq -e '(.migrationResult.outcome == "no-migration-required"
      or .migrationResult.outcome == "migration-succeeded")
      and .status == "access-open" and .phase == "operator-reopened"' \
      "$state/backup-state.json" > /dev/null \
      || die 'successful local route checks changed the recorded release outcome'
    success_upgrade_status=passed
    mark
    capture_post_release_backup "$label" "$candidate_values" "$state" "$package_id"
    finalize_successful_upgrade "$candidate_values" "$state" "$package_id" || return 1
  else
    phase=injected-uncertain-migration-and-complete-recovery
    run_logged "$work/logs/failure-migration-plan.log" lifecycle "$candidate_worktree" true \
      release-migration-plan "$candidate_values" "$state" "$candidate"
    if ((candidate_migration_count > 0)); then
      migration_image=$(jq -er '.migrations[0].image' "$work/candidate-artifact/release.json")
      migration_digest=${migration_image##*@sha256:}
      job="migration-${candidate_revision:0:12}-${migration_digest:24:40}"
      transition=$(jq -c --arg job "$job" '.migrations[0] + {job:$job}' \
        "$work/candidate-artifact/release.json")
    else
      migration_digest=$(printf '%064d' 0 | tr 0 a)
      migration_image="ghcr.io/dhhyi/recipe-db-migrations@sha256:$migration_digest"
      job="migration-${candidate_revision:0:12}-${migration_digest:24:40}"
      transition=$(jq -nc --arg image "$migration_image" --arg job "$job" \
        '{service:"recipes",fromVersion:1,toVersion:2,timeoutSeconds:1,image:$image,job:$job}')
    fi
    jq --arg candidate "$candidate" --arg revision "$candidate_revision" \
      --argjson transition "$transition" \
      --arg plannedAt "$(date -u +%FT%TZ)" \
      '
      .migrationExecution={candidate:$candidate,revision:$revision,plannedAt:$plannedAt,
        versions:[],currentIndex:0,status:"activation-intent",
        transitions:[$transition + {status:"activation-intent"}]}
    ' "$state/backup-state.json" > "$state/backup-state.next"
    mv "$state/backup-state.next" "$state/backup-state.json"
    lease="$work/$label-deploy-lease.json"
    lifecycle "$candidate_worktree" false kubectl "$candidate_values" \
      --namespace kube-system get lease recipe-db-deploy -o json > "$lease"
    jq -e --arg holder "$package_id" --arg source "$source_release" '
      .spec.holderIdentity == $holder
      and .metadata.annotations["recipe-db/release"] == $source
      and .metadata.annotations["recipe-db/phase"] == "candidate-staged"
    ' "$lease" > /dev/null || die 'failure injection found an unexpected operation Lease'
    if ((candidate_migration_count > 0)); then
      lifecycle "$candidate_worktree" false kubectl "$candidate_values" get job "$job" -o json \
        > "$work/$label-migration-job.json"
      jq -e --arg image "$migration_image" --arg revision "$candidate_revision" '
        .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
        and .metadata.labels["recipe-db/revision"] == $revision
        and .metadata.labels["recipe-db/migration"] == "staged"
        and .spec.suspend == true and (.status.active // 0) == 0
        and .spec.template.spec.containers[0].image == $image
      ' "$work/$label-migration-job.json" > /dev/null \
        || die 'failure injection refused a non-suspended or mismatched candidate Job'
      lifecycle "$candidate_worktree" false kubectl "$candidate_values" \
        delete job "$job" --wait=true --timeout=60s \
        > "$work/logs/$label-migration-job-delete.log" 2>&1
    fi
    jq '.metadata.annotations["recipe-db/phase"]="migration-activation-intent"' \
      "$lease" > "$lease.next"
    mv "$lease.next" "$lease"
    lifecycle "$candidate_worktree" false kubectl "$candidate_values" \
      --namespace kube-system replace -f "$lease" > "$work/logs/$label-lease-update.log" 2>&1
    if lifecycle "$candidate_worktree" true release-migration-next \
      "$candidate_values" "$state" "$candidate" \
      > "$work/logs/failure-migration-next.log" 2>&1; then
      die 'injected missing migration Job was not recorded as uncertain'
    fi
    jq -e '.status == "recovery-required" and .phase == "migration-uncertain"
      and .migrationExecution.status == "uncertain"' "$state/backup-state.json" \
      > /dev/null || die 'missing migration Job did not reach the guarded uncertain state'
    lifecycle "$candidate_worktree" false kubectl "$candidate_values" \
      --namespace kube-system get lease recipe-db-deploy -o json > "$lease"
    jq -e '.metadata.annotations["recipe-db/phase"] == "migration-uncertain"' \
      "$lease" > /dev/null || die 'uncertain migration did not retain the operation Lease'
    failure_recovery_status=in-progress
    package_manifest=$(jq -er .manifest "$work/uploader/$label/baseline.json")
    package_archive=$(jq -er .archive "$work/uploader/$label/baseline.json")
    package_manifest="$work/packages/$label/$package_manifest"
    package_archive="$work/packages/$label/$package_archive"
    run_logged "$work/logs/failure-migration-recover.log" lifecycle "$candidate_worktree" true \
      release-migration-recover "$candidate_values" "$state" "$candidate" \
      "$package_manifest" "$package_archive" "$package_id" \
      "CLEAR-AND-RESTORE-$package_id-$candidate_revision-ATTEMPT-1"
    complete_recovery_state_is_verified "$state/backup-state.json" "$candidate" "$package_id" \
      || die 'complete recovery did not verify restoration or abort the candidate'
    failure_recovery_status=passed
    mark
  fi

}

run_rehearsal_scenarios() {
  local source_values=$1 candidate_values=$2 values=$3 restore_values=$4 restore_cluster_values=$5 package_id
  phase=restore-production-backup
  new_cluster r "$values"
  run_logged "$work/logs/restore.log" lifecycle "$root" true \
    restore "$source_values" "$manifest" "$archive" "$backup_id" "$work/state/restore" "RESTORE-$backup_id"
  approve_restore "$source_values" "$work/state/restore" "$backup_id" source
  mark

  run_scenario failure-recovery "$source_values" "$candidate_values"
  phase=reopen-recovered-source
  package_id=$(jq -er .backupId "$work/uploader/failure-recovery/maintenance/backup-state.json")
  run_logged "$work/logs/recovery-reopen.log" lifecycle "$root" true \
    release-recovery-reopen "$source_values" "$work/uploader/failure-recovery/maintenance" "$source_release" \
    "OPEN-RECOVERY-$package_id-$source_revision"
  verify_sample "$source_values" recovered-source
  mark

  run_scenario successful-upgrade "$source_values" "$candidate_values"
  delete_scenario_cluster complete || die "$failure_reason"

  phase=post-release-backup-restore
  post_backup_restore_status=failed
  new_cluster p "$restore_cluster_values"
  package_id=$(jq -er .backupId "$work/uploader/successful-upgrade/baseline.json")
  local remote="$fake_remote/recipe-db-backups/issue-251-$run_id-successful-upgrade"
  local post_manifest post_archive
  post_manifest="$remote/$(jq -er .manifest "$work/uploader/successful-upgrade/baseline.json")"
  post_archive="$remote/$(jq -er .archive "$work/uploader/successful-upgrade/baseline.json")"
  run_logged "$work/logs/post-release-restore.log" lifecycle "$root" true \
    restore "$restore_values" "$post_manifest" "$post_archive" "$package_id" \
    "$work/state/post-release-restore" "RESTORE-$package_id"
  approve_restore "$restore_values" "$work/state/post-release-restore" "$package_id" post-release
  verify_sample "$restore_values" post-release-restore
  post_backup_restore_status=passed
  mark
  delete_scenario_cluster post-release || die "$failure_reason"
}

phase=release-and-package-preflight
host_cpu_count=$(getconf _NPROCESSORS_ONLN)
docker_memory_bytes=$(docker info --format '{{.MemTotal}}')
available_disk_bytes_before=$(df -B1 --output=avail "$result_directory" | awk 'NR == 2 {print $1}')
[[ $docker_memory_bytes =~ ^[0-9]+$ && $docker_memory_bytes -gt 8589934592 ]] \
  || die 'Docker must have more than 8 GiB RAM for this rehearsal'
[[ $available_disk_bytes_before =~ ^[0-9]+$ && $available_disk_bytes_before -gt 0 ]] \
  || die 'could not measure free space on the private rehearsal filesystem'
kubeconfig="$HOME/.config/recipe-db/kubeconfig/pi.yaml"
check_private_file "$kubeconfig"
deployment_values="$HOME/.config/recipe-db/deployment/pi-values.yaml"
check_private_file "$deployment_values"
yq -o=json eval-all '[.]' "$deployment_values" > "$work/pi-values-documents.json"
jq -e 'length == 1 and .[0].target == "pi"
  and .[0].cluster == "recipe-db-pi"
  and .[0].context == "recipe-db-pi"
  and .[0].namespace == "recipe-db"' "$work/pi-values-documents.json" > /dev/null \
  || die 'private deployment values are not the documented Pi production configuration'
[[ $(KUBECONFIG="$kubeconfig" kubectl config current-context) == recipe-db-pi ]] \
  || die 'documented production kubeconfig is not on the recipe-db-pi context'
pi_api_server=$(KUBECONFIG="$kubeconfig" kubectl config view --minify \
  -o 'jsonpath={.clusters[0].cluster.server}')
[[ $pi_api_server == https://127.0.0.1:6445 ]] \
  || die 'Pi kubeconfig does not use the documented loopback-only API tunnel endpoint'
KUBECONFIG="$kubeconfig" kubectl --context recipe-db-pi --namespace recipe-db \
  --request-timeout=10s get configmap recipe-db-release -o json \
  > "$work/deployed-release.json" 2> "$work/logs/deployed-release-read.log" \
  || die 'could not read the deployed release identity; establish the documented Pi API connection and retry'
deployed_release=$(jq -er '.data.artifact |
  select(test("^ghcr[.]io/dhhyi/recipe-db-releases@sha256:[a-f0-9]{64}$"))' \
  "$work/deployed-release.json") || die 'deployed release identity is missing or malformed'
deployed_revision=$(jq -er '.data.revision |
  select(type == "string" and test("^[a-f0-9]{40}$"))' "$work/deployed-release.json") \
  || die 'deployed revision identity is missing or malformed'
jq -e --arg release "$source_release" --arg revision "$source_revision" '
  .metadata.namespace == "recipe-db"
  and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
  and .data.artifact == $release and .data.revision == $revision
' "$work/deployed-release.json" > /dev/null \
  || die 'latest backup release/revision does not match the currently deployed release; stop for investigation'
KUBECONFIG="$kubeconfig" kubectl --context recipe-db-pi --namespace recipe-db \
  --request-timeout=10s get deployments -o json \
  > "$work/deployed-workloads.json" 2> "$work/logs/deployed-workloads-read.log" \
  || die 'could not read deployed workload identities from the Pi'
jq -e --arg release "$source_release" '
  (.items | length) > 0
  and all(.items[];
    .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and .spec.template.metadata.annotations["recipe-db/release"] == $release)
' "$work/deployed-workloads.json" > /dev/null \
  || die 'Pi workloads do not all match the release recorded by the latest backup'
deployed_identity_verified=true
mark
run_logged "$work/logs/candidate-manifest.log" oras manifest fetch "$candidate" \
  --output "$work/candidate-manifest.json"
candidate_revision=$(jq -er '.annotations["org.opencontainers.image.revision"] |
  select(test("^[a-f0-9]{40}$"))' "$work/candidate-manifest.json") \
  || die 'candidate artifact does not carry an immutable source revision'
git -C "$root" cat-file -e "$candidate_revision^{commit}" 2> /dev/null \
  || die 'candidate revision is not available in this checkout; fetch it before rehearsing'
[[ $candidate_revision != "$source_revision" ]] || die 'candidate revision matches the backup source revision'
run_logged "$work/logs/candidate-pull.log" oras pull "$candidate" --output "$work/candidate-artifact"
candidate_schema_version=$(candidate_release_schema "$work/candidate-artifact/release.json" "$candidate_revision") \
  || die 'candidate release metadata does not match the immutable artifact'
candidate_migrations=$(jq -c '.migrations' "$work/candidate-artifact/release.json")
candidate_migration_count=$(jq 'length' <<< "$candidate_migrations")
candidate_images=$(jq -c '.images' "$work/candidate-artifact/release.json")
[[ $backup_archive_sha == "$(sha256sum "$archive" | cut -d ' ' -f1)" ]] \
  || die 'private backup archive hash differs from its manifest'
mark

phase=private-release-worktrees
source_worktree="$work/source"
candidate_worktree="$work/candidate"
create_worktree "$source_revision" "$source_worktree" source
create_worktree "$candidate_revision" "$candidate_worktree" candidate
validate_release_inventory "$candidate_worktree" "$work/candidate-artifact/release.json" \
  "$candidate_revision" "$candidate_schema_version" candidate
application_project_metadata_to_jsonl "$source_worktree" "$work/source-projects.jsonl"
phase=source-artifact-and-storage-preflight
run_logged "$work/logs/source-manifest.log" oras manifest fetch "$source_release" \
  --output "$work/source-manifest.json"
jq -e --arg revision "$source_revision" \
  '.annotations["org.opencontainers.image.revision"] == $revision' \
  "$work/source-manifest.json" > /dev/null \
  || die 'source release artifact does not carry the backup revision'
run_logged "$work/logs/source-pull.log" oras pull "$source_release" \
  --output "$work/source-artifact"
source_schema_version=$(source_release_schema "$work/source-artifact/release.json") \
  || die 'source release inventory uses an unsupported schema version'
jq -e --arg revision "$source_revision" --argjson schema "$source_schema_version" '
  .schemaVersion == $schema and .revision == $revision and (.images | type == "object")
' "$work/source-artifact/release.json" > /dev/null \
  || die 'source release inventory does not match the backup revision'
validate_release_inventory "$source_worktree" "$work/source-artifact/release.json" \
  "$source_revision" "$source_schema_version" source
run_logged "$work/logs/source-render.log" \
  bash -c 'cd "$1" && mise run --raw production-k3d render "$2" "$3" > "$4"' \
  _ "$source_worktree" "$deployment_values" "$source_release" "$work/source-rendered.yml"
deployed_release_images_match_inventory \
  "$work/deployed-workloads.json" "$work/source-artifact/release.json" \
  || die 'live Pi workloads do not match the source release image inventory'
workload_image_inventory_matches_rendered \
  "$work/deployed-workloads.json" "$work/source-rendered.yml" \
  || die 'live Pi Deployment containers do not exactly match the source-rendered workload inventory'
deployed_image_inventory_verified=true
source_storage_versions=$(source_storage_versions_from_projects "$work/source-projects.jsonl")
backup_storage_versions=$(backup_storage_versions_from_manifest "$manifest")
jq -e --argjson source "$source_storage_versions" \
  --argjson backup "$backup_storage_versions" '
  ($source | length) > 0 and $backup == $source
' "$manifest" > /dev/null \
  || die 'backup storage-version markers do not match the previous release requirements'
backup_storage_versions_match_source=true
while IFS= read -r service; do
  jq -e --arg service "$service" --arg release "$source_release" '
    [.items[] | select(.metadata.name == $service)] as $found |
    ($found | length) == 1
    and ($found[0].spec.replicas // 0) > 0
    and ($found[0].status.observedGeneration // 0) >= $found[0].metadata.generation
    and ($found[0].status.updatedReplicas // 0) == $found[0].spec.replicas
    and ($found[0].status.readyReplicas // 0) == $found[0].spec.replicas
    and ($found[0].status.availableReplicas // 0) == $found[0].spec.replicas
    and $found[0].spec.template.metadata.annotations["recipe-db/release"] == $release
  ' "$work/deployed-workloads.json" > /dev/null \
    || die "live stateful workload $service is not ready on the backup source release"
done < <(jq -r '.[].service' <<< "$source_storage_versions")
live_storage_workloads_ready=true
mark
run_logged "$work/logs/production-package-validation.log" python3 "$validator" \
  "$manifest" "$archive" "$work/production-package-validation" "$work/source-projects.jsonl" "$backup_id"
input_package_validation_status=passed
mark

phase=synthetic-local-credentials
openssl rand -base64 32 | tr -d '\n' > "$owner_token"
jq -n --rawfile token "$owner_token" \
  '{anonymous:{role:"anonymous"},tokens:[{id:"issue-251-owner",secret:($token|rtrimstr("\n")),role:"owner"}],googleAccounts:{}}' \
  > "$accounts_file"
printf 'header = "Authorization: Bearer %s"\n' "$(cat "$owner_token")" > "$curl_config"
chmod 600 "$owner_token" "$accounts_file" "$curl_config"
mark

phase=ports-and-values-preflight
python3 - "$http_port" "$api_port" << 'PY'
import socket
import sys

for value in sys.argv[1:]:
    with socket.socket() as listener:
        try:
            listener.bind(("127.0.0.1", int(value)))
        except OSError:
            print("selected rehearsal port is unavailable", file=sys.stderr)
            raise SystemExit(1)
PY
success_source_values="$work/success-source-values.yaml"
success_candidate_values="$work/success-candidate-values.yaml"
success_cluster_values="$work/success-cluster-values.yaml"
post_restore_values="$work/post-restore-values.yaml"
post_restore_cluster_values="$work/post-restore-cluster-values.yaml"
write_values "$(rehearsal_cluster_name "$run_id" r)" \
  "$http_port" "$success_source_values"
write_cluster_values "$success_source_values" "$success_cluster_values"
write_values "$(rehearsal_cluster_name "$run_id" r)" \
  "$http_port" "$success_candidate_values"
write_values "$(rehearsal_cluster_name "$run_id" p)" \
  "$http_port" "$post_restore_values"
write_cluster_values "$post_restore_values" "$post_restore_cluster_values"
mark

run_rehearsal_scenarios "$success_source_values" "$success_candidate_values" \
  "$success_cluster_values" "$post_restore_values" "$post_restore_cluster_values"

phase=complete
available_disk_bytes_after=$(df -B1 --output=avail "$result_directory" | awk 'NR == 2 {print $1}')
mark
exit 0
