#!/usr/bin/env bats
# shellcheck disable=SC2030,SC2031

setup() {
  bats_require_minimum_version 1.5.0
  export CASE_DIR="$BATS_TEST_TMPDIR/case"
  mkdir -p "$CASE_DIR"
  export namespace=recipe-db work="$CASE_DIR" smoke_verifier_timeout=2
  export smoke_verifier_secret=owner-auth smoke_verifier_secret_key=token
  export smoke_verifier_storage_class=local-path
  image="ghcr.io/dhhyi/recipe-db-smoke-test@sha256:$(printf 'a%.0s' {1..64})"
  jq -n --arg image "$image" '{schemaVersion:3,smokeTest:$image}' > "$CASE_DIR/inventory.json"
  # shellcheck disable=SC1091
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
      fi
      ;;
    *" wait --for=condition=complete "*)
      if [[ ${INTERRUPT_JOB:-0} == 1 ]]; then kill -TERM "$BASHPID"; fi
      [[ ${FAIL_JOB:-0} == 0 ]]
      ;;
    *" wait --for=condition=Ready "*) : ;;
    *" get storageclass "*)
      printf '{"reclaimPolicy":"%s"}\n' "${RECLAIM_POLICY:-Delete}"
      ;;
    *" get job/smoke-"*)
      [[ ${FAIL_GET_RESOURCE:-} != job ]] || return 1
      if [[ ${MISSING_RESOURCE:-} == job ]]; then return 0; fi
      cat "$CASE_DIR/Job.json"
      ;;
    *" get configmap/smoke-"*)
      [[ ${FAIL_GET_RESOURCE:-} != configmap ]] || return 1
      if [[ ${MISSING_RESOURCE:-} == configmap ]]; then return 0; fi
      cat "$CASE_DIR/ConfigMap.json"
      ;;
    *" get pvc/smoke-"*)
      [[ ${FAIL_GET_RESOURCE:-} != pvc ]] || return 1
      if [[ ${MISSING_RESOURCE:-} == pvc ]]; then return 0; fi
      cat "$CASE_DIR/PersistentVolumeClaim.json"
      ;;
    *" logs "*)
      [[ ${FAIL_LOGS:-0} == 0 ]] || return 1
      if [[ ${FAIL_JOB:-0} != 0 ]]; then
        printf 'verifier failed\n'
      elif [[ ${EMPTY_LOGS:-0} == 0 ]]; then
        printf 'NOT EXERCISED: sample\n%s: passed\n' "$(jq -r '.spec.template.spec.containers[0].args[0]' "$CASE_DIR/Job.json")"
      fi
      ;;
    *" get pods "*)
      printf '%s\n' '{"items":[{"spec":{"nodeName":"test-node"},"status":{"phase":"Failed"}}]}'
      ;;
    *" exec "*)
      if [[ $* == *'pathlib.Path'* ]]; then
        printf '%s\n' "${NEXT_STATE:-absent}"
      else
        [[ ${FAIL_COPY:-0} == 0 ]] || return 1
        printf '%s\n' '{"opaque":"incremental state"}'
      fi
      ;;
    *" delete "*)
      [[ ${FAIL_DELETE_RESOURCE:-} != yes ]]
      ;;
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
  export smoke_verifier_private_ingress=true
  run smoke_verifier_run "$CASE_DIR/inventory.json" read-only "$CASE_DIR/input.json"
  [ "$status" -eq 0 ]
  [[ $output == *"NOT EXERCISED: sample"* ]]
  [ "$(find "$CASE_DIR" -name 'smoke-*.log' | wc -l)" -eq 1 ]
  jq -e --arg image "$image" '
    .spec.template.spec.containers[0] |
    .image == $image and .args == ["read-only","--manifest","/input/manifest.json"] and
    any(.env[]; .name == "SMOKE_BASE_URL" and .value == "http://traefik:3000") and
    any(.env[]; .name == "SMOKE_FRONTEND_URL" and .value == "http://traefik:3001") and
    any(.env[]; .name == "SMOKE_ISOLATION_URL" and
      .value == "http://recipe-db-web.kube-system.svc.cluster.local") and
    all(.env[]; .name != "SMOKE_OWNER_TOKEN")' "$CASE_DIR/Job.json"
  [ "$(jq -r '.data["manifest.json"]' "$CASE_DIR/ConfigMap.json")" = '{"opaque":"unchanged"}' ]
  grep -q 'delete job/' "$CASE_DIR/calls"
  grep -q 'delete configmap/' "$CASE_DIR/calls"

  export smoke_verifier_web_ingress=true
  run smoke_verifier_run "$CASE_DIR/inventory.json" read-only "$CASE_DIR/input.json"
  [ "$status" -eq 0 ]
  jq -e '.spec.template.spec.containers[0].env |
    all(.[] | select(.name == "SMOKE_BASE_URL" or .name == "SMOKE_FRONTEND_URL");
      .value == "http://recipe-db-web.kube-system.svc.cluster.local")' "$CASE_DIR/Job.json"
}

@test "missing successful results or inaccessible logs fail without deleting resources" {
  for failure in EMPTY_LOGS FAIL_LOGS; do
    export "$failure"=1
    rm -f "$CASE_DIR/calls"
    run smoke_verifier_run "$CASE_DIR/inventory.json" read-only ""
    [ "$status" -eq 1 ]
    run ! grep -q ' delete ' "$CASE_DIR/calls"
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
  jq -e 'any(.spec.containers[0].command[];
    contains("signal.signal(signal.SIGTERM"))' "$CASE_DIR/Pod.json"
  [ "$(cat "$CASE_DIR/seed.json")" = '{"opaque":"incremental state"}' ]
  grep -q 'delete pod/recovery-pod' "$CASE_DIR/calls"
  grep -q 'delete job/' "$CASE_DIR/calls"
  grep -q 'delete pvc/' "$CASE_DIR/calls"
}

@test "workflow can retain successful resources and clean them explicitly afterward" {
  export smoke_verifier_retain_success=true
  smoke_verifier_run_id=0123456789abcdef01234567
  smoke_verifier_resources_file="$CASE_DIR/retained.tsv"
  : > "$smoke_verifier_resources_file"
  run smoke_verifier_run "$CASE_DIR/inventory.json" seed "$CASE_DIR/seed.json"
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$smoke_verifier_resources_file")" -eq 2 ]
  run ! grep -q ' delete job/' "$CASE_DIR/calls"
  run ! grep -q ' delete pvc/' "$CASE_DIR/calls"
  jq -e --arg run "$smoke_verifier_run_id" '.metadata.labels["recipe-db/smoke-run"] == $run' "$CASE_DIR/Job.json"
  jq -e --arg run "$smoke_verifier_run_id" '.metadata.labels["recipe-db/smoke-run"] == $run' "$CASE_DIR/PersistentVolumeClaim.json"
  run smoke_verifier_cleanup_retained
  [ "$status" -eq 0 ]
  [ ! -s "$smoke_verifier_resources_file" ]
  grep -q 'delete job/' "$CASE_DIR/calls"
  grep -q 'delete pvc/' "$CASE_DIR/calls"
}

@test "failed retained verifier Jobs stay out of retry cleanup" {
  export smoke_verifier_retain_success=true
  smoke_verifier_run_id=0123456789abcdef01234567
  smoke_verifier_resources_file="$CASE_DIR/retained.tsv"
  : > "$smoke_verifier_resources_file"
  export FAIL_JOB=1
  run smoke_verifier_run "$CASE_DIR/inventory.json" read-only ""
  [ "$status" -eq 1 ]
  [ ! -s "$smoke_verifier_resources_file" ]
  failed_job=$(jq -r '.metadata.name' "$CASE_DIR/Job.json")
  unset FAIL_JOB
  run smoke_verifier_run "$CASE_DIR/inventory.json" read-only ""
  [ "$status" -eq 0 ]
  successful_job=$(jq -r '.metadata.name' "$CASE_DIR/Job.json")
  [ "$successful_job" != "$failed_job" ]
  [ "$(wc -l < "$smoke_verifier_resources_file")" -eq 1 ]
  run smoke_verifier_cleanup_retained
  [ "$status" -eq 0 ]
  grep -Fq "delete job/$successful_job" "$CASE_DIR/calls"
  run ! grep -Fq "delete job/$failed_job" "$CASE_DIR/calls"
}

@test "retained cleanup refuses unowned resources and remains repeatable after failure" {
  smoke_verifier_run_id=0123456789abcdef01234567
  smoke_verifier_resources_file="$CASE_DIR/retained.tsv"
  printf 'job\tsmoke-0123456789abcdef01234567\n' > "$smoke_verifier_resources_file"
  jq -n --arg run "$smoke_verifier_run_id" \
    '{metadata:{name:"smoke-0123456789abcdef01234567",
      labels:{"app.kubernetes.io/part-of":"recipe-db","recipe-db/smoke-run":$run}}}' \
    > "$CASE_DIR/Job.json"
  jq '.metadata.labels["recipe-db/smoke-run"]="another-run"' "$CASE_DIR/Job.json" > "$CASE_DIR/Job.next.json"
  mv "$CASE_DIR/Job.next.json" "$CASE_DIR/Job.json"
  run smoke_verifier_cleanup_retained
  [ "$status" -eq 1 ]
  run ! grep -q ' delete ' "$CASE_DIR/calls"
  jq '.metadata.labels["recipe-db/smoke-run"]="0123456789abcdef01234567"' "$CASE_DIR/Job.json" > "$CASE_DIR/Job.next.json"
  mv "$CASE_DIR/Job.next.json" "$CASE_DIR/Job.json"
  export FAIL_DELETE_RESOURCE=yes
  run smoke_verifier_cleanup_retained
  [ "$status" -eq 1 ]
  [ -s "$smoke_verifier_resources_file" ]
  unset FAIL_DELETE_RESOURCE
  run smoke_verifier_cleanup_retained
  [ "$status" -eq 0 ]
  [ ! -s "$smoke_verifier_resources_file" ]
  printf 'job\tsmoke-0123456789abcdef01234567\n' > "$smoke_verifier_resources_file"
  export MISSING_RESOURCE=job
  run smoke_verifier_cleanup_retained
  [ "$status" -eq 0 ]
  [ ! -s "$smoke_verifier_resources_file" ]
}

@test "failed seed and read-write retain resources and recover separate manifests" {
  export FAIL_JOB=1
  for op in seed read-write; do
    rm -f "$CASE_DIR/calls"
    run smoke_verifier_run "$CASE_DIR/inventory.json" "$op" "$CASE_DIR/$op.json"
    [ "$status" -eq 1 ]
    [ "$(cat "$CASE_DIR/$op.json")" = '{"opaque":"incremental state"}' ]
    jq -e --arg op "$op" '.spec.template.spec.containers[0].args == [$op,"--manifest","/output/manifest.json"]' "$CASE_DIR/Job.json"
    [[ $output == *"retained"* ]]
    run ! grep -q ' delete ' "$CASE_DIR/calls"
  done
}

@test "interruption retains Job and PVC for explicit later recovery" {
  export INTERRUPT_JOB=1
  run smoke_verifier_run "$CASE_DIR/inventory.json" seed "$CASE_DIR/seed.json"
  [ "$status" -ne 0 ]
  run ! grep -q ' delete ' "$CASE_DIR/calls"
  [ -f "$CASE_DIR/PersistentVolumeClaim.json" ]
  job=$(jq -r '.metadata.name' "$CASE_DIR/Job.json")
  unset INTERRUPT_JOB
  export NEXT_STATE=present
  run smoke_verifier_recover "$CASE_DIR/inventory.json" "$job" "$CASE_DIR/recovered.json"
  [ "$status" -eq 0 ]
  [ "$(cat "$CASE_DIR/recovered.json")" = '{"opaque":"incremental state"}' ]
  [ "$(cat "$CASE_DIR/recovered.json.next")" = '{"opaque":"incremental state"}' ]
  run ! grep -q ' delete ' "$CASE_DIR/calls"
}

@test "failed manifest copy retains the Job PVC and recovery Pod" {
  export FAIL_JOB=1 FAIL_COPY=1
  run smoke_verifier_run "$CASE_DIR/inventory.json" seed "$CASE_DIR/seed.json"
  [ "$status" -eq 1 ]
  [ -f "$CASE_DIR/Pod.json" ]
  run ! grep -q ' delete ' "$CASE_DIR/calls"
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
