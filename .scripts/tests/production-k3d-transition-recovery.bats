#!/usr/bin/env bats
# shellcheck disable=SC2030,SC2031,SC2153,SC2154
load production-k3d-setup

assert_original_evidence_failure() {
  local fault=$1 unsafe=$2 snapshot="$FIXTURE_ROOT/backups/original-$1-$2"
  export MOCK_BACKUP=true MOCK_TRANSITION_ORIGINAL_FAULT="$fault" MOCK_RECOVERY_FAIL="$unsafe"
  jq '.timeoutSeconds=3' "$VALUES" > values.next
  mv values.next "$VALUES"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [ -e "$MOCK_LOG.original-fault" ]
  [ ! -e "$snapshot/manifest.json" ]
  run ! grep -Eq 'backup-cleanup-job|copy-pod.json' "$MOCK_LOG"
  if [[ $unsafe == true ]]; then
    [ -e "$MOCK_LOG.lease" ]
    jq -e '.status == "recovery-required" and .phase == "recovery-required"' \
      "$snapshot/backup-state.json"
  else
    [ ! -e "$MOCK_LOG.lease" ]
    jq -e '.status == "failed" and .phase == "safely-recovered"' "$snapshot/backup-state.json"
    grep -q 'patch deployment/recipes .*"replicas":0' "$MOCK_LOG"
    grep -q 'set env deployment/graphql MODE=production' "$MOCK_LOG"
  fi
}

@test "missing original evidence fails backup even after independently proven recovery" {
  assert_original_evidence_failure missing false
}

@test "unclean original evidence fails backup even after independently proven recovery" {
  assert_original_evidence_failure unclean false
}

@test "missing original evidence and unsafe recovery retain the blocked operation" {
  assert_original_evidence_failure missing true
}

@test "unclean original evidence and unsafe recovery retain the blocked operation" {
  assert_original_evidence_failure unclean true
}

@test "read-only maintenance capture failure retains its handoff without cleanup or archives" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/maintenance"
  run bash .scripts/production-k3d.sh maintenance-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  export MOCK_TRANSITION_PATCH_FAIL=recipes
  run bash .scripts/production-k3d.sh backup-capture "$VALUES" "$snapshot"
  [ "$status" -ne 0 ]
  [ -e "$MOCK_LOG.transition-patch-failed" ]
  [ ! -e "$snapshot/manifest.json" ]
  [ -e "$MOCK_LOG.lease" ]
  jq -e '.status == "recovery-required"' "$snapshot/backup-state.json"
  run ! grep -Eq 'backup-cleanup-job|copy-pod.json' "$MOCK_LOG"
  jq -e '.items[] | select(.metadata.name == "graphql") |
    any(.spec.template.spec.containers[].env[]?;
      .name == "MODE" and .value == "backup")' "$MOCK_LOG.deployments"
}

@test "release template drift during the GraphQL barrier cannot authorize cleanup or capture" {
  export MOCK_BACKUP=true MOCK_TRANSITION_ANCHOR_DRIFT=true
  local snapshot="$FIXTURE_ROOT/backups/barrier-drift"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [ -e "$MOCK_LOG.anchor-drift" ]
  [ ! -e "$snapshot/manifest.json" ]
  run ! grep -Eq 'backup-cleanup-job|copy-pod.json' "$MOCK_LOG"
  [ -e "$MOCK_LOG.lease" ]
  jq -e '.status == "recovery-required"' "$snapshot/backup-state.json"
}

@test "failed partial backup transition recovers production but never cleans or captures" {
  export MOCK_BACKUP=true MOCK_TRANSITION_PATCH_FAIL=recipes
  local snapshot="$FIXTURE_ROOT/backups/transition-recovered"
  jq '.timeoutSeconds=2' "$VALUES" > values.next
  mv values.next "$VALUES"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [ ! -e "$snapshot/manifest.json" ]
  [ ! -e "$MOCK_LOG.lease" ]
  jq -e '.status == "failed" and .phase == "safely-recovered"' \
    "$snapshot/backup-state.json"
  run ! grep -Eq 'backup-cleanup-job|copy-pod.json' "$MOCK_LOG"
  jq -e 'all(.items[]; .spec.replicas == 1) and
    all(.items[] | select(.metadata.name == "recipes" or .metadata.name == "images"
      or .metadata.name == "tags" or .metadata.name == "graphql");
      all(.spec.template.spec.containers[].env[]? | select(.name == "MODE");
        .value == "production"))' "$MOCK_LOG.deployments"
  local stop restore reopen
  stop=$(grep -n 'patch deployment/recipes .*"replicas":0' "$MOCK_LOG" | head -1 | cut -d: -f1)
  restore=$(grep -n 'patch deployment/recipes .*"value":"production"' "$MOCK_LOG" | head -1 | cut -d: -f1)
  reopen=$(grep -n 'set env deployment/graphql MODE=production' "$MOCK_LOG" | head -1 | cut -d: -f1)
  [ "$stop" -lt "$restore" ]
  [ "$restore" -lt "$reopen" ]
}

@test "unconverged rollout and extra PVC user prevent cleanup and capture" {
  local fault snapshot
  for fault in stalled pvc-user; do
    export MOCK_BACKUP=true MOCK_CONVERGENCE_FAULT="$fault"
    snapshot="$FIXTURE_ROOT/backups/convergence-$fault"
    rm -f "$MOCK_LOG.convergence-observed"
    jq '.timeoutSeconds=5' "$VALUES" > values.next
    mv values.next "$VALUES"
    run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
    [ "$status" -ne 0 ]
    [ -e "$MOCK_LOG.convergence-observed" ]
    [[ $output == *"workload or PVC users did not converge"* ]]
    [ ! -e "$snapshot/manifest.json" ]
    [ ! -e "$MOCK_LOG.lease" ]
    jq -e '.status == "failed" and .phase == "safely-recovered"' \
      "$snapshot/backup-state.json"
    run ! grep -Eq 'backup-cleanup-job|copy-pod.json' "$MOCK_LOG"
  done
}

@test "failed transition and failed automatic recovery retain the barrier Lease and actionable state" {
  export MOCK_BACKUP=true MOCK_TRANSITION_PATCH_FAIL=recipes MOCK_RECOVERY_FAIL=true
  local snapshot="$FIXTURE_ROOT/backups/transition-unsafe"
  jq '.timeoutSeconds=2' "$VALUES" > values.next
  mv values.next "$VALUES"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [ ! -e "$snapshot/manifest.json" ]
  [ -e "$MOCK_LOG.lease" ]
  jq -e '.status == "recovery-required" and .phase == "recovery-required"' \
    "$snapshot/backup-state.json"
  jq -e '.metadata.annotations["recipe-db/phase"] == "recovery-required"' "$MOCK_LOG.lease"
  run ! grep -Eq 'backup-cleanup-job|copy-pod.json' "$MOCK_LOG"
  jq -e '.items[] | select(.metadata.name == "graphql") |
    any(.spec.template.spec.containers[].env[]?;
      .name == "MODE" and .value == "backup")' "$MOCK_LOG.deployments"
}

@test "partial post-cleanup stop remains a failed backup after successful recovery" {
  export MOCK_BACKUP=true MOCK_CAPTURE_PATCH_FAIL=images
  local snapshot="$FIXTURE_ROOT/backups/stop-partial"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [ -e "$MOCK_LOG.cleaned" ]
  [ -e "$MOCK_LOG.capture-patch-failed" ]
  awk '/wait --for=condition=complete job\/backup-cleanup/ {cleaned=1}
    cleaned && /patch deployment\/recipes .*"replicas":0/ {stopped=1}
    cleaned && /patch deployment\/images .*"replicas":0/ {exit !stopped}
    END {if (!stopped) exit 1}' "$MOCK_LOG"
  [ ! -e "$snapshot/manifest.json" ]
  run ! grep -q 'create -f .*copy-pod.json' "$MOCK_LOG"
  [ ! -e "$MOCK_LOG.lease" ]
  jq -e '.status == "failed" and .phase == "safely-recovered"' "$snapshot/backup-state.json"
  grep -q 'set env deployment/graphql MODE=production' "$MOCK_LOG"
}

@test "missing post-cleanup stop evidence cannot be replaced by successful recovery evidence" {
  export MOCK_BACKUP=true MOCK_CAPTURE_MISSING_EVIDENCE=true
  local snapshot="$FIXTURE_ROOT/backups/stop-missing"
  jq '.timeoutSeconds=3' "$VALUES" > values.next
  mv values.next "$VALUES"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [ -e "$MOCK_LOG.cleaned" ]
  [ -e "$MOCK_LOG.capture-evidence-missing" ]
  [ ! -e "$snapshot/manifest.json" ]
  run ! grep -q 'create -f .*copy-pod.json' "$MOCK_LOG"
  [ ! -e "$MOCK_LOG.lease" ]
  jq -e '.status == "failed" and .phase == "safely-recovered"' "$snapshot/backup-state.json"
}

@test "failed post-cleanup stop and recovery retain the barrier Lease and recovery state" {
  export MOCK_BACKUP=true MOCK_CAPTURE_PATCH_FAIL=images MOCK_RECOVERY_FAIL=true
  local snapshot="$FIXTURE_ROOT/backups/stop-recovery-failed"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [ -e "$MOCK_LOG.cleaned" ]
  [ -e "$MOCK_LOG.capture-patch-failed" ]
  [ ! -e "$snapshot/manifest.json" ]
  run ! grep -q 'create -f .*copy-pod.json' "$MOCK_LOG"
  jq -e '.status == "recovery-required" and .phase == "recovery-required"' "$snapshot/backup-state.json"
  jq -e '.metadata.annotations["recipe-db/phase"] == "recovery-required"' "$MOCK_LOG.lease"
  jq -e '.items[] | select(.metadata.name == "graphql") |
    any(.spec.template.spec.containers[].env[]?; .name == "MODE" and .value == "backup")' "$MOCK_LOG.deployments"
}

@test "maintenance capture retains its barrier and Lease after a partial post-cleanup stop" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/maintenance-stop"
  run bash .scripts/production-k3d.sh maintenance-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  export MOCK_CAPTURE_PATCH_FAIL=images
  run bash .scripts/production-k3d.sh backup-capture "$VALUES" "$snapshot"
  [ "$status" -ne 0 ]
  [ -e "$MOCK_LOG.cleaned" ]
  [ -e "$MOCK_LOG.capture-patch-failed" ]
  [ ! -e "$snapshot/manifest.json" ]
  run ! grep -q 'create -f .*copy-pod.json' "$MOCK_LOG"
  [ -e "$MOCK_LOG.lease" ]
  jq -e '.status == "recovery-required"' "$snapshot/backup-state.json"
  jq -e '.items[] | select(.metadata.name == "graphql") |
    any(.spec.template.spec.containers[].env[]?; .name == "MODE" and .value == "backup")' "$MOCK_LOG.deployments"
}

@test "post-cleanup stop submits all selected workloads before checking convergence" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/stop-submission"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  [ -f "$snapshot/manifest.json" ]
  awk '
    /wait --for=condition=complete job\/backup-cleanup/ {cleaned=1; next}
    cleaned && /get pods -o json/ {exit}
    cleaned && /patch deployment\/.*"replicas":0/ {
      name=$0; sub(/^.*patch deployment\//,"",name); sub(/ .*/,"",name); seen[name]++
      count++
      next
    }
    cleaned && count > 0 && count < 5 && / (get|wait|rollout|scale) / {exit 1}
    END {
      split("recipes images tags search browse", names)
      for (i in names) if (seen[names[i]] != 1) exit 1
      if (length(seen) != 5) exit 1
    }' "$MOCK_LOG"
}

@test "remaining selected PVC users after post-cleanup stop prohibit capture" {
  export MOCK_BACKUP=true MOCK_CAPTURE_PVC_USER=true
  local snapshot="$FIXTURE_ROOT/backups/stop-pvc-user"
  jq '.timeoutSeconds=3' "$VALUES" > values.next
  mv values.next "$VALUES"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [ -e "$MOCK_LOG.cleaned" ]
  [ -e "$MOCK_LOG.capture-pvc-observed" ]
  [[ $output == *"selected PVCs are still mounted by Pods"* ]]
  [ ! -e "$snapshot/manifest.json" ]
  run ! grep -q 'create -f .*copy-pod.json' "$MOCK_LOG"
}
