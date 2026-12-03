#!/usr/bin/env bats
# shellcheck disable=SC2030,SC2031

load test_helper

setup() {
  bats_require_minimum_version 1.5.0
  setup_fixture smoke-production-k3d.sh
  setup_mock_bin
  mkdir -p .scripts/lib .secrets
  export FIXTURE_ROOT
  printf 'test-owner-token\n' > .secrets/token
  jq -n --rawfile token .secrets/token \
    '{tokens:[{role:"owner",secret:($token | rtrimstr("\n"))}]}' > .secrets/accounts.json
  cat > values.yaml << EOF
target: local
origin: http://127.0.0.1:8080
httpPort: 8080
timeoutSeconds: 30
namespace: recipe-db
storageClass: local-path
secrets:
  auth-accounts.json: $FIXTURE_ROOT/.secrets/accounts.json
EOF
  export REVISION=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  export IMAGE
  IMAGE="ghcr.io/dhhyi/recipe-db-smoke-test@sha256:$(printf 'c%.0s' {1..64})"
  jq -n --arg revision "$REVISION" --arg image "$IMAGE" '{revision:$revision,smokeTest:$image}' > inventory.json
  export INVENTORY_DIGEST
  INVENTORY_DIGEST=$(sha256sum inventory.json | cut -d ' ' -f 1)
  jq -n --arg revision "$REVISION" --arg digest "sha256:$INVENTORY_DIGEST" \
    --argjson size "$(wc -c < inventory.json)" \
    '{schemaVersion:2,artifactType:"application/vnd.dhhyi.recipe-db.release.v1+json",
      annotations:{"org.opencontainers.image.source":"https://github.com/dhhyi/recipe-db","org.opencontainers.image.revision":$revision},
      layers:[{mediaType:"application/json",digest:$digest,size:$size,annotations:{"org.opencontainers.image.title":"release.json"}}]}' > artifact.json
  export ARTIFACT
  ARTIFACT="ghcr.io/dhhyi/recipe-db-releases@sha256:$(sha256sum artifact.json | cut -d ' ' -f 1)"
  cat > .scripts/lib/smoke-kubernetes.sh << 'EOF'
smoke_verifier_image() {
  if ! jq -e 'has("smokeTest")' "$1" > /dev/null; then return 2; fi
  jq -er '.smokeTest | select(test("^ghcr[.]io/dhhyi/recipe-db-smoke-test@sha256:[0-9a-f]{64}$"))' "$1"
}
smoke_verifier_run() {
  printf '%s %s %s\n' "$2" "$(jq -r .smokeTest "$1")" "$3" >> "$MOCK_LOG"
  [[ $2 != read-only && $2 != unseed ]] || [[ $(cat "$3") == opaque-manifest ]]
  [[ $2 != seed ]] || printf 'opaque-manifest' > "$3"
  if [[ ${LOSE_LEASE_AFTER:-} == "$2" ]]; then printf '{}\n' > "$FIXTURE_ROOT/lease.json"; fi
  if [[ ${INTERRUPT_PHASE:-} == "$2" ]]; then kill -TERM "$$"; fi
  [[ ${FAIL_PHASE:-} != "$2" ]]
}
smoke_verifier_cleanup_retained() {
  echo 'cleanup retained successful verifier resources' >> "$MOCK_LOG"
  [[ ${FAIL_RESOURCE_CLEANUP:-} != yes ]]
}
EOF
  cat > .scripts/production-k3d.sh << 'EOF'
#!/usr/bin/env bash
set -e
command=$1; shift 2
printf 'driver %s %s\n' "$command" "$*" >> "$MOCK_LOG"
case "$command" in
  verify) [[ ${FAIL_VERIFY:-} != yes ]] ;;
  lock-status) cat "$FIXTURE_ROOT/lease.json" ;;
  kubectl)
    case "$*" in
      'get configmap recipe-db-release -o json') jq -nc --arg artifact "${RUNNING_ARTIFACT:-$ARTIFACT}" --arg revision "$REVISION" '{data:{artifact:$artifact,revision:$revision}}' ;;
      'get deployments -o json') printf '{"items":[{"metadata":{"name":"app"}}]}\n' ;;
      *'create secret generic'*)
        path=${*: -1}; path=${path#--from-file=owner=}
        [[ $(cat "$path") == test-owner-token ]]
        [[ $(wc -c < "$path") == 16 ]]
        ;;
      *'delete secret/'*) [[ ${FAIL_SECRET_DELETE:-} != yes ]] ;;
      'rollout status '* | 'wait '*) [[ ${FAIL_READY:-} != yes ]] ;;
      *) exit 99 ;;
    esac ;;
  *) exit 99 ;;
esac
EOF
  cat > bin/oras << 'EOF'
#!/usr/bin/env bash
set -e
case "$1 $2" in
  'manifest fetch') cat "$FIXTURE_ROOT/artifact.json" ;;
  'blob fetch') cp "$FIXTURE_ROOT/inventory.json" "$4" ;;
  *) exit 99 ;;
esac
EOF
  chmod +x bin/oras
}

run_smoke() {
  run bash .scripts/smoke-production-k3d.sh "$FIXTURE_ROOT/values.yaml" "$ARTIFACT" \
    "$FIXTURE_ROOT/.secrets/token" "$FIXTURE_ROOT/result.json" "$@"
}

@test "running release verifier is selected and commands run in order with the same preservation manifest" {
  run_smoke
  [ "$status" -eq 0 ]
  jq -e '.outcome == "passed" and .success and .cleanupSucceeded' result.json
  work=$(jq -r .workDirectory result.json)
  [ "$(cat "$work/manifest.json")" = opaque-manifest ]
  grep -E '^(seed|read-only|read-write|unseed) ' "$MOCK_LOG" | cut -d ' ' -f1 > actual
  printf 'seed\nread-only\nread-write\nunseed\n' > expected
  cmp actual expected
  grep -F "seed $IMAGE $work/manifest.json" "$MOCK_LOG"
  grep -F "read-only $IMAGE $work/manifest.json" "$MOCK_LOG"
  grep -F "read-write $IMAGE $work/read-write-manifest.json" "$MOCK_LOG"
  grep -F "unseed $IMAGE $work/manifest.json" "$MOCK_LOG"
  run ! grep -F 'test-owner-token' "$MOCK_LOG"
  secret_cleanup=$(grep -n 'delete secret/smoke-owner-' "$MOCK_LOG" | cut -d: -f1)
  verifier_cleanup=$(grep -n 'cleanup retained successful verifier resources' "$MOCK_LOG" | cut -d: -f1)
  [ "$secret_cleanup" -lt "$verifier_cleanup" ]
}

@test "failure and interruption retain the manifest and Secret without unseed" {
  export FAIL_PHASE=read-only
  run_smoke
  [ "$status" -ne 0 ]
  jq -e '.outcome == "failed" and .phase == "read-only"' result.json
  work=$(jq -r .workDirectory result.json)
  [ "$(cat "$work/manifest.json")" = opaque-manifest ]
  run ! grep -E '^(unseed|driver kubectl .*delete secret/)' "$MOCK_LOG"
  unset FAIL_PHASE
  export INTERRUPT_PHASE=read-write
  : > "$MOCK_LOG"
  run_smoke
  [ "$status" -eq 143 ]
  jq -e '.outcome == "failed" and .phase == "read-write"' result.json
  work=$(jq -r .workDirectory result.json)
  [ "$(cat "$work/manifest.json")" = opaque-manifest ]
  run ! grep -E '^(unseed|driver kubectl .*delete secret/)' "$MOCK_LOG"
}

@test "partial seed and cleanup failures stay failed and retain evidence" {
  export FAIL_PHASE=seed
  run_smoke
  [ "$status" -ne 0 ]
  jq -e '.outcome == "failed" and .phase == "seed"' result.json
  work=$(jq -r .workDirectory result.json)
  [ "$(cat "$work/manifest.json")" = opaque-manifest ]
  run ! grep -E '^(read-only|read-write|unseed|driver kubectl .*delete secret/)' "$MOCK_LOG"
  : > "$MOCK_LOG"
  export FAIL_PHASE=unseed
  run_smoke
  [ "$status" -ne 0 ]
  jq -e '.outcome == "failed" and .phase == "unseed"' result.json
  run ! grep -E '^driver kubectl .*delete secret/' "$MOCK_LOG"
  : > "$MOCK_LOG"
  unset FAIL_PHASE
  export FAIL_SECRET_DELETE=yes
  run_smoke
  [ "$status" -ne 0 ]
  jq -e '.outcome == "failed" and .phase == "cleanup"' result.json
  unset FAIL_SECRET_DELETE
  export FAIL_RESOURCE_CLEANUP=yes
  run_smoke
  [ "$status" -ne 0 ]
  jq -e '.outcome == "failed" and .phase == "cleanup" and (.cleanupSucceeded | not)' result.json
}

@test "missing older verifier is unavailable but a declared malformed verifier fails" {
  jq 'del(.smokeTest)' inventory.json > next && mv next inventory.json
  refresh_artifact
  run_smoke
  [ "$status" -eq 0 ]
  jq -e '.outcome == "unavailable" and (.success | not)' result.json
  [[ $output == *'checks not exercised'* ]]
  run ! grep -E '^(seed|read-only|read-write|unseed) ' "$MOCK_LOG"
  jq '.smokeTest = "invalid"' inventory.json > next && mv next inventory.json
  refresh_artifact
  run_smoke
  [ "$status" -ne 0 ]
  jq -e '.outcome == "failed"' result.json
}

refresh_artifact() {
  INVENTORY_DIGEST=$(sha256sum inventory.json | cut -d ' ' -f 1)
  jq --arg digest "sha256:$INVENTORY_DIGEST" --argjson size "$(wc -c < inventory.json)" \
    '.layers[0].digest = $digest | .layers[0].size = $size' artifact.json > next
  mv next artifact.json
  ARTIFACT="ghcr.io/dhhyi/recipe-db-releases@sha256:$(sha256sum artifact.json | cut -d ' ' -f 1)"
  export ARTIFACT INVENTORY_DIGEST
}

@test "rejects non-disposable targets and mismatched live release before mutation" {
  sed -i 's/target: local/target: pi/' values.yaml
  run_smoke
  [ "$status" -ne 0 ]
  [ ! -s "$MOCK_LOG" ]
  sed -i 's/target: pi/target: local/' values.yaml
  export RUNNING_ARTIFACT=wrong
  run_smoke
  [ "$status" -ne 0 ]
  run ! grep -E '(create secret|^(seed|read-only|read-write|unseed) )' "$MOCK_LOG"
}

@test "verification, readiness and owner-policy guards prevent verifier writes" {
  export FAIL_VERIFY=yes
  run_smoke
  [ "$status" -ne 0 ]
  run ! grep -E '(create secret|^(seed|read-only|read-write|unseed) )' "$MOCK_LOG"
  unset FAIL_VERIFY
  : > "$MOCK_LOG"
  export FAIL_READY=yes
  run_smoke
  [ "$status" -ne 0 ]
  run ! grep -E '(create secret|^(seed|read-only|read-write|unseed) )' "$MOCK_LOG"
  unset FAIL_READY
  : > "$MOCK_LOG"
  printf '{"tokens":[]}\n' > .secrets/accounts.json
  run_smoke
  [ "$status" -ne 0 ]
  run ! grep -E '(create secret|^(seed|read-only|read-write|unseed) )' "$MOCK_LOG"
}

@test "release operation ownership is checked before mutation and between phases" {
  mkdir release-state
  jq -n --arg artifact "$ARTIFACT" \
    '{status:"access-open",phase:"operator-reopened",candidate:{artifact:$artifact},
      backupId:"holder",source:{artifact:"source-release"}}' > release-state/backup-state.json
  printf '{}\n' > lease.json
  run_smoke --release-state "$FIXTURE_ROOT/release-state"
  [ "$status" -ne 0 ]
  run ! grep -E '(create secret|^(seed|read-only|read-write|unseed) )' "$MOCK_LOG"
  jq -n '{metadata:{name:"recipe-db-deploy",namespace:"kube-system",
    labels:{"app.kubernetes.io/part-of":"recipe-db"},
    annotations:{"recipe-db/operation":"backup","recipe-db/phase":"operator-reopened",
      "recipe-db/release":"source-release"}},spec:{holderIdentity:"holder"}}' > lease.json
  : > "$MOCK_LOG"
  export LOSE_LEASE_AFTER=seed
  run_smoke --release-state "$FIXTURE_ROOT/release-state"
  [ "$status" -ne 0 ]
  jq -e '.outcome == "failed" and .phase == "read-only"' result.json
  work=$(jq -r .workDirectory result.json)
  [ "$(cat "$work/manifest.json")" = opaque-manifest ]
  run ! grep -E '^(read-only|read-write|unseed|driver kubectl .*delete secret/)' "$MOCK_LOG"
}
