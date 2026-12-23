# Test-local overrides are intentional; Bats assigns status and output through run.
# shellcheck disable=SC2030,SC2031,SC2153,SC2154

recovery_journey() {
  local scenario=$1
  case "$scenario" in
    preflight | retry | reopen) ;;
    *) return 1 ;;
  esac
  export MOCK_MIGRATIONS=true MOCK_MULTI_MIGRATIONS=true MOCK_MIGRATION_INFRASTRUCTURE=true
  export MOCK_RELEASE_SCHEMA_3=true
  set_value '.timeoutSeconds=8'
  printf '{"anonymous":{"role":"anonymous"},"tokens":[{"role":"owner","secret":"recovery-test-token"}],"googleAccounts":{}}\n' \
    > auth-accounts.json
  python3 - "$FIXTURE_ROOT/tar-data/recipes/recipes.sqlite3" "$FIXTURE_ROOT/tar-data/tags/tags.sqlite" << 'PY'
import pathlib, sqlite3, sys

for name in sys.argv[1:]:
    pathlib.Path(name).unlink()
with sqlite3.connect(sys.argv[1]) as database:
    database.execute("CREATE TABLE recipes (id TEXT PRIMARY KEY, document TEXT NOT NULL)")
    database.execute(
        "INSERT INTO recipes VALUES (?, ?)",
        ("fixture-recipe", '{"name":"Recovery fixture recipe"}'),
    )
with sqlite3.connect(sys.argv[2]) as database:
    database.execute("CREATE TABLE tags (name TEXT PRIMARY KEY)")
PY
  local image_full_sha image_thumb_sha image_full_path image_thumb_path
  printf 'recovery-image-full\n' > "$FIXTURE_ROOT/recovery-image-full"
  printf 'recovery-image-thumbnail\n' > "$FIXTURE_ROOT/recovery-image-thumbnail"
  image_full_sha=$(sha256sum "$FIXTURE_ROOT/recovery-image-full" | cut -d ' ' -f 1)
  image_thumb_sha=$(sha256sum "$FIXTURE_ROOT/recovery-image-thumbnail" | cut -d ' ' -f 1)
  image_full_path="fixture-recipe-$image_full_sha.png"
  image_thumb_path="fixture-recipe-$image_thumb_sha-thumb.png"
  cp "$FIXTURE_ROOT/recovery-image-full" "$FIXTURE_ROOT/tar-data/images/public/$image_full_path"
  cp "$FIXTURE_ROOT/recovery-image-thumbnail" "$FIXTURE_ROOT/tar-data/images/public/$image_thumb_path"
  jq -n --arg full "/public/$image_full_path" --arg thumb "/public/$image_thumb_path" \
    --argjson size "$(stat -c '%s' "$FIXTURE_ROOT/recovery-image-full")" \
    '{recipeId:"fixture-recipe",url:$full,thumbUrl:$thumb,size:$size}' \
    > "$FIXTURE_ROOT/tar-data/images/manifests/fixture-recipe.json"
  export MOCK_RESTORE_IMAGE_JSON
  MOCK_RESTORE_IMAGE_JSON=$(jq -c '{url,thumbUrl}' \
    "$FIXTURE_ROOT/tar-data/images/manifests/fixture-recipe.json")
  rm -f "$FIXTURE_ROOT/tar-data/tags/tags.sqlite-wal"
  for service in recipes images tags; do
    printf '1\n' > "$FIXTURE_ROOT/tar-data/$service/storage-version"
  done
  # Match the source workloads created by the recovery renderer.
  jq '
    ([.items[] | select(.metadata.name == "graphql")][0]) as $template |
    .items += (["nats", "typesense", "browse-maintenance", "redis", "oauth2-proxy"] |
      map(. as $name | $template |
        .metadata.name = $name |
        .spec.template.spec.containers[0].name = $name |
        .spec.template.spec.containers[0].image = "infrastructure"))
  ' "$MOCK_LOG.deployments" > "$MOCK_LOG.deployments.next"
  mv "$MOCK_LOG.deployments.next" "$MOCK_LOG.deployments"
  prepare_candidate_release
  export STATE
  prepare_recovery_package
  run bash .scripts/production-k3d.sh release-migration-next "$VALUES" "$STATE" "$CANDIDATE"
  [ "$status" -eq 0 ]
  local images_job recipes_first_job recipes_second_job
  images_job=$(jq -er '.migrationExecution.transitions[0].job' "$STATE/backup-state.json")
  recipes_first_job=$(jq -er '.migrationExecution.transitions[1].job' "$STATE/backup-state.json")
  recipes_second_job=$(jq -er '.migrationExecution.transitions[2].job' "$STATE/backup-state.json")

  export MOCK_COMPLETED_MIGRATION=true MOCK_MIGRATION_RESULT_JOB="$images_job"
  export MOCK_STORAGE_VERSIONS='{"recipes":1,"images":2,"ratings":1,"inspirations":1,"tags":1}'
  run bash .scripts/production-k3d.sh release-migration-next "$VALUES" "$STATE" "$CANDIDATE"
  [ "$status" -eq 0 ]
  run bash .scripts/production-k3d.sh release-migration-next "$VALUES" "$STATE" "$CANDIDATE"
  [ "$status" -eq 0 ]

  export MOCK_MIGRATION_RESULT_JOB="$recipes_first_job"
  export MOCK_STORAGE_VERSIONS='{"recipes":2,"images":2,"ratings":1,"inspirations":1,"tags":1}'
  run bash .scripts/production-k3d.sh release-migration-next "$VALUES" "$STATE" "$CANDIDATE"
  [ "$status" -eq 0 ]
  jq -e '.migrationExecution.transitions[0].status == "completed"
    and .migrationExecution.transitions[1].status == "completed"
    and .migrationExecution.currentIndex == 2
    and any(.migrationExecution.versions[];
      .service == "recipes" and .currentVersion == 2 and .requiredVersion == 3)' \
    "$STATE/backup-state.json" > /dev/null

  export MOCK_COMPLETED_MIGRATION=false MOCK_MIGRATION_RESULT_JOB="$recipes_second_job"
  run bash .scripts/production-k3d.sh release-migration-next "$VALUES" "$STATE" "$CANDIDATE"
  [ "$status" -eq 0 ]
  export MOCK_FAILED_MIGRATION=true MOCK_MIGRATION_RESULT_JOB="$recipes_second_job"
  run bash .scripts/production-k3d.sh release-migration-next "$VALUES" "$STATE" "$CANDIDATE"
  [ "$status" -ne 0 ]
  jq -e '.migrationExecution.failedTransition.service == "recipes"
    and .migrationExecution.transitions[0].status == "completed"
    and .migrationExecution.transitions[1].status == "completed"
    and .migrationExecution.transitions[2].status == "failed"' \
    "$STATE/backup-state.json" > /dev/null
  touch "$MOCK_LOG.migration-worker-deleted"
  if [[ $scenario == preflight ]]; then
    run bash .scripts/production-k3d.sh release-migration-status "$VALUES" "$STATE" "$CANDIDATE"
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" | sed -n 's/^Recovery approval scope: //p' > recovery-scope.json
    jq -e --slurpfile state "$STATE/backup-state.json" --slurpfile config "$VALUES" '
    $state[0] as $state |
    .target == $state.source.target and .cluster == $state.source.cluster
    and .context == $state.source.context and .namespace == $state.source.namespace
    and .backupId == $state.backupVerification.backupId
    and .previousRelease == $state.source.artifact and .previousRevision == $state.source.revision
    and ([.storage[].pvc] | sort) == ($config[0].volumes | keys | sort)
    and all(.storage[]; . as $entry |
      .root == "/data" and all($state.selectedPVCs[] | select(.pvc == $entry.pvc);
        .storage.uid == $entry.uid and .storage.volumeName == $entry.pv))
  ' recovery-scope.json > /dev/null
    [[ $output != *"recovery-test-token"* ]]

    local before_active_job active_confirmation
    before_active_job=$(sha256sum "$STATE/backup-state.json" | cut -d ' ' -f 1)
    export MOCK_FAILED_MIGRATION=false MOCK_COMPLETED_MIGRATION=false
    active_confirmation=$(jq -er '
    "CLEAR-AND-RESTORE-\(.backupVerification.backupId)-\(.candidate.revision)-ATTEMPT-\((((.migrationRecovery.attempts // []) | map(.number) | max) // 0) + 1)"
  ' "$STATE/backup-state.json")
    run bash .scripts/production-k3d.sh release-migration-recover \
      "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
      "$active_confirmation"
    [ "$status" -ne 0 ]
    [[ $output == *"migration Jobs must be suspended or terminal with no active workers before recovery"* ]]
    [ "$before_active_job" = "$(sha256sum "$STATE/backup-state.json" | cut -d ' ' -f 1)" ]
    run ! grep -Eq 'create -f .*restore-volume-pod|exec restore-volume-|delete pvc' "$MOCK_LOG"
    [ ! -e "$MOCK_LOG.migration-claim" ]
    export MOCK_FAILED_MIGRATION=true

    local before_missing_archive
    before_missing_archive=$(sha256sum "$STATE/backup-state.json" | cut -d ' ' -f 1)
    run bash .scripts/production-k3d.sh release-migration-recover \
      "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE.missing" "$HOLDER" \
      "$active_confirmation"
    [ "$status" -ne 0 ]
    [[ $output == *"recovery requires the verified complete backup manifest and archive"* ]]
    [ "$before_missing_archive" = "$(sha256sum "$STATE/backup-state.json" | cut -d ' ' -f 1)" ]
    run ! grep -Eq 'create -f .*restore-volume-pod|exec restore-volume-|delete pvc' "$MOCK_LOG"
    [ ! -e "$MOCK_LOG.migration-claim" ]
  fi

  export MOCK_RESTORE=true MOCK_RESTORE_IMPORT_FAIL=false
  jq '.items[].metadata.labels["app.kubernetes.io/part-of"] = "recipe-db"' \
    "$MOCK_LOG.deployments" > "$MOCK_LOG.restore-deployments"
  : > "$MOCK_LOG.restore-pods"
  local revision
  revision=$(jq -er .candidate.revision "$STATE/backup-state.json")
  local credential_checksum
  credential_checksum=$(sha256sum "$STATE.previous-runtime-secret.json" | cut -d ' ' -f 1)
  if [[ $scenario == preflight ]]; then
    printf '{"kind":"Pod","metadata":{"name":"graphql-node-lost","namespace":"recipe-db","labels":{"app.kubernetes.io/part-of":"recipe-db","app.kubernetes.io/name":"graphql"}},"spec":{"containers":[{"name":"graphql"}]},"status":{"phase":"Failed","reason":"NodeLost","containerStatuses":[]}}\n' \
      > "$MOCK_LOG.restore-pods"
    local node_lost_calls
    node_lost_calls=$(wc -l < "$MOCK_LOG")
    run bash .scripts/production-k3d.sh release-migration-recover \
      "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
      "CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-1"
    [ "$status" -ne 0 ]
    [[ $output == *"requires stopped workloads and terminated workers"* ]]
    jq -e '.phase == "migration-failed"' "$STATE/backup-state.json" > /dev/null
    [ ! -e "$MOCK_LOG.migration-claim" ]
    sed -n "$((node_lost_calls + 1)),\$p" "$MOCK_LOG" > node-lost-calls.log
    run ! grep -Eq 'delete pod|create -f .*restore-volume-pod|exec restore-volume-' node-lost-calls.log
    : > "$MOCK_LOG.restore-pods"
    mv "$STATE.previous-runtime-secret.json" "$STATE.previous-runtime-secret.saved"
    run bash .scripts/production-k3d.sh release-migration-recover \
      "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
      "CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-1"
    [ "$status" -ne 0 ]
    [[ $output == *"securely retained previous-release runtime credentials"* ]]
    mv "$STATE.previous-runtime-secret.saved" "$STATE.previous-runtime-secret.json"
    cp auth-accounts.json auth-accounts.saved
    printf '{"anonymous":{"role":"anonymous"},"tokens":[{"role":"owner","secret":"changed-test-token"}],"googleAccounts":{}}\n' \
      > auth-accounts.json
    run bash .scripts/production-k3d.sh release-migration-recover \
      "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
      "CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-1"
    [ "$status" -ne 0 ]
    [[ $output == *"credentials do not match the previous-release configuration"* ]]
    mv auth-accounts.saved auth-accounts.json
    cp "$PACKAGE_ARCHIVE" "$PACKAGE_ARCHIVE.saved"
    printf 'not a complete backup archive\n' > "$PACKAGE_ARCHIVE"
    run bash .scripts/production-k3d.sh release-migration-recover \
      "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
      "CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-1"
    [ "$status" -ne 0 ]
    mv "$PACKAGE_ARCHIVE.saved" "$PACKAGE_ARCHIVE"
    run ! grep -Eq 'create -f .*restore-volume-pod|exec restore-volume-|delete pvc' "$MOCK_LOG"
    jq -e '.phase == "migration-failed"' "$STATE/backup-state.json" > /dev/null
    export MOCK_IMAGE_INDEX_FAIL=true
    run bash .scripts/production-k3d.sh release-migration-recover \
      "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
      "CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-1"
    [ "$status" -ne 0 ]
    grep -q 'oras manifest fetch ghcr.io/dhhyi/recipe-db-' "$MOCK_LOG"
    run ! grep -Eq 'delete pvc|restore-volume' "$MOCK_LOG"
    jq -e '.phase == "migration-failed" and .migrationExecution.status == "failed"' \
      "$STATE/backup-state.json" > /dev/null
    export MOCK_IMAGE_INDEX_FAIL=false
    cp "$MOCK_LOG.restore-deployments" "$MOCK_LOG.candidate-inventory-saved"
    jq '(.items[] | select(.metadata.name == "recipes")
    | .metadata.labels["recipe-db.io/startup-group"]) = "unexpected"' \
      "$MOCK_LOG.candidate-inventory-saved" > "$MOCK_LOG.restore-deployments"
    local candidate_drift_calls
    candidate_drift_calls=$(wc -l < "$MOCK_LOG")
    run bash .scripts/production-k3d.sh release-migration-recover \
      "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
      "CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-1"
    [ "$status" -ne 0 ]
    [[ $output == *"live recovery workload membership, release or startup groups differ"* ]]
    sed -n "$((candidate_drift_calls + 1)),\$p" "$MOCK_LOG" > "$MOCK_LOG.candidate-inventory-drift-calls"
    run ! grep -Eq 'create -f .*restore-volume-pod|exec restore-volume-' \
      "$MOCK_LOG.candidate-inventory-drift-calls"
    cp "$MOCK_LOG.candidate-inventory-saved" "$MOCK_LOG.restore-deployments"
    cp "$STATE/backup-state.json" "$FIXTURE_ROOT/preflight-state.saved"
    cp "$MOCK_LOG.lease" "$FIXTURE_ROOT/preflight-lease.saved"
    jq '(.priorWorkloads[] | select(.name == "browse")) |= del(.modeSource)' \
      "$FIXTURE_ROOT/preflight-state.saved" > "$STATE/backup-state.json"
    local legacy_mode_calls
    legacy_mode_calls=$(wc -l < "$MOCK_LOG")
    run bash .scripts/production-k3d.sh release-migration-recover \
      "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
      "CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-1"
    [ "$status" -ne 0 ]
    [[ $output == *"historical frontend MODE provenance cannot be proved"* ]]
    [[ $output == *"preserve recovery state and investigate before clearing storage"* ]]
    jq -e '.phase == "migration-failed"' "$STATE/backup-state.json" > /dev/null
    jq -e --arg holder "$HOLDER" '.spec.holderIdentity == $holder' "$MOCK_LOG.lease" > /dev/null
    sed -n "$((legacy_mode_calls + 1)),\$p" "$MOCK_LOG" > "$MOCK_LOG.legacy-mode-calls"
    run ! grep -Eq 'create -f .*restore-volume-pod|exec restore-volume-|delete pvc|set env deployment/graphql MODE=production' \
      "$MOCK_LOG.legacy-mode-calls"
    cp "$FIXTURE_ROOT/preflight-state.saved" "$STATE/backup-state.json"
    cp "$FIXTURE_ROOT/preflight-lease.saved" "$MOCK_LOG.lease"
    local invalid_groups_calls
    invalid_groups_calls=$(wc -l < "$MOCK_LOG")
    export MOCK_BAD_RESTORE_GROUPS=true
    run bash .scripts/production-k3d.sh release-migration-recover \
      "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
      "CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-1"
    [ "$status" -ne 0 ]
    [[ $output == *"live recovery workload membership, release or startup groups differ"* ]]
    jq -e '.status == "recovery-required" and .phase == "migration-failed"' \
      "$STATE/backup-state.json" > /dev/null
    [ -s "$MOCK_LOG.lease" ]
    sed -n "$((invalid_groups_calls + 1)),\$p" "$MOCK_LOG" > "$MOCK_LOG.invalid-groups"
    run ! grep -Eq 'create -f .*restore-volume-pod|exec restore-volume-' "$MOCK_LOG.invalid-groups"
    export MOCK_BAD_RESTORE_GROUPS=false
    cp "$FIXTURE_ROOT/preflight-state.saved" "$STATE/backup-state.json"
    cp "$FIXTURE_ROOT/preflight-lease.saved" "$MOCK_LOG.lease"
    return
  fi
  export MOCK_RESTORE_IMAGE_PULL_FAIL=true
  run bash .scripts/production-k3d.sh release-migration-recover \
    "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
    "CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-1"
  [ "$status" -ne 0 ]
  [[ $output == *"previous-release workload image could not be pulled before storage clearing"* ]]
  run ! grep -Eq 'create -f .*restore-volume-pod|exec restore-volume-' "$MOCK_LOG"
  jq -e '.status == "recovery-required" and .phase == "migration-recovery-failed"
    and .migrationRecovery.attempts[-1].number == 1
    and (.migrationRecovery.failureReason | contains("previous-release workload image"))' \
    "$STATE/backup-state.json" > /dev/null
  [ ! -e "$MOCK_LOG.migration-claim" ]
  [ "$credential_checksum" = "$(sha256sum "$STATE.previous-runtime-secret.json" | cut -d ' ' -f 1)" ]
  if [[ $scenario == retry ]]; then
    cp "$STATE/backup-state.json" "$MOCK_LOG.first-failed-recovery-state"
    jq 'del(.migrationRecovery.inventoryRelease)
    | .migrationRecovery.attempts += [{number:2}]' \
      "$MOCK_LOG.first-failed-recovery-state" > "$STATE/backup-state.json"
    local ambiguous_calls
    ambiguous_calls=$(wc -l < "$MOCK_LOG")
    run bash .scripts/production-k3d.sh release-migration-recover \
      "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
      "CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-3"
    [ "$status" -ne 0 ]
    [[ $output == *"retained recovery phase does not prove which workload inventory is installed"* ]]
    sed -n "$((ambiguous_calls + 1)),\$p" "$MOCK_LOG" > "$MOCK_LOG.ambiguous-inventory-calls"
    run ! grep -Eq 'create -f .*restore-volume-pod|exec restore-volume-' "$MOCK_LOG.ambiguous-inventory-calls"
    cp "$MOCK_LOG.first-failed-recovery-state" "$STATE/backup-state.json"
  fi
  export MOCK_RESTORE_IMAGE_PULL_FAIL=false MOCK_RESTORE_IMPORT_FAIL=true MOCK_RESTORE_CLEANUP_UNSAFE=true
  run bash .scripts/production-k3d.sh release-migration-recover \
    "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
    "CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-2"
  [ "$status" -ne 0 ]
  jq -e '.status == "recovery-required" and .phase == "migration-recovery-failed"
    and .migrationRecovery.status == "failed"
    and .migrationRecovery.safeToRetry == false
    and .migrationRecovery.attempts[-1].number == 2
    and (.migrationRecovery.failureReason | contains("complete backup import failed"))' \
    "$STATE/backup-state.json" > /dev/null
  jq -e 'all(.items[]; .spec.replicas == 0)' "$MOCK_LOG.restore-deployments" > /dev/null
  restore_public_ingress_closed
  jq -e 'any(.items[]; .metadata.name == "graphql" and
    any(.spec.template.spec.containers[0].env[]?;
      .name == "MODE" and .value == "backup"))' "$MOCK_LOG.restore-deployments" > /dev/null
  [ -e "$MOCK_LOG.lease" ]
  [ "$(jq -r '.metadata.annotations["recipe-db/phase"]' "$MOCK_LOG.lease")" = \
    "migration-recovery-failed" ]

  if [[ $scenario == retry ]]; then
    for worker in active terminating; do
      printf '%s\n' "$worker" > "$MOCK_LOG.lingering-worker"
      run bash .scripts/production-k3d.sh release-migration-status "$VALUES" "$STATE" "$CANDIDATE"
      [ "$status" -eq 0 ]
      [[ $output == *"A retry is not recommended"* ]]
      [[ $output != *"CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-3"* ]]
      run bash .scripts/production-k3d.sh release-migration-recover \
        "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
        "CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-3"
      [ "$status" -ne 0 ]
      [[ $output == *"requires every other worker to have terminated"* ]]
    done
  fi
  rm "$MOCK_LOG.lingering-worker"
  export MOCK_RESTORE_CLEANUP_UNSAFE=false
  cp "$STATE/backup-state.json" "$MOCK_LOG.unsafe-recovery-state"
  cp "$MOCK_LOG.lease" "$MOCK_LOG.unsafe-recovery-lease"
  jq '.items[] | select(.kind == "Job")
    | .metadata.uid="guard-job-uid" | .metadata.resourceVersion="7"
    | .status={active:1}' "$MOCK_LOG.restore-guard" > "$MOCK_LOG.expired-guard-job"
  jq '{apiVersion:"v1",kind:"Pod",metadata:{
      name:(.metadata.name + "-pod"),namespace:.metadata.namespace,uid:"guard-pod-uid",
      labels:.spec.template.metadata.labels,ownerReferences:[{
        apiVersion:"batch/v1",kind:"Job",name:.metadata.name,uid:.metadata.uid,controller:true}]},
      spec:.spec.template.spec,status:{phase:"Running"}}' \
    "$MOCK_LOG.expired-guard-job" > "$MOCK_LOG.expired-guard-pod"
  jq '.items[] | select(.kind == "ConfigMap") | .data.ready="true" | .data.expired="true"' \
    "$MOCK_LOG.restore-guard" > "$MOCK_LOG.expired-guard-configmap"
  for resource in job pod configmap; do
    cp "$MOCK_LOG.expired-guard-$resource" "$MOCK_LOG.expired-guard-$resource.saved"
  done
  if [[ $scenario == retry ]]; then
    cp "$MOCK_LOG.restore-deployments" "$MOCK_LOG.inventory-saved"
    for drift in missing release group extra; do
      case "$drift" in
        missing)
          jq 'del(.items[] | select(.metadata.name == "recipes"))' "$MOCK_LOG.inventory-saved" \
            > "$MOCK_LOG.restore-deployments"
          ;;
        release)
          jq '(.items[] | select(.metadata.name == "recipes")
          | .spec.template.metadata.annotations["recipe-db/release"]) = "unexpected"' \
            "$MOCK_LOG.inventory-saved" > "$MOCK_LOG.restore-deployments"
          ;;
        group)
          jq '(.items[] | select(.metadata.name == "recipes")
          | .metadata.labels["recipe-db.io/startup-group"]) = "unexpected"' \
            "$MOCK_LOG.inventory-saved" > "$MOCK_LOG.restore-deployments"
          ;;
        extra)
          jq '.items += [(.items[] | select(.metadata.name == "recipes")
          | .metadata.name = "unexpected")]' "$MOCK_LOG.inventory-saved" \
            > "$MOCK_LOG.restore-deployments"
          ;;
      esac
      local drift_calls
      drift_calls=$(wc -l < "$MOCK_LOG")
      run bash .scripts/production-k3d.sh release-migration-recover \
        "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
        "CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-3"
      [ "$status" -ne 0 ]
      [[ $output == *"live recovery workload membership, release or startup groups differ"* ]]
      sed -n "$((drift_calls + 1)),\$p" "$MOCK_LOG" > "$MOCK_LOG.inventory-drift-calls"
      run ! grep -Eq 'create -f .*restore-volume-pod|exec restore-volume-' "$MOCK_LOG.inventory-drift-calls"
      cp "$MOCK_LOG.inventory-saved" "$MOCK_LOG.restore-deployments"
      cp "$MOCK_LOG.unsafe-recovery-state" "$STATE/backup-state.json"
      cp "$MOCK_LOG.unsafe-recovery-lease" "$MOCK_LOG.lease"
    done
    local guard_status_calls
    guard_status_calls=$(wc -l < "$MOCK_LOG")
    run bash .scripts/production-k3d.sh release-migration-status "$VALUES" "$STATE" "$CANDIDATE"
    [ "$status" -eq 0 ]
    [[ $output == *"complete migration recovery failed"* ]]
    [[ $output == *"CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-3"* ]]
    [ -f "$MOCK_LOG.expired-guard-job" ]
    jq -e '.status.active == 1' "$MOCK_LOG.expired-guard-job" > /dev/null
    for bad_guard in unowned unexpired job-drift pod-drift wrong-job pvc active terminating node-lost; do
      case "$bad_guard" in
        unowned)
          jq '.metadata.labels["recipe-db/restore-holder"]="other-backup"' \
            "$MOCK_LOG.expired-guard-job.saved" > "$MOCK_LOG.expired-guard-job"
          ;;
        unexpired)
          jq '.data.expired="false"' "$MOCK_LOG.expired-guard-configmap.saved" \
            > "$MOCK_LOG.expired-guard-configmap"
          ;;
        job-drift)
          jq '.spec.template.spec.containers[0].command=["sh","-ec","exit 0"]' \
            "$MOCK_LOG.expired-guard-job.saved" > "$MOCK_LOG.expired-guard-job"
          ;;
        pod-drift)
          jq '.spec.containers[0].command=["sh","-ec","exit 0"]' \
            "$MOCK_LOG.expired-guard-pod.saved" > "$MOCK_LOG.expired-guard-pod"
          ;;
        wrong-job)
          jq '.metadata.ownerReferences[0].uid="other-job-uid"' \
            "$MOCK_LOG.expired-guard-pod.saved" > "$MOCK_LOG.expired-guard-pod"
          ;;
        pvc)
          jq '.spec.volumes=[{persistentVolumeClaim:{claimName:"recipes"}}]' \
            "$MOCK_LOG.expired-guard-pod.saved" > "$MOCK_LOG.expired-guard-pod"
          ;;
        active | terminating) printf '%s\n' "$bad_guard" > "$MOCK_LOG.lingering-worker" ;;
        node-lost)
          printf '{"metadata":{"name":"lost-worker"},"spec":{"containers":[{"name":"worker"}]},"status":{"phase":"Failed","reason":"NodeLost"}}\n' \
            >> "$MOCK_LOG.restore-pods"
          ;;
      esac
      run bash .scripts/production-k3d.sh release-migration-status "$VALUES" "$STATE" "$CANDIDATE"
      [ "$status" -eq 0 ]
      [[ $output == *"A retry is not recommended"* ]]
      [[ $output != *"CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-3"* ]]
      for resource in job pod configmap; do
        cp "$MOCK_LOG.expired-guard-$resource.saved" "$MOCK_LOG.expired-guard-$resource"
      done
      rm -f "$MOCK_LOG.lingering-worker"
      : > "$MOCK_LOG.restore-pods"
    done
    sed -n "$((guard_status_calls + 1)),\$p" "$MOCK_LOG" > "$MOCK_LOG.expired-guard-status"
    run ! grep -Eq ' (apply|delete|patch|scale|set|create) ' "$MOCK_LOG.expired-guard-status"
    run bash .scripts/production-k3d.sh release-migration-recover \
      "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
      "CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-2"
    [ "$status" -ne 0 ]
    [ -f "$MOCK_LOG.expired-guard-job" ]
    cmp "$STATE/backup-state.json" "$MOCK_LOG.unsafe-recovery-state"
    local claim_holder
    claim_holder=interrupted-recovery-command
    jq -n --arg holder "$claim_holder" --arg candidate "$CANDIDATE" '{
    metadata:{name:"recipe-db-migration",namespace:"kube-system",uid:"claim-uid",resourceVersion:"1",
      labels:{"app.kubernetes.io/part-of":"recipe-db"},annotations:{"recipe-db/release":$candidate}},
    spec:{holderIdentity:$holder}}' > "$MOCK_LOG.migration-claim"
    jq '.phase = "migration-recovery-import-images"
    | .migrationRecovery.status = "in-progress"
    | .migrationRecovery.phase = "import-images"
    | .migrationRecovery.leaseTransition = {
        from:"migration-recovery-clearing-application-data",to:"migration-recovery-import-images"}
    | del(.migrationRecovery.safeToRetry, .migrationRecovery.failureReason, .migrationRecovery.failedAt)' \
      "$STATE/backup-state.json" > "$STATE/backup-state.next"
    mv "$STATE/backup-state.next" "$STATE/backup-state.json"
    jq '.metadata.annotations["recipe-db/phase"] = "migration-recovery-clearing-application-data"' \
      "$MOCK_LOG.lease" > "$MOCK_LOG.lease.next"
    mv "$MOCK_LOG.lease.next" "$MOCK_LOG.lease"
    run bash .scripts/production-k3d.sh release-migration-status "$VALUES" "$STATE" "$CANDIDATE"
    [ "$status" -eq 0 ]
    [[ $output == *"migration recovery is still claimed by $claim_holder"* ]]
    run bash .scripts/production-k3d.sh release-migration-recover-claim \
      "$VALUES" "$STATE" "$CANDIDATE" "$claim_holder" "RECOVER-$claim_holder"
    [ "$status" -eq 0 ]
    [ ! -e "$MOCK_LOG.migration-claim" ]
    run bash .scripts/production-k3d.sh release-migration-status "$VALUES" "$STATE" "$CANDIDATE"
    [ "$status" -eq 0 ]
    [[ $output == *"interrupted during migration-recovery-import-images"* ]]
    [[ $output == *"interrupted recovery phase update"* ]]
    [[ $output == *"CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-3"* ]]
    local before
    before=$(sha256sum "$STATE/backup-state.json" | cut -d ' ' -f 1)
    run bash .scripts/production-k3d.sh release-migration-recover \
      "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
      "CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-2"
    [ "$status" -ne 0 ]
    [[ $output == *"recovery requires fresh CLEAR-AND-RESTORE"* ]]
    [ "$before" = "$(sha256sum "$STATE/backup-state.json" | cut -d ' ' -f 1)" ]

    cp "$MOCK_LOG.unsafe-recovery-state" "$STATE/backup-state.json"
    cp "$MOCK_LOG.unsafe-recovery-lease" "$MOCK_LOG.lease"
    jq '.migrationRecovery.safeToRetry = "false"' "$STATE/backup-state.json" > "$STATE/backup-state.next"
    mv "$STATE/backup-state.next" "$STATE/backup-state.json"
    run bash .scripts/production-k3d.sh release-migration-recover \
      "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
      "CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-3"
    [ "$status" -ne 0 ]
    cp "$MOCK_LOG.unsafe-recovery-state" "$STATE/backup-state.json"
  fi
  export MOCK_RESTORE_IMPORT_FAIL=false
  jq '.phase = "migration-recovery-import-complete"
    | .migrationRecovery.status = "in-progress"
    | .migrationRecovery.phase = "import-tags"
    | .migrationRecovery.importStatus = "complete"
    | .migrationRecovery.importCompletedAt = "2026-01-01T00:00:00Z"
    | .migrationRecovery.leaseTransition = {
        from:"migration-recovery-import-tags",to:"migration-recovery-import-complete"}
    | del(.migrationRecovery.safeToRetry, .migrationRecovery.failureReason, .migrationRecovery.failedAt)' \
    "$STATE/backup-state.json" > "$STATE/backup-state.next"
  mv "$STATE/backup-state.next" "$STATE/backup-state.json"
  jq '.metadata.annotations["recipe-db/phase"] = "migration-recovery-import-tags"' \
    "$MOCK_LOG.lease" > "$MOCK_LOG.lease.next"
  mv "$MOCK_LOG.lease.next" "$MOCK_LOG.lease"
  cp "$STATE/backup-state.json" "$MOCK_LOG.import-complete-state"
  if [[ $scenario == retry ]]; then
    jq 'del(.migrationRecovery.importStatus)' "$MOCK_LOG.import-complete-state" > "$STATE/backup-state.json"
    local incomplete_import_calls
    incomplete_import_calls=$(wc -l < "$MOCK_LOG")
    run bash .scripts/production-k3d.sh release-migration-recover \
      "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
      "CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-3"
    [ "$status" -ne 0 ]
    [[ $output == *"retained recovery phase does not prove which workload inventory is installed"* ]]
    sed -n "$((incomplete_import_calls + 1)),\$p" "$MOCK_LOG" > "$MOCK_LOG.incomplete-import-calls"
    run ! grep -Eq 'create -f .*restore-volume-pod|exec restore-volume-' "$MOCK_LOG.incomplete-import-calls"
    cp "$MOCK_LOG.import-complete-state" "$STATE/backup-state.json"
    return
  fi
  run bash .scripts/production-k3d.sh release-migration-recover \
    "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
    "CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-3"
  [ "$status" -eq 0 ]
  [[ $output == *"complete recovery verified"* ]]
  [ ! -e "$MOCK_LOG.expired-guard-job" ]
  [ ! -e "$MOCK_LOG.expired-guard-pod" ]
  jq -e '.status == "recovered" and .phase == "migration-recovered"
    and .migrationRecovery.status == "verified"
    and .migrationRecovery.candidateAborted == true
    and .migrationRecovery.leaseTransition.to == "migration-recovered"
    and [.migrationRecovery.attempts[].number] == [1,2,3]' \
    "$STATE/backup-state.json" > /dev/null
  restore_public_ingress_closed
  [ ! -e "$MOCK_LOG.migration-claim" ]
  jq -e 'all(.items[] | select(.kind == "Role"); all(.rules[];
      (.verbs | index("create")) == null
      and ((.resources | index("secrets")) == null
        or (.verbs == ["patch"] and .resourceNames == ["recipe-db-routes"]))))
    and any(.items[] | select(.kind == "Role" and .metadata.namespace == "recipe-db");
      any(.rules[]; .resources == ["deployments/scale"]
        and (.resourceNames | index("graphql")) != null))' \
    "$MOCK_LOG.restore-guard" > /dev/null
  [ -e "$MOCK_LOG.lease" ]
  python3 - "$FIXTURE_ROOT/imported/recipes/recipes.sqlite3" << 'PY'
import sqlite3, sys

with sqlite3.connect(sys.argv[1]) as database:
    assert database.execute("SELECT id, document FROM recipes").fetchone() == (
        "fixture-recipe",
        '{"name":"Recovery fixture recipe"}',
    )
PY
  cmp "$FIXTURE_ROOT/recovery-image-full" \
    "$FIXTURE_ROOT/imported/images/public/$image_full_path"
  cmp "$FIXTURE_ROOT/recovery-image-thumbnail" \
    "$FIXTURE_ROOT/imported/images/public/$image_thumb_path"
  jq -e --arg full "/public/$image_full_path" --arg thumb "/public/$image_thumb_path" \
    --argjson size "$(stat -c '%s' "$FIXTURE_ROOT/recovery-image-full")" '
      .recipeId == "fixture-recipe" and .url == $full and .thumbUrl == $thumb and .size == $size
    ' "$FIXTURE_ROOT/imported/images/manifests/fixture-recipe.json" > /dev/null
  for service in recipes images tags; do
    [ "$(cat "$FIXTURE_ROOT/imported/$service/storage-version")" = 1 ]
  done
  cp "$STATE/backup-state.json" "$MOCK_LOG.preopen-state"
  cp "$MOCK_LOG.lease" "$MOCK_LOG.preopen-lease"
  cp "$MOCK_LOG.restore-deployments" "$MOCK_LOG.preopen-deployments"
  mv bin/kubectl bin/kubectl-preopen-real
  cat > bin/kubectl << 'EOF'
#!/usr/bin/env bash
if [[ $* == *" get deployments -o json" && -f $MOCK_LOG.lease &&
  ! -e $MOCK_LOG.preopen-mode-drift ]] &&
  [[ $(jq -r '.metadata.annotations["recipe-db/phase"]' "$MOCK_LOG.lease") == migration-reopening ]]; then
  jq '(.items[] | select(.metadata.name == "recipes").spec.template.spec.containers[] |
    select(.name == "recipes").env[] | select(.name == "MODE").value)="backup"' \
    "$MOCK_LOG.restore-deployments" > "$MOCK_LOG.restore-deployments.next"
  mv "$MOCK_LOG.restore-deployments.next" "$MOCK_LOG.restore-deployments"
  touch "$MOCK_LOG.preopen-mode-drift"
fi
exec "$(dirname "$0")/kubectl-preopen-real" "$@"
EOF
  chmod +x bin/kubectl
  local before_drift
  before_drift=$(wc -l < "$MOCK_LOG")
  run bash .scripts/production-k3d.sh release-recovery-reopen \
    "$VALUES" "$STATE" "$ARTIFACT" "OPEN-RECOVERY-$HOLDER-$revision"
  [ "$status" -ne 0 ]
  [[ $output == *"previous release, recovery barrier or Lease changed before reopening"* ]]
  [ -e "$MOCK_LOG.preopen-mode-drift" ]
  [ -e "$MOCK_LOG.lease" ]
  jq -e --arg holder "$HOLDER" '.spec.holderIdentity == $holder
    and .metadata.annotations["recipe-db/phase"] == "migration-recovery-failed"' "$MOCK_LOG.lease" > /dev/null
  jq -e '.status == "recovery-required" and .phase == "migration-reopen-failed"
    and .migrationRecovery.status == "verified"' "$STATE/backup-state.json" > /dev/null
  restore_public_ingress_closed
  jq -e 'any(.items[]; .metadata.name == "graphql" and
    any(.spec.template.spec.containers[]; .name == "graphql" and
      any(.env[]?; .name == "MODE" and .value == "backup")))' \
    "$MOCK_LOG.restore-deployments" > /dev/null
  run ! awk -v before="$before_drift" 'NR > before && /set env deployment\/graphql MODE=production/ {found=1}
    END {exit !found}' "$MOCK_LOG"
  mv bin/kubectl-preopen-real bin/kubectl
  cp "$MOCK_LOG.preopen-state" "$STATE/backup-state.json"
  cp "$MOCK_LOG.preopen-lease" "$MOCK_LOG.lease"
  cp "$MOCK_LOG.preopen-deployments" "$MOCK_LOG.restore-deployments"
  cp "$MOCK_LOG.lease" "$MOCK_LOG.recovered-lease"
  jq --arg phase "$(jq -er .migrationRecovery.leaseTransition.from "$STATE/backup-state.json")" \
    '.metadata.annotations["recipe-db/phase"]=$phase' \
    "$MOCK_LOG.lease" > "$MOCK_LOG.lease.next"
  mv "$MOCK_LOG.lease.next" "$MOCK_LOG.lease"
  run bash .scripts/production-k3d.sh release-migration-status "$VALUES" "$STATE" "$CANDIDATE"
  [ "$status" -eq 0 ]
  [[ $output == *"completion phase update was interrupted"* ]]
  [[ $output == *"A retry is not recommended"* ]]
  [[ $output != *"Next: mise run production-k3d release-recovery-reopen"* ]]
  mv "$MOCK_LOG.recovered-lease" "$MOCK_LOG.lease"
  run bash .scripts/production-k3d.sh release-migration-status "$VALUES" "$STATE" "$CANDIDATE"
  [ "$status" -eq 0 ]
  [[ $output == *"release-recovery-reopen"* ]]
  run bash .scripts/production-k3d.sh release-migration-next "$VALUES" "$STATE" "$CANDIDATE"
  [ "$status" -ne 0 ]
  [[ $output == *"migration commands require a staged candidate"* ]]
  local before_reopen
  before_reopen=$(sha256sum "$STATE/backup-state.json" | cut -d ' ' -f 1)
  cp "$MOCK_LOG.lease" "$MOCK_LOG.before-reopen-lease"
  jq '.metadata.annotations["recipe-db/phase"]="migration-recovery-failed"' \
    "$MOCK_LOG.lease" > "$MOCK_LOG.lease.next"
  mv "$MOCK_LOG.lease.next" "$MOCK_LOG.lease"
  run bash .scripts/production-k3d.sh release-recovery-reopen \
    "$VALUES" "$STATE" "$ARTIFACT" "OPEN-RECOVERY-$HOLDER-$revision"
  [ "$status" -ne 0 ]
  [[ $output == *"Lease phase does not match the saved lifecycle state"* ]]
  mv "$MOCK_LOG.before-reopen-lease" "$MOCK_LOG.lease"
  export MOCK_SURVIVING_RECOVERY_GUARD=true
  run bash .scripts/production-k3d.sh release-recovery-reopen \
    "$VALUES" "$STATE" "$ARTIFACT" "OPEN-RECOVERY-$HOLDER-$revision"
  [ "$status" -ne 0 ]
  [[ $output == *"shutdown guard to be terminated and removed"* ]]
  [ "$before_reopen" = "$(sha256sum "$STATE/backup-state.json" | cut -d ' ' -f 1)" ]
  export MOCK_SURVIVING_RECOVERY_GUARD=false
  export MOCK_MIGRATION_CLAIM_HELD=true
  run bash .scripts/production-k3d.sh release-recovery-reopen \
    "$VALUES" "$STATE" "$ARTIFACT" "OPEN-RECOVERY-$HOLDER-$revision"
  [ "$status" -ne 0 ]
  [[ $output == *"another migration command owns the atomic cluster claim"* ]]
  [ "$before_reopen" = "$(sha256sum "$STATE/backup-state.json" | cut -d ' ' -f 1)" ]
  restore_public_ingress_closed
  export MOCK_MIGRATION_CLAIM_HELD=false
  cp "$STATE/backup-state.json" "$MOCK_LOG.recovery-checks-saved"
  jq '.migrationRecovery.readChecks.status="unavailable"' "$STATE/backup-state.json" \
    > "$STATE/backup-state.next"
  mv "$STATE/backup-state.next" "$STATE/backup-state.json"
  run bash .scripts/production-k3d.sh release-recovery-reopen \
    "$VALUES" "$STATE" "$ARTIFACT" "OPEN-RECOVERY-$HOLDER-$revision"
  [ "$status" -ne 0 ]
  [[ $output == *"passed read-only checks"* ]]
  [ ! -e "$MOCK_LOG.migration-claim" ]
  restore_public_ingress_closed
  mv "$MOCK_LOG.recovery-checks-saved" "$STATE/backup-state.json"
  jq '.metadata.annotations["recipe-db/phase"]="migration-reopened"' "$MOCK_LOG.lease" \
    > "$MOCK_LOG.terminal-lease"
  mv bin/kubectl bin/kubectl-reopen-real
  cat > bin/kubectl << 'EOF'
#!/usr/bin/env bash
if [[ $* == *"rollout restart deployment/traefik"* && ! -e $MOCK_LOG.reopen-restart-failed ]]; then
  touch "$MOCK_LOG.reopen-restart-failed"
  exit 1
fi
exec "$(dirname "$0")/kubectl-reopen-real" "$@"
EOF
  chmod +x bin/kubectl
  run bash .scripts/production-k3d.sh release-recovery-reopen \
    "$VALUES" "$STATE" "$ARTIFACT" "OPEN-RECOVERY-$HOLDER-$revision"
  [ "$status" -ne 0 ]
  [ -e "$MOCK_LOG.reopen-restart-failed" ]
  [ -e "$MOCK_LOG.lease" ]
  jq -e '.status == "recovery-required" and .phase == "migration-reopen-failed"
    and .migrationRecovery.status == "verified"' "$STATE/backup-state.json" > /dev/null
  restore_public_ingress_closed
  jq -e 'any(.items[]; .metadata.name == "graphql" and
    any(.spec.template.spec.containers[]; .name == "graphql" and
      any(.env[]?; .name == "MODE" and .value == "backup")))' \
    "$MOCK_LOG.restore-deployments" > /dev/null
  mv bin/kubectl-reopen-real bin/kubectl
  mv bin/ytt bin/ytt-reopen-real
  cat > bin/ytt << 'EOF'
#!/usr/bin/env bash
set -o pipefail
"$(dirname "$0")/ytt-reopen-real" "$@" | yq '
  (select(.kind == "HelmChartConfig").spec.valuesContent) |=
    (from_yaml | .providers.kubernetesCRD.enabled = false |
      .providers.kubernetesCRD.namespaces = ["old-namespace"] | to_yaml)'
EOF
  chmod +x bin/ytt
  local reopen_calls reopen_secret reopen_helm reopen_restart reopen_verified
  reopen_calls=$(wc -l < "$MOCK_LOG")
  export MOCK_REOPEN_CLOSEOUT_KILL=true
  run bash .scripts/production-k3d.sh release-recovery-reopen \
    "$VALUES" "$STATE" "$ARTIFACT" "OPEN-RECOVERY-$HOLDER-$revision"
  [ "$status" -eq 137 ]
  jq -e '.providers.kubernetesCRD.enabled == true
    and .providers.kubernetesCRD.allowEmptyServices == true
    and .providers.kubernetesCRD.namespaces == ["recipe-db"]
    and .providers.kubernetesCRD.crossProviderNamespaces == ["recipe-db"]
    and .service.spec.type == "LoadBalancer"
    and .service.spec.allocateLoadBalancerNodePorts == false' \
    "$MOCK_LOG.infrastructure-helm-values" > /dev/null
  reopen_secret=$(awk -v start="$reopen_calls" 'NR > start && /create secret generic recipe-db-routes/ {print NR; exit}' "$MOCK_LOG")
  reopen_helm=$(awk -v start="$reopen_secret" 'NR > start && /get job helm-install-traefik -o json/ {print NR; exit}' "$MOCK_LOG")
  reopen_restart=$(awk -v start="$reopen_helm" 'NR > start && /rollout restart deployment\/traefik/ {print NR; exit}' "$MOCK_LOG")
  reopen_verified=$(awk -v start="$reopen_restart" 'NR > start && /get secret recipe-db-routes -o json/ {print NR; exit}' "$MOCK_LOG")
  [ -n "$reopen_secret" ] && [ -n "$reopen_helm" ] && [ -n "$reopen_restart" ] && [ -n "$reopen_verified" ]
  [ "$reopen_secret" -lt "$reopen_helm" ] && [ "$reopen_helm" -lt "$reopen_restart" ] \
    && [ "$reopen_restart" -lt "$reopen_verified" ]
  kill "$(cat "$MOCK_LOG.latest-forward-pid")"
  jq -e '.status == "recovered" and .phase == "migration-reopened"
    and .migrationRecovery.status == "reopened"
    and .migrationRecovery.ownershipReleasedAt == null' "$STATE/backup-state.json" > /dev/null
  [ ! -e "$MOCK_LOG.lease" ]
  [ -e "$MOCK_LOG.migration-claim" ]
  export MOCK_REOPEN_CLOSEOUT_KILL=false
  local closeout_calls closeout_holder
  closeout_calls=$(wc -l < "$MOCK_LOG")
  closeout_holder=$(jq -er .spec.holderIdentity "$MOCK_LOG.migration-claim")
  run bash .scripts/production-k3d.sh release-migration-status "$VALUES" "$STATE" "$ARTIFACT"
  [ "$status" -eq 0 ]
  [[ $output == *"terminal recovery closeout is claimed"* && $output == *"RECOVER-$closeout_holder"* ]]
  run bash .scripts/production-k3d.sh release-recovery-reopen \
    "$VALUES" "$STATE" "$ARTIFACT" "OPEN-RECOVERY-$HOLDER-$revision"
  [ "$status" -ne 0 ]
  [[ $output == *"another migration command owns the atomic cluster claim"* ]]
  run bash .scripts/production-k3d.sh release-migration-recover-claim \
    "$VALUES" "$STATE" "$ARTIFACT" "$closeout_holder" "RECOVER-wrong"
  [ "$status" -ne 0 ]
  [ -e "$MOCK_LOG.migration-claim" ]
  run bash .scripts/production-k3d.sh release-migration-recover-claim \
    "$VALUES" "$STATE" "$ARTIFACT" "$closeout_holder" "RECOVER-$closeout_holder"
  [ "$status" -eq 0 ]
  [ ! -e "$MOCK_LOG.migration-claim" ]
  cp "$STATE/backup-state.json" "$MOCK_LOG.interrupted-closeout-state"
  for drift in phase holder; do
    jq --arg drift "$drift" '
      if $drift == "phase" then .metadata.annotations["recipe-db/phase"]="migration-reopening"
      else .spec.holderIdentity="foreign-operation" end' \
      "$MOCK_LOG.terminal-lease" > "$MOCK_LOG.lease"
    run bash .scripts/production-k3d.sh release-recovery-reopen \
      "$VALUES" "$STATE" "$ARTIFACT" "OPEN-RECOVERY-$HOLDER-$revision"
    [ "$status" -ne 0 ]
    [ -e "$MOCK_LOG.lease" ]
    cmp "$STATE/backup-state.json" "$MOCK_LOG.interrupted-closeout-state"
    rm "$MOCK_LOG.lease"
  done
  export MOCK_SURVIVING_RECOVERY_GUARD=true
  run bash .scripts/production-k3d.sh release-recovery-reopen \
    "$VALUES" "$STATE" "$ARTIFACT" "OPEN-RECOVERY-$HOLDER-$revision"
  [ "$status" -ne 0 ]
  cmp "$STATE/backup-state.json" "$MOCK_LOG.interrupted-closeout-state"
  export MOCK_SURVIVING_RECOVERY_GUARD=false
  cp "$MOCK_LOG.restore-deployments" "$MOCK_LOG.closeout-deployments-saved"
  jq '(.items[] | select(.metadata.name == "graphql").spec.template.spec.containers[].env[] |
    select(.name == "MODE").value)="backup"' "$MOCK_LOG.restore-deployments" \
    > "$MOCK_LOG.restore-deployments.next"
  mv "$MOCK_LOG.restore-deployments.next" "$MOCK_LOG.restore-deployments"
  run bash .scripts/production-k3d.sh release-recovery-reopen \
    "$VALUES" "$STATE" "$ARTIFACT" "OPEN-RECOVERY-$HOLDER-$revision"
  [ "$status" -ne 0 ]
  [[ $output == *"production workloads are not compatible and ready"* ]]
  cmp "$STATE/backup-state.json" "$MOCK_LOG.interrupted-closeout-state"
  mv "$MOCK_LOG.closeout-deployments-saved" "$MOCK_LOG.restore-deployments"
  cp "$MOCK_LOG.restore-routes" "$MOCK_LOG.closeout-routes-saved"
  jq '.http.routers.graphql.rule="PathPrefix(`/drift`)"' "$MOCK_LOG.restore-routes" \
    > "$MOCK_LOG.restore-routes.next"
  mv "$MOCK_LOG.restore-routes.next" "$MOCK_LOG.restore-routes"
  run bash .scripts/production-k3d.sh release-recovery-reopen \
    "$VALUES" "$STATE" "$ARTIFACT" "OPEN-RECOVERY-$HOLDER-$revision"
  [ "$status" -ne 0 ]
  [[ $output == *"public routes differ from the previous release"* ]]
  cmp "$STATE/backup-state.json" "$MOCK_LOG.interrupted-closeout-state"
  mv "$MOCK_LOG.closeout-routes-saved" "$MOCK_LOG.restore-routes"
  jq '.migrationRecovery.candidateAborted=false' "$STATE/backup-state.json" > "$STATE/backup-state.next"
  mv "$STATE/backup-state.next" "$STATE/backup-state.json"
  run bash .scripts/production-k3d.sh release-recovery-reopen \
    "$VALUES" "$STATE" "$ARTIFACT" "OPEN-RECOVERY-$HOLDER-$revision"
  [ "$status" -ne 0 ]
  [ ! -e "$MOCK_LOG.migration-claim" ]
  cp "$MOCK_LOG.interrupted-closeout-state" "$STATE/backup-state.json"
  run bash .scripts/production-k3d.sh release-migration-status "$VALUES" "$STATE" "$ARTIFACT"
  [ "$status" -eq 0 ]
  [[ $output == *"reconcile already reopened ownership"* ]]
  export MOCK_CLOSEOUT_CLAIM_KILL=true
  run bash .scripts/production-k3d.sh release-recovery-reopen \
    "$VALUES" "$STATE" "$ARTIFACT" "OPEN-RECOVERY-$HOLDER-$revision"
  [ "$status" -eq 137 ]
  kill "$(cat "$MOCK_LOG.latest-forward-pid")"
  cmp "$STATE/backup-state.json" "$MOCK_LOG.interrupted-closeout-state"
  [ -e "$MOCK_LOG.migration-claim" ]
  [ ! -e "$MOCK_LOG.lease" ]
  export MOCK_CLOSEOUT_CLAIM_KILL=false
  closeout_holder=$(jq -er .spec.holderIdentity "$MOCK_LOG.migration-claim")
  run bash .scripts/production-k3d.sh release-migration-status "$VALUES" "$STATE" "$ARTIFACT"
  [ "$status" -eq 0 ]
  [[ $output == *"RECOVER-$closeout_holder"* ]]
  run bash .scripts/production-k3d.sh release-migration-recover-claim \
    "$VALUES" "$STATE" "$ARTIFACT" "$closeout_holder" "RECOVER-$closeout_holder"
  [ "$status" -eq 0 ]
  [ ! -e "$MOCK_LOG.migration-claim" ]
  run bash .scripts/production-k3d.sh release-recovery-reopen \
    "$VALUES" "$STATE" "$ARTIFACT" "OPEN-RECOVERY-$HOLDER-$revision"
  [ "$status" -eq 0 ]
  [[ $output == *"no application or storage changes were made"* ]]
  jq -e '.migrationRecovery.ownershipReleasedAt | type == "string"' "$STATE/backup-state.json" > /dev/null
  [ ! -e "$MOCK_LOG.lease" ]
  [ ! -e "$MOCK_LOG.migration-claim" ]
  cp "$MOCK_LOG.terminal-lease" "$MOCK_LOG.lease"
  run bash .scripts/production-k3d.sh release-recovery-reopen \
    "$VALUES" "$STATE" "$ARTIFACT" "OPEN-RECOVERY-$HOLDER-$revision"
  [ "$status" -eq 0 ]
  [ ! -e "$MOCK_LOG.lease" ]
  [ ! -e "$MOCK_LOG.migration-claim" ]
  sed -n "$((closeout_calls + 1)),\$p" "$MOCK_LOG" > "$MOCK_LOG.closeout-only"
  run ! grep -Eq 'restore-volume|delete pvc|scale deployment|set env deployment|patch service|apply -f|create secret' \
    "$MOCK_LOG.closeout-only"
  python3 - "$STATE" "$MOCK_LOG.interrupted-closeout-state" << 'PY'
import importlib.util, json, pathlib, shutil, sys

spec = importlib.util.spec_from_file_location("upload", "provisioning/files/backup-upload.py")
upload = importlib.util.module_from_spec(spec)
spec.loader.exec_module(upload)
state = pathlib.Path(sys.argv[1])
directory = pathlib.Path("uploader-closeout").resolve()
directory.mkdir(mode=0o700)
config = {"stateDirectory": str(directory)}
maintenance = directory / "maintenance"
maintenance.mkdir(mode=0o700)
shutil.copyfile(sys.argv[2], maintenance / "backup-state.json")
assert upload.report_status(config)["maintenanceActive"] is True
upload.archive_recovered_maintenance(config)
assert maintenance.exists()
shutil.copyfile(state / "backup-state.json", maintenance / "backup-state.json")
credential = directory / "maintenance.previous-runtime-secret.json"
shutil.copyfile(str(state) + ".previous-runtime-secret.json", credential)
credential.chmod(0o600)
assert upload.report_status(config)["maintenanceActive"] is False
upload.archive_recovered_maintenance(config)
backup_id = json.loads((state / "backup-state.json").read_text())["backupId"]
assert not maintenance.exists()
assert (directory / "maintenance-history" / backup_id / "backup-state.json").exists()
assert (directory / "maintenance-history" / (backup_id + ".previous-runtime-secret.json")).exists()
PY
  local reopened_state
  reopened_state=$(sha256sum "$STATE/backup-state.json" | cut -d ' ' -f 1)
  local reopened_call_count
  reopened_call_count=$(wc -l < "$MOCK_LOG")
  run bash .scripts/production-k3d.sh release-migration-recover \
    "$VALUES" "$STATE" "$CANDIDATE" "$PACKAGE_MANIFEST" "$PACKAGE_ARCHIVE" "$HOLDER" \
    "CLEAR-AND-RESTORE-$HOLDER-$revision-ATTEMPT-4"
  [ "$status" -ne 0 ]
  [ "$reopened_state" = "$(sha256sum "$STATE/backup-state.json" | cut -d ' ' -f 1)" ]
  sed -n "$((reopened_call_count + 1)),\$p" "$MOCK_LOG" > "$MOCK_LOG.reopened-attempt"
  run ! grep -Eq 'create -f .*restore-volume-pod|exec restore-volume-|delete pvc' \
    "$MOCK_LOG.reopened-attempt"
}
