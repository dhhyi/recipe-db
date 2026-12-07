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
  [ -e "$MOCK_LOG.connected-after-shutdown" ]
  [ "$(wc -l < "$MOCK_LOG.transition-patches")" -eq 2 ]
  local last_patch final_list
  last_patch=$(awk '/^patch deployment\// {line=NR} END {print line}' "$MOCK_LOG")
  final_list=$(awk '/^get pods -o json$/ {print NR; exit}' "$MOCK_LOG")
  [ "$last_patch" -lt "$final_list" ]
  jq -e 'length == 3 and all(.[]; .uid | startswith("deployment-"))' \
    "$TRANSITION_WORK/transition-1/original-identities.json"
  jq -s -e '.[0].spec.replicas == 2 and .[0].spec.strategy.type == "Recreate"
    and .[0].spec.strategy.rollingUpdate == null
    and all((.[0].spec.template.spec.containers[], .[0].spec.template.spec.initContainers[]);
      any(.env[]; .name == "MODE" and .value == "backup"))
    and .[1].spec == {replicas:0}' \
    < <(cut -f2- "$MOCK_LOG.transition-patches")
  jq -e '.items[0].spec.template.spec |
    .containers[0].image == "immutable" and
    any(.containers[0].env[]; .name == "UNCHANGED" and .value == "yes") and
    .initContainers[-1].env[0].value == "custom"' "$MOCK_LOG.deployments"
}

@test "backup replacements can be ready while another original workload is still running" {
  export MOCK_TRANSITION_FAULT=overlap
  run_transition
  [ "$status" -eq 0 ]
  jq -e --slurpfile original "$MOCK_LOG.original-pods" '
    [.items[] | select(.metadata.labels["app.kubernetes.io/name"] == "recipes")] as $replacements |
    ($replacements | length) == 2 and
    all($replacements[];
      . as $pod |
      all($original[0].items[]; .metadata.uid != $pod.metadata.uid) and
      .status.conditions[0].status == "True" and
      any(.spec.containers[0].env[]; .name == "MODE" and .value == "backup")) and
    any(.items[];
      . as $pod |
      .metadata.labels["app.kubernetes.io/name"] == "search" and
      any($original[0].items[]; .metadata.uid == $pod.metadata.uid) and
      .status.phase == "Running")
  ' "$MOCK_LOG.overlap-pods"
}

@test "each selected participant receives its desired replicas and consistent backup modes" {
  jq '.items += [(.items[0] |
    .metadata.name="images" |
    .spec.replicas=1 |
    .spec.template.spec.containers[0].name="images" |
    .spec.template.spec.volumes[0].persistentVolumeClaim.claimName="images")]' \
    "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  printf '[{"name":"recipes","replicas":2,"mode":"backup"},{"name":"images","replicas":1,"mode":"backup"},{"name":"search","replicas":0}]\n' \
    > "$TRANSITION_WORK/desired.json"
  printf '{"name":"recipes","pvc":"recipes"}\n{"name":"images","pvc":"images"}\n' \
    > "$TRANSITION_WORK/backup-pvcs.jsonl"
  run_transition
  [ "$status" -eq 0 ]
  local name replicas
  for name in recipes images; do
    replicas=1
    [[ $name != recipes ]] || replicas=2
    awk -F '\t' -v name="$name" '$1 == name {print $2}' "$MOCK_LOG.transition-patches" \
      | jq -s -e --arg name "$name" --argjson replicas "$replicas" '
        . as $patches |
        length == 1 and $patches[0].spec.replicas == $replicas and
        $patches[0].spec.strategy.type == "Recreate" and
        all([$name,"storage-version","storage-version-gate"][]; . as $container |
          any(($patches[0].spec.template.spec.containers[], $patches[0].spec.template.spec.initContainers[]);
            .name == $container and any(.env[]; .name == "MODE" and .value == "backup")))
      '
  done
}

@test "transition rejects an empty list resourceVersion before submission" {
  export MOCK_TRANSITION_RV=
  assert_transition_refused
  [ ! -e "$MOCK_LOG.transition-patches" ]
}

@test "transition switches and proves clean shutdown of a native storage sidecar" {
  jq '.items[0].spec.template.spec |=
    (.containers |= map(select(.name != "storage-version")) |
     .initContainers += [{name:"storage-version",image:"immutable",restartPolicy:"Always",
       env:[{name:"MODE",value:"production"}]}])' "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  run_transition
  [ "$status" -eq 0 ]
  jq -e 'all(.[] | select(.name | startswith("recipes")); .containers |
    index("storage-version") != null)' "$TRANSITION_WORK/transition-1/original-identities.json"
}

@test "transition supports a future PVC owner with only the legacy native storage sidecar" {
  jq '.items[0].metadata.name="future-storage" |
    .items[0].spec.template.spec |=
      (.containers |= map(select(.name != "storage-version") |
        .name="future-storage") |
       .initContainers=[{name:"storage-version",image:"immutable",restartPolicy:"Always",
         env:[{name:"MODE",value:"production"}]}])' "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  printf '[{"name":"future-storage","replicas":2,"mode":"backup"},{"name":"search","replicas":0}]\n' \
    > "$TRANSITION_WORK/desired.json"
  printf '{"name":"future-storage","pvc":"recipes"}\n' > "$TRANSITION_WORK/backup-pvcs.jsonl"
  run_transition
  [ "$status" -eq 0 ]
  awk -F '\t' '$1 == "future-storage" {print $2}' "$MOCK_LOG.transition-patches" \
    | jq -s -e '
      length == 1 and
      ([.[0].spec.template.spec.containers[] | select(.name == "future-storage") |
        .env[] | select(.name == "MODE") | .value] == ["backup"]) and
      ([.[0].spec.template.spec.initContainers[] | select(.name == "storage-version") |
        .env[] | select(.name == "MODE") | .value] == ["backup"]) and
      ([.[0].spec.template.spec.initContainers[] | select(.name == "storage-version-gate")] == [])
    '
}

@test "transition rejects an unclean native sidecar that started after the initial list" {
  jq '.items[0].spec.template.spec |=
    (.containers |= map(select(.name != "storage-version")) |
     .initContainers += [{name:"storage-version",image:"immutable",restartPolicy:"Always",
       env:[{name:"MODE",value:"production"}]}])' "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  export MOCK_TRANSITION_FAULT=late-sidecar
  assert_transition_refused
}

@test "transition refuses an untracked production pod created after the initial list" {
  export MOCK_TRANSITION_FAULT=late-production-pod
  assert_transition_refused
}

@test "transition accepts an untracked replacement in the intended mode" {
  export MOCK_TRANSITION_FAULT=replacement-pod
  run_transition
  [ "$status" -eq 0 ]
}

@test "transition requires clean terminal evidence for an original running ephemeral container" {
  export MOCK_TRANSITION_FAULT=old-ephemeral
  assert_transition_refused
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
@test "transition rejects a clean watch EOF after all shutdown events" {
  export MOCK_TRANSITION_FAULT=clean-eof
  assert_transition_refused
}
@test "already-stopped workloads converge while watching for late pods" {
  jq '.items[].spec.replicas=0' "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  run_transition
  [ "$status" -eq 0 ]
  [ -e "$MOCK_LOG.watch-pid" ]
  jq -e 'length == 0' "$TRANSITION_WORK/transition-1/original-identities.json"
}
@test "already-stopped workloads still require final convergence" {
  jq '.items[].spec.replicas=0' "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  export MOCK_TRANSITION_FAULT=stale
  assert_transition_refused
  [ -e "$MOCK_LOG.watch-pid" ]
}

@test "selective recovery stop skips zero replicas and stops running workloads" {
  export MOCK_SELECTIVE_STOP=true MOCK_TRANSITION_PVCS=""
  jq '(.items[] | select(.metadata.name == "search").spec.replicas)=0' \
    "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  printf '[{"name":"recipes","replicas":0},{"name":"search","replicas":0}]\n' > "$TRANSITION_WORK/desired.json"
  run_transition
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$MOCK_LOG.transition-patches")" -eq 1 ]
  grep -q '^recipes	' "$MOCK_LOG.transition-patches"
  jq -e 'length == 2' "$TRANSITION_WORK/transition-1/original-identities.json"
  jq -s -e 'length == 2 and all(.[]; .spec.replicas == 0)' "$TRANSITION_WORK/transition-1/submitted.jsonl"
}

@test "selective recovery stop watches and verifies an entirely stopped set without patches" {
  export MOCK_SELECTIVE_STOP=true MOCK_TRANSITION_PVCS=""
  jq '.items[].spec.replicas=0' "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  printf '[{"name":"recipes","replicas":0},{"name":"search","replicas":0}]\n' > "$TRANSITION_WORK/desired.json"
  run_transition
  [ "$status" -eq 0 ]
  [ ! -e "$MOCK_LOG.transition-patches" ]
  [ -e "$MOCK_LOG.watch-pid" ]
  jq -e 'length == 0' "$TRANSITION_WORK/transition-1/original-identities.json"
  grep -q '^get pods -o json$' "$MOCK_LOG"
}

@test "selective recovery stop fails on a partial submission" {
  export MOCK_SELECTIVE_STOP=true MOCK_TRANSITION_PVCS=""
  printf '[{"name":"recipes","replicas":0},{"name":"search","replicas":0}]\n' > "$TRANSITION_WORK/desired.json"
  export MOCK_TRANSITION_FAULT=partial
  assert_transition_refused
  [ "$(wc -l < "$MOCK_LOG.transition-patches")" -eq 1 ]
}

@test "selective recovery stop rejects an API error after skipping every patch" {
  export MOCK_SELECTIVE_STOP=true MOCK_TRANSITION_PVCS="" MOCK_TRANSITION_FAULT=final-api-error
  jq '.items[].spec.replicas=0' "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  printf '[{"name":"recipes","replicas":0},{"name":"search","replicas":0}]\n' > "$TRANSITION_WORK/desired.json"
  assert_transition_refused
  [ ! -e "$MOCK_LOG.transition-patches" ]
}

@test "selective recovery stop rejects non-convergence after skipping every patch" {
  export MOCK_SELECTIVE_STOP=true MOCK_TRANSITION_PVCS="" MOCK_TRANSITION_FAULT=stale
  jq '.items[].spec.replicas=0' "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  printf '[{"name":"recipes","replicas":0},{"name":"search","replicas":0}]\n' > "$TRANSITION_WORK/desired.json"
  assert_transition_refused
  [ ! -e "$MOCK_LOG.transition-patches" ]
}

@test "selective recovery stop requires termination evidence" {
  export MOCK_SELECTIVE_STOP=true MOCK_TRANSITION_PVCS="" MOCK_TRANSITION_FAULT=missing-evidence
  printf '[{"name":"recipes","replicas":0},{"name":"search","replicas":0}]\n' > "$TRANSITION_WORK/desired.json"
  assert_transition_refused
}

@test "selective recovery stop requires clean evidence for a terminating Pod of a zero replica Deployment" {
  export MOCK_SELECTIVE_STOP=true MOCK_TRANSITION_PVCS="" MOCK_LINGERING_POD=clean
  jq '(.items[] | select(.metadata.name == "search").spec.replicas)=0' \
    "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  printf '[{"name":"recipes","replicas":0},{"name":"search","replicas":0}]\n' > "$TRANSITION_WORK/desired.json"
  run_transition
  [ "$status" -eq 0 ]
  jq -e 'any(.[]; .uid == "search-terminating")' "$TRANSITION_WORK/transition-1/original-identities.json"
  [ "$(wc -l < "$MOCK_LOG.transition-patches")" -eq 1 ]
}

@test "selective recovery stop rejects missing evidence for a terminating Pod of a zero replica Deployment" {
  export MOCK_SELECTIVE_STOP=true MOCK_TRANSITION_PVCS="" MOCK_LINGERING_POD=missing
  jq '(.items[] | select(.metadata.name == "search").spec.replicas)=0' \
    "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  printf '[{"name":"recipes","replicas":0},{"name":"search","replicas":0}]\n' > "$TRANSITION_WORK/desired.json"
  run_transition
  [ "$status" -ne 0 ]
  [[ $output == *"termination evidence is missing"* ]]
}

@test "transition rejects malformed complete watch events" {
  export MOCK_TRANSITION_FAULT=malformed
  assert_transition_refused
}
@test "transition rejects a naturally ended watch with a truncated event" {
  export MOCK_TRANSITION_FAULT=truncated-eof
  assert_transition_refused
}
@test "transition refuses cancellation during a partial late Pod event" {
  export MOCK_TRANSITION_FAULT=cancelled-partial
  run_transition
  [ "$status" -ne 0 ]
  [[ $output == *"Pod watch ended with an incomplete event"* ]]
}
@test "transition refuses cancellation with an unknown partial event type" {
  export MOCK_TRANSITION_FAULT=cancelled-unknown
  assert_transition_refused
}
@test "transition refuses cancellation during an identifiable partial ERROR event" {
  export MOCK_TRANSITION_FAULT=cancelled-error
  assert_transition_refused
}
@test "transition rejects a successful API response with an unexpected template" {
  export MOCK_TRANSITION_FAULT=corrupt-response
  assert_transition_refused
}
@test "transition uses optimistic UID and resourceVersion preconditions against concurrent updates" {
  export MOCK_TRANSITION_FAULT=cas
  assert_transition_refused
  jq -e '.items[0].spec.template.spec.containers[0].env[0].value == "production"' \
    "$MOCK_LOG.deployments"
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

@test "transition rejects an initial Kubernetes list failure without mutating workloads" {
  export MOCK_TRANSITION_FAULT=initial-api-error
  assert_transition_refused
  [ ! -e "$MOCK_LOG.transition-patches" ]
}

@test "successful transition bounds cleanup when its watcher ignores TERM" {
  export MOCK_TRANSITION_FAULT=ignores-term
  local started=$SECONDS
  run_transition
  [ "$status" -eq 0 ]
  [ "$((SECONDS - started))" -le 7 ]
  run kill -0 "$(cat "$MOCK_LOG.watch-pid")"
  [ "$status" -ne 0 ]
}

@test "TERM interruption reaps the transition watcher within its cleanup bound" {
  export MOCK_TRANSITION_FAULT=missing-evidence
  run bash -c '
    bash "$TRANSITION_WORK/harness.sh" &
    transition_pid=$!
    deadline=$((SECONDS + 3))
    until [[ -e $MOCK_LOG.watch-started ]]; do
      if ((SECONDS >= deadline)); then kill -TERM "$transition_pid"; wait "$transition_pid"; exit 99; fi
      sleep 0.02
    done
    kill -TERM "$transition_pid"
    wait "$transition_pid"
  '
  [ "$status" -eq 143 ]
  run kill -0 "$(cat "$MOCK_LOG.watch-pid")"
  [ "$status" -ne 0 ]
}

@test "INT interruption reaps the transition watcher within its cleanup bound" {
  export MOCK_TRANSITION_FAULT=missing-evidence
  run python3 - << 'PY'
import os
import pathlib
import signal
import subprocess
import sys
import time

process = subprocess.Popen(["bash", os.environ["TRANSITION_WORK"] + "/harness.sh"])
deadline = time.monotonic() + 3
watch_started = pathlib.Path(os.environ["MOCK_LOG"] + ".watch-started")
while not watch_started.exists():
    if time.monotonic() >= deadline:
        process.kill()
        process.wait()
        sys.exit(99)
    time.sleep(0.02)
process.send_signal(signal.SIGINT)
sys.exit(process.wait(timeout=5))
PY
  [ "$status" -eq 130 ]
  run kill -0 "$(cat "$MOCK_LOG.watch-pid")"
  [ "$status" -ne 0 ]
}
