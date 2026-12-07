#!/usr/bin/env bats
# shellcheck disable=SC2030,SC2031,SC2153,SC2154
load production-k3d-transition-setup

@test "transition restores a saved application mode with production storage containers" {
  export MOCK_TRANSITION_PVCS=""
  printf '[{"name":"recipes","replicas":2,"mode":"preview","storageMode":"production"},
    {"name":"search","replicas":0}]\n' > "$TRANSITION_WORK/desired.json"
  run_transition
  [ "$status" -eq 0 ]
  jq -e '.items[] | select(.metadata.name == "recipes") |
    ([.spec.template.spec.containers[] | select(.name == "recipes").env[] |
      select(.name == "MODE").value] == ["preview"]) and
    ([.spec.template.spec.containers[], .spec.template.spec.initContainers[] |
      select(.name == "storage-version" or .name == "storage-version-gate").env[] |
      select(.name == "MODE").value] == ["production","production"])' "$MOCK_LOG.deployments"
}

@test "transition rejects stale observed generation despite ready replica counts" {
  export MOCK_TRANSITION_FAULT=stale
  assert_transition_refused
}
@test "transition rejects a stalled rollout" {
  export MOCK_TRANSITION_FAULT=stalled
  assert_transition_refused
}
@test "transition rejects ProgressDeadlineExceeded even when replica counts look ready" {
  export MOCK_TRANSITION_FAULT=failed-rollout
  assert_transition_refused
}
@test "transition rejects an original Pod remaining in the final snapshot" {
  export MOCK_TRANSITION_FAULT=original
  assert_transition_refused
}
@test "transition rejects a terminating final Pod" {
  export MOCK_TRANSITION_FAULT=terminating
  assert_transition_refused
}
@test "transition rejects a Pod outside the submitted ReplicaSet ownership chain" {
  export MOCK_TRANSITION_FAULT=wrong-owner
  assert_transition_refused
}
@test "transition rejects a ReplicaSet owned by a different Deployment UID" {
  export MOCK_TRANSITION_FAULT=wrong-deployment
  assert_transition_refused
}
@test "transition rejects a ReplicaSet from an older template" {
  export MOCK_TRANSITION_FAULT=wrong-template
  assert_transition_refused
}
@test "transition rejects missing final replicas" {
  export MOCK_TRANSITION_FAULT=missing
  assert_transition_refused
}
@test "transition rejects a ready replacement that does not use its selected PVC" {
  jq '.items[0].spec.template.spec.volumes[0].persistentVolumeClaim.claimName="other"' \
    "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  run_transition
  [ "$status" -ne 0 ]
}
@test "transition rejects extra final replicas" {
  export MOCK_TRANSITION_FAULT=extra
  assert_transition_refused
}
@test "transition rejects wrong final application mode" {
  export MOCK_TRANSITION_FAULT=wrong-mode
  assert_transition_refused
}
@test "transition rejects unready final Pods" {
  export MOCK_TRANSITION_FAULT=not-ready
  assert_transition_refused
}
@test "transition rejects unrelated users of a selected PVC" {
  export MOCK_TRANSITION_FAULT=pvc-user
  assert_transition_refused
}
@test "transition fails closed on a final Kubernetes API failure" {
  export MOCK_TRANSITION_FAULT=final-api-error
  assert_transition_refused
}
@test "transition rejects container drift outside image name and mode" {
  export MOCK_TRANSITION_FAULT=container-drift
  assert_transition_refused
}
@test "transition rejects an otherwise correctly owned ready Pod with an ephemeral writer" {
  export MOCK_TRANSITION_FAULT=ephemeral
  assert_transition_refused
}
@test "transition refuses a final API check that completes after its deadline" {
  export MOCK_TRANSITION_FAULT=deadline
  assert_transition_refused
}
@test "anchored transition accepts the unchanged ready GraphQL backup barrier" {
  prepare_anchored_transition
  run_transition
  [ "$status" -eq 0 ]
}
@test "anchored transition rejects a reopened GraphQL barrier before submission" {
  prepare_anchored_transition
  export MOCK_TRANSITION_FAULT=barrier-entry-mode
  assert_transition_refused
  [ ! -e "$MOCK_LOG.transition-patches" ]
}
@test "anchored transition rejects changed GraphQL replicas before submission" {
  prepare_anchored_transition
  export MOCK_TRANSITION_FAULT=barrier-entry-count
  assert_transition_refused
  [ ! -e "$MOCK_LOG.transition-patches" ]
}
@test "anchored transition rejects a reopened GraphQL barrier during final verification" {
  prepare_anchored_transition
  export MOCK_TRANSITION_FAULT=barrier-final-mode
  assert_transition_refused
  [ -e "$MOCK_LOG.transition-patches" ]
}
@test "anchored transition rejects changed GraphQL replicas during final verification" {
  prepare_anchored_transition
  export MOCK_TRANSITION_FAULT=barrier-final-count
  assert_transition_refused
  [ -e "$MOCK_LOG.transition-patches" ]
}
@test "anchored transition rejects a stale GraphQL rollout during final verification" {
  prepare_anchored_transition
  export MOCK_TRANSITION_FAULT=barrier-final-generation
  assert_transition_refused
  [ -e "$MOCK_LOG.transition-patches" ]
}
@test "anchored transition rejects a production GraphQL Pod behind a backup template" {
  prepare_anchored_transition
  export MOCK_TRANSITION_FAULT=barrier-final-pod
  assert_transition_refused
  [ -e "$MOCK_LOG.transition-patches" ]
}
