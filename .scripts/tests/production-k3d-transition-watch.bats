#!/usr/bin/env bats
# shellcheck disable=SC2030,SC2031,SC2153,SC2154
load production-k3d-transition-setup

@test "transition watches the original list RV before atomic patches and accepts immediate shutdown" {
  export MOCK_TRANSITION_FAULT=delayed-watch
  jq '.items[0].spec.strategy={type:"RollingUpdate",
    rollingUpdate:{maxSurge:"25%",maxUnavailable:"25%"}}' "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  run_transition
  [ "$status" -eq 0 ]
  grep -q 'resourceVersion=41' "$MOCK_LOG"
  [ "$(wc -l < "$MOCK_LOG.transition-patches")" -eq 2 ]
  jq -s -e '.[0].spec.replicas == 2 and .[0].spec.strategy.type == "Recreate"
    and .[0].spec.strategy.rollingUpdate == null
    and all((.[0].spec.template.spec.containers[], .[0].spec.template.spec.initContainers[]);
      any(.env[]; .name == "MODE" and .value == "backup"))
    and .[1] == {spec:{replicas:0}}' \
    < <(cut -f2- "$MOCK_LOG.transition-patches")
  jq -e '.items[0].spec.template.spec |
    .containers[0].image == "immutable" and
    any(.containers[0].env[]; .name == "UNCHANGED" and .value == "yes") and
    .initContainers[-1].env[0].value == "custom"' "$MOCK_LOG.deployments"
}

@test "transition rejects an empty list resourceVersion before submission" {
  export MOCK_TRANSITION_RV=
  assert_transition_refused
  [ ! -e "$MOCK_LOG.transition-patches" ]
}

@test "transition switches and proves clean shutdown of a native storage sidecar" {
  jq '.items[0].spec.template.spec |=
    (.containers |= map(select(.name != "storage-version")) |
     .initContainers += [{name:"storage-version",restartPolicy:"Always",
       env:[{name:"MODE",value:"production"}]}])' "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  run_transition
  [ "$status" -eq 0 ]
  jq -e 'all(.[] | select(.name | startswith("recipes")); .containers |
    index("storage-version") != null)' "$TRANSITION_WORK/transition-1/original-identities.json"
}

@test "transition fails closed on expired watch history" {
  export MOCK_TRANSITION_FAULT=history
  assert_transition_refused
}

@test "transition fails closed on Kubernetes watch ERROR" {
  export MOCK_TRANSITION_FAULT=watch-error
  assert_transition_refused
}

@test "transition fails closed when the watch connection exits" {
  export MOCK_TRANSITION_FAULT=disconnected
  assert_transition_refused
}

@test "transition bounds missing original shutdown evidence and reaps its watcher" {
  export MOCK_TRANSITION_FAULT=missing-evidence
  assert_transition_refused
}

@test "transition rejects a force-killed original container" {
  export MOCK_TRANSITION_FAULT=unclean
  assert_transition_refused
}

@test "transition rejects evidence omitting an original application container" {
  export MOCK_TRANSITION_FAULT=incomplete-evidence
  assert_transition_refused
}

@test "transition records a partial submission as failure rather than waiting for success" {
  export MOCK_TRANSITION_FAULT=partial
  assert_transition_refused
  [ "$(wc -l < "$MOCK_LOG.transition-patches")" -eq 1 ]
}
