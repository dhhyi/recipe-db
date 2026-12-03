#!/usr/bin/env bats

setup() {
  export CASE_DIR="$BATS_TEST_TMPDIR/case"
  mkdir -p "$CASE_DIR"
  export namespace=recipe-db work="$CASE_DIR" smoke_verifier_timeout=2
  export smoke_verifier_secret=owner-auth smoke_verifier_secret_key=token
  export smoke_verifier_storage_class=local-path
  image="ghcr.io/dhhyi/recipe-db-smoke-test@sha256:$(printf 'a%.0s' {1..64})"
  jq -n --arg image "$image" '{schemaVersion:3,smokeTest:$image}' > "$CASE_DIR/inventory.json"
  source "$BATS_TEST_DIRNAME/../lib/smoke-kubernetes.sh"
}

kube() {
  printf '%s\n' "$*" >> "$CASE_DIR/calls"
  case " $* " in
    *" create -f - "*)
      local body kind
      body=$(cat)
      kind=$(jq -r .kind <<< "$body")
      printf '%s\n' "$body" > "$CASE_DIR/$kind.json"
      if [[ $kind == Pod ]]; then
        printf '{"metadata":{"name":"recovery-pod"}}\n'
      fi ;;
    *" wait --for=condition=complete "*)
      if [[ ${INTERRUPT_JOB:-0} == 1 ]]; then kill -TERM "$BASHPID"; fi
      [[ ${FAIL_JOB:-0} == 0 ]] ;;
    *" wait --for=condition=Ready "*) : ;;
    *" get storageclass "*)
      printf '{"reclaimPolicy":"%s"}\n' "${RECLAIM_POLICY:-Delete}" ;;
    *" logs "*)
      [[ ${FAIL_LOGS:-0} == 0 ]] || return 1
      if [[ ${FAIL_JOB:-0} != 0 ]]; then
        printf 'verifier failed\n'
      elif [[ ${EMPTY_LOGS:-0} == 0 ]]; then
        printf 'NOT EXERCISED: sample\n%s: passed\n' "$(jq -r '.spec.template.spec.containers[0].args[0]' "$CASE_DIR/Job.json")"
      fi ;;
    *" get pods "*)
      printf '%s\n' '{"items":[{"spec":{"nodeName":"test-node"},"status":{"phase":"Failed"}}]}' ;;
    *" exec "*)
      if [[ $* == *'pathlib.Path'* ]]; then
        printf '%s\n' "${NEXT_STATE:-absent}"
      else
        [[ ${FAIL_COPY:-0} == 0 ]] || return 1
        printf '%s\n' '{"opaque":"incremental state"}'
      fi ;;
    *" delete "*) : ;;
    *) return 1 ;;
  esac
}

@test "absent image is unavailable but malformed declarations are errors" {
  printf '{"schemaVersion":2}\n' > "$CASE_DIR/old.json"
  run smoke_verifier_run "$CASE_DIR/old.json" read-only ""
  [ "$status" -eq 2 ]
  [[ $output == *"not exercised"* ]]
  [ ! -e "$CASE_DIR/calls" ]
  printf '{"smokeTest":null}\n' > "$CASE_DIR/bad.json"
  run smoke_verifier_run "$CASE_DIR/bad.json" read-only ""
  [ "$status" -eq 1 ]
  [[ $output == *"malformed"* ]]
  [ ! -e "$CASE_DIR/calls" ]
  printf '{"schemaVersion":3}\n' > "$CASE_DIR/bad.json"
  run smoke_verifier_run "$CASE_DIR/bad.json" seed ""
  [ "$status" -eq 1 ]
  run smoke_verifier_run "$CASE_DIR/old.json" seed ""
  [ "$status" -eq 2 ]
}

@test "successful read-write uses its own PVC and cleans up without copying a manifest" {
  run smoke_verifier_run "$CASE_DIR/inventory.json" read-write "$CASE_DIR/write.json"
  [ "$status" -eq 0 ]
  [ ! -e "$CASE_DIR/write.json" ]
  jq -e '.spec.template.spec.containers[0] |
    .args == ["read-write","--manifest","/output/manifest.json"] and
    any(.env[]; .name == "SMOKE_OWNER_TOKEN" and .valueFrom.secretKeyRef.name == "owner-auth")' "$CASE_DIR/Job.json"
  grep -q 'delete pvc/' "$CASE_DIR/calls"
  grep -q 'delete job/' "$CASE_DIR/calls"
  [ ! -e "$CASE_DIR/Pod.json" ]
}

@test "retained storage classes are rejected before creating resources" {
  export RECLAIM_POLICY=Retain
  run smoke_verifier_run "$CASE_DIR/inventory.json" seed "$CASE_DIR/seed.json"
  [ "$status" -eq 1 ]
  [ ! -e "$CASE_DIR/PersistentVolumeClaim.json" ]
  [ ! -e "$CASE_DIR/Job.json" ]
}

@test "read-only uses the release image and never receives owner Secret" {
  printf '{"opaque":"unchanged"}\n' > "$CASE_DIR/input.json"
  run smoke_verifier_run "$CASE_DIR/inventory.json" read-only "$CASE_DIR/input.json"
  [ "$status" -eq 0 ]
  [[ $output == *"NOT EXERCISED: sample"* ]]
  [ "$(find "$CASE_DIR" -name 'smoke-*.log' | wc -l)" -eq 1 ]
  jq -e --arg image "$image" '
    .spec.template.spec.containers[0] |
    .image == $image and .args == ["read-only","--manifest","/input/manifest.json"] and
    all(.env[]; .name != "SMOKE_OWNER_TOKEN")' "$CASE_DIR/Job.json"
  [ "$(jq -r '.data["manifest.json"]' "$CASE_DIR/ConfigMap.json")" = '{"opaque":"unchanged"}' ]
  grep -q 'delete job/' "$CASE_DIR/calls"
  grep -q 'delete configmap/' "$CASE_DIR/calls"
}

@test "missing successful results or inaccessible logs fail without deleting resources" {
  for failure in EMPTY_LOGS FAIL_LOGS; do
    export "$failure"=1
    rm -f "$CASE_DIR/calls"
    run smoke_verifier_run "$CASE_DIR/inventory.json" read-only ""
    [ "$status" -eq 1 ]
    ! grep -q ' delete ' "$CASE_DIR/calls"
    unset "$failure"
  done
}

@test "successful seed copies output then cleans up the Job recovery Pod and PVC" {
  run smoke_verifier_run "$CASE_DIR/inventory.json" seed "$CASE_DIR/seed.json"
  [ "$status" -eq 0 ]
  jq -e '.spec.template.spec.containers[0] |
    .args == ["seed","--manifest","/output/manifest.json"] and
    any(.env[]; .name == "SMOKE_OWNER_TOKEN" and
      .valueFrom.secretKeyRef == {name:"owner-auth",key:"token"})' "$CASE_DIR/Job.json"
  jq -e '.spec.nodeName == "test-node" and .spec.automountServiceAccountToken == false' "$CASE_DIR/Pod.json"
  [ "$(cat "$CASE_DIR/seed.json")" = '{"opaque":"incremental state"}' ]
  grep -q 'delete pod/recovery-pod' "$CASE_DIR/calls"
  grep -q 'delete job/' "$CASE_DIR/calls"
  grep -q 'delete pvc/' "$CASE_DIR/calls"
}

@test "failed seed and read-write retain resources and recover separate manifests" {
  export FAIL_JOB=1
  for op in seed read-write; do
    rm -f "$CASE_DIR/calls"
    run smoke_verifier_run "$CASE_DIR/inventory.json" "$op" "$CASE_DIR/$op.json"
    [ "$status" -eq 1 ]
    [ "$(cat "$CASE_DIR/$op.json")" = '{"opaque":"incremental state"}' ]
    jq -e --arg op "$op" '.spec.template.spec.containers[0].args == [$op,"--manifest","/output/manifest.json"]' "$CASE_DIR/Job.json"
    ! grep -q ' delete ' "$CASE_DIR/calls"
    [[ $output == *"retained"* ]]
  done
}

@test "interruption retains Job and PVC for explicit later recovery" {
  export INTERRUPT_JOB=1
  run smoke_verifier_run "$CASE_DIR/inventory.json" seed "$CASE_DIR/seed.json"
  [ "$status" -ne 0 ]
  ! grep -q ' delete ' "$CASE_DIR/calls"
  [ -f "$CASE_DIR/PersistentVolumeClaim.json" ]
  job=$(jq -r '.metadata.name' "$CASE_DIR/Job.json")
  unset INTERRUPT_JOB
  export NEXT_STATE=present
  run smoke_verifier_recover "$CASE_DIR/inventory.json" "$job" "$CASE_DIR/recovered.json"
  [ "$status" -eq 0 ]
  [ "$(cat "$CASE_DIR/recovered.json")" = '{"opaque":"incremental state"}' ]
  [ "$(cat "$CASE_DIR/recovered.json.next")" = '{"opaque":"incremental state"}' ]
  ! grep -q ' delete ' "$CASE_DIR/calls"
}

@test "failed manifest copy retains the Job PVC and recovery Pod" {
  export FAIL_JOB=1 FAIL_COPY=1
  run smoke_verifier_run "$CASE_DIR/inventory.json" seed "$CASE_DIR/seed.json"
  [ "$status" -eq 1 ]
  [ -f "$CASE_DIR/Pod.json" ]
  ! grep -q ' delete ' "$CASE_DIR/calls"
}

@test "unseed passes unchanged input and refuses missing credentials" {
  printf '{"opaque":"cleanup"}\n' > "$CASE_DIR/input.json"
  run smoke_verifier_run "$CASE_DIR/inventory.json" unseed "$CASE_DIR/input.json"
  [ "$status" -eq 0 ]
  jq -e '.spec.template.spec.containers[0].args == ["unseed","--manifest","/input/manifest.json"]' "$CASE_DIR/Job.json"
  [ "$(jq -r '.data["manifest.json"]' "$CASE_DIR/ConfigMap.json")" = '{"opaque":"cleanup"}' ]
  run smoke_verifier_run "$CASE_DIR/inventory.json" unseed "$CASE_DIR/input.json"
  [ "$status" -eq 0 ]
  smoke_verifier_secret=
  rm "$CASE_DIR/calls"
  run smoke_verifier_run "$CASE_DIR/inventory.json" unseed "$CASE_DIR/input.json"
  [ "$status" -eq 1 ]
  [ ! -e "$CASE_DIR/calls" ]
}
