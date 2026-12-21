#!/usr/bin/env bats
# shellcheck disable=SC2016

load test_helper

setup() {
  setup_fixture lib/production-recovery.sh
  cp "$BATS_TEST_DIRNAME/../lib/production-restore.sh" .scripts/
  export FIXTURE_ROOT
  setup_mock_bin
  mkdir -m 700 work state
  printf '{"volumes":{"recipes":"1Gi","images":"1Gi"}}\n' > work/config.json
  cat > harness.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-recovery.sh"
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work=$FIXTURE_ROOT/work
root=$FIXTURE_ROOT
target=local
cluster=recipe-db-rehearsal
context=k3d-recipe-db-rehearsal
namespace=recipe-db
storage_class=local-path
storage_data_root=/srv/recipe-db
timeout=1
production_fail() { printf '%s\n' "$*" >&2; exit 1; }
EOF
}

command_claim_fixture() {
  cat >> harness.sh << 'EOF'
date() {
  case "$2" in
    +%s%N) echo 1767225600500000000 ;;
    +%Y-%m-%dT%H:%M:%SZ) echo 2026-01-01T00:00:00Z ;;
    +%Y-%m-%dT%H:%M:%S.%6NZ) echo 2026-01-01T00:00:00.500000Z ;;
    *) return 1 ;;
  esac
}
cluster_operation_lock_kubectl() {
  case "$1" in
    get) if [[ -f claim.json ]]; then cat claim.json; fi ;;
    create|replace)
      jq -e '.spec.renewTime == "2026-01-01T00:00:00.500000Z"' "$3" >/dev/null || return 1
      cp "$3" claim.json
      touch "$1.ok"
      ;;
    delete)
      jq -e '.preconditions == {uid:"claim-1",resourceVersion:"2"}' "$5" >/dev/null || return 1
      rm claim.json
      touch delete.ok
      ;;
    *) return 1 ;;
  esac
}
EOF
}

kubeconfig_refresh_fixture() {
  sed -n '/^connect() {/,/^}/p' "$BATS_TEST_DIRNAME/../production-k3d.sh" >> harness.sh
  printf '{"current-context":"recipe-db-pi","generation":"old"}\n' > work/kubeconfig
  cp work/kubeconfig work/previous-kubeconfig
  cat >> harness.sh << 'EOF'
target=pi
context=recipe-db-pi
kubectl() {
  printf '{"current-context":'
  cmp -s "$work/kubeconfig" "$work/previous-kubeconfig" || {
    printf 'reader observed a truncated kubeconfig during export\n' >&2
    return 42
  }
  if [[ ${CONCURRENT_READER:-false} == true ]]; then
    for ((attempt=0; attempt<100; attempt++)); do
      [[ -e $work/reader-saw-old ]] && break
      sleep .01
    done
    [[ -e $work/reader-saw-old ]] || {
      printf 'concurrent reader did not inspect the kubeconfig during export\n' >&2
      return 45
    }
  fi
  if [[ ${FAIL_EXPORT:-false} == true ]]; then
    printf 'kubeconfig export interrupted\n' >&2
    return 43
  fi
  printf '"recipe-db-pi","generation":"new"}\n'
}
kube() {
  case "$*" in
    "config current-context") jq -er '."current-context"' "$work/kubeconfig" ;;
    "get namespace kube-system -o name") : ;;
    *) return 1 ;;
  esac
}
mv() {
  [[ ${FAIL_REPLACE:-false} != true ]] || return 44
  command mv "$@"
}
if [[ ${CONCURRENT_READER:-false} == true ]]; then
  (
    while [[ ! -e $work/reader-stop ]]; do
      jq -e '."current-context" == "recipe-db-pi"
        and (.generation == "old" or .generation == "new")' "$work/kubeconfig" > /dev/null \
        || { touch "$work/reader-saw-invalid"; exit 1; }
      if jq -e '.generation == "old"' "$work/kubeconfig" > /dev/null; then
        touch "$work/reader-saw-old"
      else
        touch "$work/reader-saw-new"
      fi
      sleep .01
    done
  ) &
  reader_pid=$!
  stop_reader() {
    touch "$work/reader-stop"
    wait "$reader_pid" 2>/dev/null || true
  }
  trap stop_reader EXIT
fi
connect
if [[ -n ${reader_pid:-} ]]; then
  for ((attempt=0; attempt<100; attempt++)); do
    [[ -e $work/reader-saw-new ]] && break
    sleep .01
  done
  [[ -e $work/reader-saw-new ]] || exit 46
  touch "$work/reader-stop"
  wait "$reader_pid" || exit 47
  reader_pid=''
  [[ ! -e $work/reader-saw-invalid ]]
fi
EOF
}

@test "Pi kubeconfig refresh keeps concurrent readers on complete configurations" {
  kubeconfig_refresh_fixture
  run env CONCURRENT_READER=true bash harness.sh
  [ "$status" -eq 0 ]
  [ -e work/reader-saw-old ]
  [ -e work/reader-saw-new ]
  [ ! -e work/reader-saw-invalid ]
  jq -e '."current-context" == "recipe-db-pi" and .generation == "new"' work/kubeconfig
}

@test "failed Pi kubeconfig export preserves the previous complete configuration" {
  kubeconfig_refresh_fixture
  run env FAIL_EXPORT=true bash harness.sh
  [ "$status" -ne 0 ]
  [[ "$output" == *"kubeconfig export interrupted"* ]]
  cmp work/kubeconfig work/previous-kubeconfig
}

@test "failed Pi kubeconfig replacement reports failure and retains the old configuration" {
  kubeconfig_refresh_fixture
  run env FAIL_REPLACE=true bash harness.sh
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not replace the Pi kubeconfig"* ]]
  cmp work/kubeconfig work/previous-kubeconfig
}

@test "recovery command claim creates and renews a Kubernetes MicroTime timestamp" {
  command_claim_fixture
  cat >> harness.sh << 'EOF'
recovery_command_acquire
for ((attempt=0; attempt<100; attempt++)); do
  [[ ! -f replace.ok ]] || break
  sleep .02
done
kill "$recovery_command_pid"
wait "$recovery_command_pid" || true
[[ -f create.ok && -f replace.ok ]]
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
}

@test "recovery command claim only replaces a MicroTime Lease older than 45 seconds" {
  command_claim_fixture
  cat >> harness.sh << 'EOF'
recovery_command_acquire
kill "$recovery_command_pid"
wait "$recovery_command_pid" || true
EOF
  jq -n '{metadata:{uid:"claim-1",resourceVersion:"2",labels:{"app.kubernetes.io/part-of":"recipe-db"}},
    spec:{leaseDurationSeconds:45,renewTime:"2025-12-31T23:59:15.500000Z"}}' > claim.json
  run bash harness.sh
  [ "$status" -ne 0 ]
  [[ "$output" == *"another recovery command is active"* ]]
  [ ! -e delete.ok ]
  jq '.spec.renewTime = "2025-12-31T23:59:15.499000Z"' claim.json > claim.next
  mv claim.next claim.json
  run bash harness.sh
  [ "$status" -eq 0 ]
  [ -f delete.ok ]
  [ -f create.ok ]
}

state_machine_fixture() {
  export BACKUP_ID=backup-20260101000000-1
  export MANIFEST="$FIXTURE_ROOT/selected.manifest.json" ARCHIVE="$FIXTURE_ROOT/selected.tar.gz"
  export RECOVERY_STATE="$FIXTURE_ROOT/recovery-state"
  jq -n --arg id "$BACKUP_ID" \
    '{format:"recipe-db-backup",formatVersion:1,backupId:$id,deploymentId:"production",
      capturedAt:"2026-01-01T00:00:00Z",source:{
        artifact:("ghcr.io/dhhyi/recipe-db-releases@sha256:" + ("a"*64)),revision:("b"*40)}}' > "$MANIFEST"
  printf 'archive\n' > "$ARCHIVE"
  cat >> harness.sh << 'EOF'
recovery_validate_package() {
  cp "$MANIFEST" "$work/restore-manifest.json"
  artifact=$(jq -er .source.artifact "$MANIFEST")
  revision=$(jq -er .source.revision "$MANIFEST")
}
eval "$(declare -f recovery_preflight_restore_workloads | sed '1s/recovery_preflight_restore_workloads/real_recovery_preflight_restore_workloads/')"
recovery_preflight_restore_workloads() {
  if [[ ${REAL_RESTORE_PREFLIGHT:-false} == true ]]; then
    real_recovery_preflight_restore_workloads "$@"
  fi
}
eval "$(declare -f recovery_validate_live_deployments | sed '1s/recovery_validate_live_deployments/real_recovery_validate_live_deployments/')"
eval "$(declare -f recovery_prepare_live_inventory | sed '1s/recovery_prepare_live_inventory/real_recovery_prepare_live_inventory/')"
eval "$(declare -f recovery_delete_old_deployments | sed '1s/recovery_delete_old_deployments/real_recovery_delete_old_deployments/')"
recovery_prepare_live_inventory() {
  recovery_inventory_source=empty
  if [[ ${REAL_RESTORE_PREFLIGHT:-false} == true ]]; then
    real_recovery_prepare_live_inventory "$@"
  fi
}
recovery_validate_live_deployments() {
  if [[ ${REAL_RESTORE_PREFLIGHT:-false} == true ]]; then
    real_recovery_validate_live_deployments "$@"
  else
    printf '{"items":[]}\n' > "$work/reset-live-deployments.json"
  fi
}
recovery_delete_old_deployments() { :; }
recovery_identity() {
  jq -n --arg context "$context" --arg cluster "$cluster" --arg target "$target" --arg ns "$namespace" \
    --arg sha "$(sha256sum "$work/config.json" | cut -d ' ' -f 1)" \
    '{context:$context,cluster:$cluster,target:$target,namespace:$ns,configSha256:$sha,
      namespaceUid:"namespace-1",systemUid:"system-1",volumes:[{name:"recipes",uid:"claim-1",volumeUid:"pv-1"}]}' \
    > "$work/reset-identity.json"
}
production_secrets() { :; }
pull_release() { echo "pull $1" >> "$MOCK_LOG"; artifact=$1; revision=old-revision; }
application_project_metadata_to_jsonl() {
  printf '%s\n' '{"name":"recipes","category":"backend"}' \
    '{"name":"browse","category":"frontend"}' '{"name":"old-only","category":"backend"}' > "$2"
}
render() {
  application_project_metadata_to_jsonl ignored "$work/projects.jsonl"
  if [[ $artifact == old-release ]]; then
    printf 'kind: Deployment\nmetadata: {name: old-only}\nspec: {template: {metadata: {annotations: {"recipe-db/release": old-release}}}}\n' \
      > "$work/rendered.yml"
  else
    printf 'kind: Deployment\nmetadata: {name: recipes}\n' > "$work/rendered.yml"
  fi
}
connect() { echo connect >> "$MOCK_LOG"; }
recovery_command_acquire() { echo recovery-command-claim >> "$MOCK_LOG"; }
restore_guard_remove_expired() { echo expired-guard-checked >> "$MOCK_LOG"; }
restore_guard_start() { echo guard-start >> "$MOCK_LOG"; }
restore_guard_check() { echo guard-check >> "$MOCK_LOG"; }
restore_guard_stop() { echo guard-stop >> "$MOCK_LOG"; }
restore_verify_installed_public_barrier() { echo barrier-verified >> "$MOCK_LOG"; }
recovery_install_barrier() { echo barrier >> "$MOCK_LOG"; [[ ${FAIL_BARRIER:-false} == false ]]; }
recovery_stop_workers() { echo workers-stopped >> "$MOCK_LOG"; }
restore_clear_migration_target() {
  echo wipe >> "$MOCK_LOG"
  [[ ${FAIL_WIPE:-false} == false ]]
}
kube() {
  if [[ $* == 'get deployments -o json' ]] &&
    { [[ ${EXTRA_LIVE:-false} == true ]] ||
      { [[ ${EXTRA_LIVE_AFTER_STOP:-false} == true ]] && grep -q '^workers-stopped$' "$MOCK_LOG"; }; }; then
    echo '{"items":[{"metadata":{"name":"newer-only","labels":{"app.kubernetes.io/part-of":"recipe-db"}}}]}'
  elif [[ $* == 'get deployments,statefulsets,replicasets,replicationcontrollers,daemonsets,jobs,cronjobs,horizontalpodautoscalers,pods -o json' &&
    -f "$FIXTURE_ROOT/closeout-workers.json" ]]; then
    cat "$FIXTURE_ROOT/closeout-workers.json"
  else
    echo '{"items":[]}'
  fi
}
cluster_operation_lock_status() { if [[ -f lease.json ]]; then cat lease.json; fi; }
cluster_operation_lock_acquire() {
  jq -n --arg holder "$1" --arg release "$3" '
    {metadata:{name:"recipe-db-deploy",namespace:"kube-system",uid:"lease-1",resourceVersion:"1",labels:{"app.kubernetes.io/part-of":"recipe-db"},
      annotations:{"recipe-db/operation":"restore","recipe-db/release":$release,"recipe-db/phase":"acquired"}},
      spec:{holderIdentity:$holder}}' > lease.json
}
cluster_operation_lock_update() {
  echo "phase $1" >> "$MOCK_LOG"
  jq --arg phase "$1" '.metadata.annotations["recipe-db/phase"]=$phase' lease.json > lease.next
  mv lease.next lease.json
}
cluster_operation_lock_kubectl() {
  echo "lock-api $*" >> "$MOCK_LOG"
  case "$1 $2" in
    "get configmap") if [[ -f handoff.json ]]; then cat handoff.json; fi ;;
    "create -f"|"replace -f")
      if [[ $(jq -r .kind "$3") == ConfigMap ]]; then cp "$3" handoff.json
      else cp "$3" lease.json; fi ;;
    *) return 1 ;;
  esac
}
trap 'result=$?; recovery_cleanup "$result"; exit "$result"' EXIT
EOF
}

closeout_fixture() {
  state_machine_fixture
  jq '. + {status:"recovery-required",phase:"post-release-backup-failed",
    candidate:{artifact:.source.artifact}}' "$MANIFEST" > state/backup-state.json
  cat >> harness.sh << 'EOF'
snapshot=$FIXTURE_ROOT/state
backup_load_state() { snapshot=$1; backup_id=$BACKUP_ID; }
pull_release() { artifact=$1; release_root=$root; }
application_project_metadata_to_jsonl() { : > "$2"; }
restore_verify_installed_public_barrier() { echo barrier-verified >> "$MOCK_LOG"; }
recovery_stop_workers() {
  echo workers-stopped >> "$MOCK_LOG"
  [[ ${FAIL_STOP:-false} == false ]]
}
release_state_write() {
  jq --arg status "$1" --arg phase "$2" --argjson fields "$3" \
    '. + $fields | .status=$status | .phase=$phase' \
    "$snapshot/backup-state.json" > "$snapshot/state.next"
  mv "$snapshot/state.next" "$snapshot/backup-state.json"
}
cluster_operation_lock_delete() {
  echo exact-lease-deleted >> "$MOCK_LOG"
  [[ $(jq -r .metadata.uid <<< "$1") == lease-1 ]]
  rm lease.json
}
if [[ ! -f lease.json ]]; then
cluster_operation_lock_acquire "$BACKUP_ID" backup "$(jq -r .source.artifact "$MANIFEST")"
jq '.metadata.annotations["recipe-db/operation"]="backup" |
  .metadata.annotations["recipe-db/phase"]="recovery-required"' lease.json > lease.next
mv lease.next lease.json
fi
EOF
}

@test "reset preflights selected release and retained workload state before any wipe" {
  state_machine_fixture
  sed -n '/^lifecycle_inventory() {/,/^}/p' "$BATS_TEST_DIRNAME/../production-k3d.sh" >> harness.sh
  cat >> harness.sh << 'EOF'
google_enabled=false
recovery_validate_package() {
  cp "$MANIFEST" "$work/restore-manifest.json"
  artifact=$(jq -er .source.artifact "$MANIFEST")
  revision=$(jq -er .source.revision "$MANIFEST")
  printf '%s\n' '{"name":"recipes","category":"api","backupRole":"authoritative-read-only"}' \
    '{"name":"images","category":"backend","backupRole":"cleanup-participant"}' \
    '{"name":"search","category":"backend","backupRole":"derived-stateless"}' \
    '{"name":"browse","category":"frontend"}' > "$work/projects.jsonl"
  if [[ ${BAD_ROLES:-false} == true ]]; then
    sed -i 's/cleanup-participant/invalid/' "$work/projects.jsonl"
  fi
  if [[ ${BAD_GROUPS:-false} == true ]]; then
    jq -c 'if .name == "recipes" then .startupGroup="backend" else . end' \
      "$work/projects.jsonl" > "$work/projects.next"
    mv "$work/projects.next" "$work/projects.jsonl"
  fi
}
render() {
  jq -n --arg artifact "$artifact" --argjson missing "${MISSING_REQUIRED:-false}" \
    --arg bad "${BAD_MODE:-none}" '
    ["nats","typesense","recipes","images","graphql","search","browse"] |
    map(select(. != "search" or ($missing | not))) |
    map({kind:"Deployment",metadata:{name:.},
      spec:{replicas:1,template:{metadata:{annotations:{"recipe-db/release":$artifact}},
        spec:{containers:[{name:.,env:(if $bad == . then [] else [{name:"MODE",value:"production"}] end)}],
          initContainers:(if . == "recipes" then [{name:"storage-version",env:
            (if $bad == "helper" then [] else [{name:"MODE",value:"production"}] end)}] else [] end)}}}})' > "$work/rendered.json"
  jq -r '.[] | "---\n" + @json' "$work/rendered.json" > "$work/rendered.yml"
}
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
case ${BAD_STATE:-none} in
  stale-release)
    jq -n --arg artifact "$artifact" '[ "nats","typesense","recipes","images","graphql","search","browse" |
      {name:.,replicas:1,release:$artifact,mode:"production"} ] |
      map(.release="different-release") | {priorWorkloads:.}' > "$work/bad-workloads.json" ;;
  missing)
    jq -n --arg artifact "$artifact" '[{name:"graphql",replicas:1,release:$artifact}] |
      {priorWorkloads:.}' > "$work/bad-workloads.json" ;;
  invalid-replicas)
    jq -n --arg artifact "$artifact" '[ "nats","typesense","recipes","images","graphql","search","browse" |
      {name:.,replicas:(if . == "nats" then -1 else 1 end),release:$artifact}] |
      {priorWorkloads:.}' > "$work/bad-workloads.json" ;;
  valid-saved)
    jq -n --arg artifact "$artifact" '[ "nats","typesense","recipes","images","graphql","search","browse" |
      {name:.,replicas:(if . == "browse" then 0 else 1 end),release:$artifact}] |
      {priorWorkloads:.}' > "$work/bad-workloads.json" ;;
  zero-backend)
    jq -n --arg artifact "$artifact" --arg bad "$BAD_STATE" '
      ["nats","typesense","recipes","images","graphql","search","browse"] |
      map({name:.,replicas:(if $bad == "zero-backend" and . == "recipes" then 0 else 1 end),
        release:$artifact,mode:"production"}) | {priorWorkloads:.}' > "$work/bad-workloads.json" ;;
  probe)
    printf '{"probeRecipeId":"retained"}\n' > "$work/bad-workloads.json" ;;
  *) printf '{}\n' > "$work/bad-workloads.json" ;;
esac
jq --slurpfile bad "$work/bad-workloads.json" '. + $bad[0]' \
  "$RECOVERY_STATE/restore-state.json" > "$work/state.next"
mv "$work/state.next" "$RECOVERY_STATE/restore-state.json"
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
EOF
  for bad in stale-release missing invalid-replicas probe zero-backend valid-saved; do
    rm -rf "$RECOVERY_STATE"
    : > "$MOCK_LOG"
    run env REAL_RESTORE_PREFLIGHT=true BAD_STATE="$bad" bash harness.sh
    [ "$status" -ne 0 ]
    [[ $output == *"preserve storage"* || $output == *"storage has not been cleared"* ]]
    run grep -q '^wipe$' "$MOCK_LOG"
    [ "$status" -ne 0 ]
    run grep -q '^workers-stopped$' "$MOCK_LOG"
    [ "$status" -ne 0 ]
    [ ! -e lease.json ]
  done
  rm -rf "$RECOVERY_STATE"
  : > "$MOCK_LOG"
  run env REAL_RESTORE_PREFLIGHT=true BAD_ROLES=true bash harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"invalid backend backup classification"* ]]
  run grep -q '^wipe$' "$MOCK_LOG"
  [ "$status" -ne 0 ]
  [ ! -e lease.json ]

  rm -rf "$RECOVERY_STATE" lease.json
  : > "$MOCK_LOG"
  run env REAL_RESTORE_PREFLIGHT=true EXTRA_LIVE_AFTER_STOP=true bash harness.sh
  [ "$status" -ne 0 ]
  grep -q '^workers-stopped$' "$MOCK_LOG"
  run grep -q '^wipe$' "$MOCK_LOG"
  [ "$status" -ne 0 ]

  for option in BAD_GROUPS MISSING_REQUIRED; do
    rm -rf "$RECOVERY_STATE" lease.json
    : > "$MOCK_LOG"
    run env REAL_RESTORE_PREFLIGHT=true "$option=true" bash harness.sh
    [ "$status" -ne 0 ]
    [[ $output == *"storage has not been cleared"* ]]
    run grep -q '^wipe$' "$MOCK_LOG"
    [ "$status" -ne 0 ]
    [ ! -e lease.json ]
  done

  rm -rf "$RECOVERY_STATE" lease.json
  : > "$MOCK_LOG"
  run env REAL_RESTORE_PREFLIGHT=true BAD_MODE=search bash harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"rendered nonparticipant backend modes"* ]]
  run grep -q '^wipe$' "$MOCK_LOG"
  [ "$status" -ne 0 ]
  [ ! -e lease.json ]

  for bad in recipes graphql helper; do
    rm -rf "$RECOVERY_STATE" lease.json
    : > "$MOCK_LOG"
    run env REAL_RESTORE_PREFLIGHT=true BAD_MODE="$bad" bash harness.sh
    [ "$status" -ne 0 ]
    [[ $output == *"stopped manifest"* ]]
    run grep -q '^wipe$' "$MOCK_LOG"
    [ "$status" -ne 0 ]
    [ ! -e lease.json ]
  done
  rm -rf "$RECOVERY_STATE" lease.json
  : > "$MOCK_LOG"
  run env REAL_RESTORE_PREFLIGHT=true EXTRA_LIVE=true bash harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"live deployment membership"* ]]
  run grep -q '^wipe$' "$MOCK_LOG"
  [ "$status" -ne 0 ]
  [ ! -e lease.json ]

  rm -rf "$RECOVERY_STATE"
  rm -f lease.json
  : > "$MOCK_LOG"
  run env REAL_RESTORE_PREFLIGHT=true BAD_STATE=none bash harness.sh
  [ "$status" -eq 0 ]
  grep -q '^wipe$' "$MOCK_LOG"
  jq -e '.status == "reset-ready"' "$RECOVERY_STATE/restore-state.json"
}

@test "reset rejects missing preview or wrong backup-bound confirmation before cluster access" {
  cat >> harness.sh << 'EOF'
recovery_validate_package() { echo validation >> "$MOCK_LOG"; }
recovery_reset /manifest /archive backup-20260101000000-1 "$FIXTURE_ROOT/new-state" "${CONFIRMATION:-RESET-backup-20260101000000-1}"
EOF
  run bash harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"run recovery-plan first"* ]]
  [ ! -s "$MOCK_LOG" ]
  CONFIRMATION=RESET-other run bash harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"RESET-<backup-id>"* ]]
  [ ! -s "$MOCK_LOG" ]
}

@test "reset inventory requires complete retained membership, release, group and stable ownership" {
  cat >> harness.sh << 'EOF'
restore_state=$FIXTURE_ROOT/state
recovery_inventory_source=previous
jq -n '{reset:{}}' > "$restore_state/restore-state.json"
jq -n '["recipes","old-only"] | map({metadata:{name:.,
  labels:{"recipe-db.io/startup-group":"backend"}},
  spec:{template:{metadata:{annotations:{"recipe-db/release":"old-release"}}}}})' \
  > "$work/reset-expected-live.json"
printf '[{"metadata":{"name":"recipes"}}]\n' > "$work/reset-startup-rendered.json"
jq -n --arg ns "$namespace" '{items:(["recipes","old-only"] | map(
  {metadata:{name:.,namespace:$ns,uid:(. + "-uid"),resourceVersion:"1",
    labels:{"app.kubernetes.io/part-of":"recipe-db","app.kubernetes.io/name":.,
      "recipe-db.io/startup-group":"backend"}},
   spec:{replicas:0,template:{metadata:{annotations:{"recipe-db/release":"old-release"}}}},
   status:{replicas:0,readyReplicas:0}}))}' > live.json
kube() { cat live.json; }
recovery_validate_live_deployments stopped
cp live.json original.json
for mutation in missing release group uid owner running extra; do
  jq --arg mutation "$mutation" '
    if $mutation == "missing" then .items |= map(select(.metadata.name != "old-only"))
    elif $mutation == "release" then .items[0].spec.template.metadata.annotations["recipe-db/release"]="other"
    elif $mutation == "group" then .items[0].metadata.labels["recipe-db.io/startup-group"]="gateway"
    elif $mutation == "uid" then .items[0].metadata.uid="replacement"
    elif $mutation == "owner" then .items[0].metadata.ownerReferences=[{uid:"owner"}]
    elif $mutation == "running" then .items[0].spec.replicas=1
    else .items += [.items[0] | .metadata.name="extra"] end' original.json > live.json
  if recovery_validate_live_deployments stopped; then exit 1; fi
done
jq '.[].metadata.labels |= del(."recipe-db.io/startup-group")' \
  "$work/reset-expected-live.json" > "$work/legacy.next"
mv "$work/legacy.next" "$work/reset-expected-live.json"
jq '.items[].metadata.labels |= del(."recipe-db.io/startup-group")' original.json > live.json
recovery_validate_live_deployments stopped
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
}

@test "reset rejects ambiguous restore phases and unsynchronized selected evidence" {
  cat >> harness.sh << 'EOF'
restore_state=$FIXTURE_ROOT/state
printf '[]\n' > "$work/reset-startup-rendered.json"
kube() { cat cluster-state.json; }
for phase in installing-stopped-workloads import-unknown rebuilding reset-unknown discard-preview; do
  jq -n --arg phase "$phase" '{phase:$phase,status:"recovery-required",
    artifact:"selected",revision:"revision",holder:"holder",leaseUid:"lease",
    priorWorkloads:[],import:{status:"complete"},reset:{}}' > "$restore_state/restore-state.json"
  jq -n --rawfile state "$restore_state/restore-state.json" --arg ns "$namespace" \
    '{metadata:{namespace:$ns,labels:{"app.kubernetes.io/part-of":"recipe-db"}},
      data:{"restore-state.json":($state | fromjson | .phase="different" | tojson)}}' > cluster-state.json
  if recovery_prepare_live_inventory "$restore_state"; then exit 1; fi
done
jq '.phase="import-recipes"' "$restore_state/restore-state.json" > "$work/state.next"
mv "$work/state.next" "$restore_state/restore-state.json"
jq -n --rawfile state "$restore_state/restore-state.json" --arg ns "$namespace" \
  '{metadata:{namespace:$ns,labels:{"app.kubernetes.io/part-of":"recipe-db"}},
    data:{"restore-state.json":$state}}' > cluster-state.json
recovery_prepare_live_inventory "$restore_state"
[[ $recovery_inventory_source == selected ]]
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
}

@test "idle reset validates live deployments against the selected release or an empty target" {
  cat >> harness.sh << 'EOF'
restore_state=$FIXTURE_ROOT/state
artifact=selected-release
revision=selected-revision
jq -n --arg artifact "$artifact" '[{kind:"Deployment",
  metadata:{name:"recipes",namespace:"recipe-db",
    labels:{"app.kubernetes.io/part-of":"recipe-db","app.kubernetes.io/name":"recipes",
      "recipe-db.io/startup-group":"backend"}},
  spec:{template:{metadata:{annotations:{"recipe-db/release":$artifact}},
    spec:{containers:[{name:"recipes",image:"selected-image",command:["server"]}],
      initContainers:[{name:"gate",image:"selected-gate"}]}}}}]' \
  > "$work/reset-startup-rendered.json"
jq -n '{status:"reset-planned",phase:"discard-preview",reset:{}}' \
  > "$restore_state/restore-state.json"
kube() { cat live.json; }
printf '{"items":[]}\n' > live.json
recovery_prepare_live_inventory "$restore_state"
[[ $recovery_inventory_source == empty ]]
recovery_validate_live_deployments
rm "$work/reset-initial-live.json"
jq '{items:[.[] | .metadata.uid="uid" | .metadata.resourceVersion="1"]}' \
  "$work/reset-startup-rendered.json" > live.json
recovery_prepare_live_inventory "$restore_state"
[[ $recovery_inventory_source == selected ]]
recovery_validate_live_deployments
cp live.json original.json
for mutation in release missing extra uid image command gate; do
  jq --arg mutation "$mutation" '
    if $mutation == "release" then .items[0].spec.template.metadata.annotations["recipe-db/release"]="other"
    elif $mutation == "missing" then .items=[]
    elif $mutation == "extra" then .items += [.items[0] | .metadata.name="extra"]
    elif $mutation == "image" then .items[0].spec.template.spec.containers[0].image="other"
    elif $mutation == "command" then .items[0].spec.template.spec.containers[0].command=["other"]
    elif $mutation == "gate" then .items[0].spec.template.spec.initContainers[0].image="other"
    else .items[0].metadata.uid="replacement" end' original.json > live.json
  if recovery_validate_live_deployments; then exit 1; fi
done
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
}

@test "idle reset refuses a drifted image before acquiring a Lease or clearing storage" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
recovery_summary() { :; }
recovery_preflight_restore_workloads() {
  jq -n --arg artifact "$artifact" '[{metadata:{name:"recipes",namespace:"recipe-db",
    labels:{"app.kubernetes.io/part-of":"recipe-db","app.kubernetes.io/name":"recipes"}},
    spec:{template:{metadata:{annotations:{"recipe-db/release":$artifact}},
      spec:{containers:[{name:"recipes",image:"selected-image"}]}}}}]' \
    > "$work/reset-startup-rendered.json"
}
recovery_prepare_live_inventory() { real_recovery_prepare_live_inventory "$@"; }
recovery_validate_live_deployments() { real_recovery_validate_live_deployments "$@"; }
kube() {
  jq '{items:[.[] | .metadata.uid="uid" | .metadata.resourceVersion="1" |
    .spec.template.spec.containers[0].image="drifted-image"]}' \
    "$work/reset-startup-rendered.json"
}
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
EOF
  run bash harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"cannot validate live deployments"* ]]
  [ ! -e lease.json ]
  run grep -q '^wipe$' "$MOCK_LOG"
  [ "$status" -ne 0 ]
}

@test "interrupted idle reset reuses the synchronized selected inventory without prior workloads" {
  cat >> harness.sh << 'EOF'
restore_state=$FIXTURE_ROOT/state
artifact=selected-release
revision=selected-revision
jq -n --arg artifact "$artifact" '[{metadata:{name:"recipes",namespace:"recipe-db",
  labels:{"app.kubernetes.io/part-of":"recipe-db","app.kubernetes.io/name":"recipes"}},
  spec:{template:{metadata:{annotations:{"recipe-db/release":$artifact}},
    spec:{containers:[{name:"recipes",image:"selected-image"}]}}}}]' \
  > "$work/reset-startup-rendered.json"
jq -n --arg artifact "$artifact" --arg revision "$revision" '
  {backupId:"backup",artifact:$artifact,revision:$revision,holder:"holder",leaseUid:"lease",
    status:"recovery-required",phase:"clearing-application-data",
    reset:{liveInventory:{source:"selected",artifact:$artifact,revision:$revision,
      entries:[{name:"recipes",uid:"original"}],removed:[],pending:null}}}' \
  > "$restore_state/restore-state.json"
jq -n --arg ns "$namespace" --rawfile state "$restore_state/restore-state.json" \
  '{metadata:{namespace:$ns,labels:{"app.kubernetes.io/part-of":"recipe-db"}},
    data:{"restore-state.json":$state}}' > cluster-state.json
jq '{items:[.[] | .metadata.uid="original" | .metadata.resourceVersion="1"]}' \
  "$work/reset-startup-rendered.json" > live.json
kube() {
  if [[ $* == 'get configmap recipe-db-restore -o json' ]]; then cat cluster-state.json
  else cat live.json; fi
}
recovery_prepare_live_inventory "$restore_state"
[[ $recovery_inventory_source == selected ]]
recovery_validate_live_deployments
jq '.items[0].metadata.uid="replacement"' live.json > changed.json
mv changed.json live.json
if recovery_validate_live_deployments; then exit 1; fi
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
}

@test "unavailable pending restore can rebuild its selected live inventory" {
  cat >> harness.sh << 'EOF'
restore_state=$FIXTURE_ROOT/state
artifact=selected-release
revision=selected-revision
jq -n --arg artifact "$artifact" '[{kind:"Deployment",
  metadata:{name:"recipes",namespace:"recipe-db",
    labels:{"app.kubernetes.io/part-of":"recipe-db","app.kubernetes.io/name":"recipes"}},
  spec:{template:{metadata:{annotations:{"recipe-db/release":$artifact}}}}}]' \
  > "$work/reset-startup-rendered.json"
jq -n --arg artifact "$artifact" --arg revision "$revision" '
  {backupId:"backup-20260101000000-1",artifact:$artifact,revision:$revision,
    holder:"holder",leaseUid:"lease",phase:"pending-signoff",status:"awaiting-signoff",
    import:{status:"complete"},readChecks:{status:"unavailable"},
    priorWorkloads:[{name:"recipes",release:$artifact,replicas:1}],
    reset:{liveInventory:{source:"empty",entries:[],removed:[],pending:null}}}' \
  > "$restore_state/restore-state.json"
jq -n --arg ns "$namespace" --rawfile state "$restore_state/restore-state.json" \
  '{metadata:{namespace:$ns,labels:{"app.kubernetes.io/part-of":"recipe-db"}},
    data:{"restore-state.json":$state}}' > cluster-state.json
jq '{items:[.[] | .metadata.uid="new-uid" | .metadata.resourceVersion="1"]}' \
  "$work/reset-startup-rendered.json" > live.json
kube() {
  if [[ $* == 'get configmap recipe-db-restore -o json' ]]; then cat cluster-state.json
  else cat live.json; fi
}
recovery_prepare_live_inventory "$restore_state"
[[ $recovery_inventory_source == selected && $recovery_new_inventory_generation == true ]]
jq -e '.status == "awaiting-signoff" and .readChecks.status == "unavailable"' \
  "$restore_state/restore-state.json"
recovery_validate_live_deployments
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
}

@test "reset accepts retained saved replicas after a completed workload apply" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
render() {
  jq -n --arg artifact "$artifact" '
  ["recipes","browse"] |
  map({kind:"Deployment",metadata:{name:.,namespace:"recipe-db",
      labels:{"app.kubernetes.io/part-of":"recipe-db","app.kubernetes.io/name":.}},
    spec:{replicas:1,template:{metadata:{annotations:{"recipe-db/release":$artifact}},
      spec:{containers:[{name:.}]}}}})' > "$work/rendered.json"
  jq -r '.[] | "---\n" + @json' "$work/rendered.json" > "$work/rendered.yml"
}
recovery_preflight_restore_workloads() {
  restore_prepare_workloads "$1/restore-state.json"
  cp "$work/rendered.json" "$work/reset-startup-rendered.json"
}
recovery_prepare_live_inventory() { real_recovery_prepare_live_inventory "$@"; }
recovery_validate_live_deployments() { real_recovery_validate_live_deployments "$@"; }
recovery_delete_old_deployments() { real_recovery_delete_old_deployments "$@"; }
recovery_summary() { :; }
recovery_stop_workers() {
  echo workers-stopped >> "$MOCK_LOG"
  jq '.items[] |= (.spec.replicas=0 | .status={replicas:0,readyReplicas:0})' live.json > "$work/live.next"
  mv "$work/live.next" live.json
}
kube() {
  case "$1 $2" in
    "get configmap") cat cluster-state.json ;;
    "get deployments") cat live.json ;;
    "get deployments,statefulsets,replicasets,replicationcontrollers,daemonsets,jobs,cronjobs,horizontalpodautoscalers,pods")
      printf '{"items":[]}\n' ;;
    "apply -f") cp "$3" cluster-state.json ;;
    *) return 1 ;;
  esac
}
recovery_identity
jq --slurpfile manifest "$MANIFEST" '. + {version:1,backupId:$manifest[0].backupId,
  artifact:$manifest[0].source.artifact,revision:$manifest[0].source.revision,
  holder:"holder",leaseUid:"lease-1",phase:"import-recipes",status:"recovery-required",
  priorWorkloads:(["recipes","browse"] |
    map({name:.,release:$manifest[0].source.artifact,
      replicas:(if . == "browse" then 0 else 1 end),mode:"production"}))}' \
  "$work/reset-identity.json" > "$FIXTURE_ROOT/saved.json"
mkdir -m 700 "$RECOVERY_STATE"
cp "$FIXTURE_ROOT/saved.json" "$RECOVERY_STATE/restore-state.json"
jq -n --arg ns "$namespace" --rawfile state "$FIXTURE_ROOT/saved.json" \
  '{metadata:{namespace:$ns,labels:{"app.kubernetes.io/part-of":"recipe-db"}},
    data:{"restore-state.json":$state}}' > cluster-state.json
artifact=$(jq -er .source.artifact "$MANIFEST")
render
jq '{items:[.[] | .metadata.uid=(.metadata.name + "-uid") |
  .metadata.resourceVersion="1"]}' "$work/rendered.json" > live.json
cluster_operation_lock_acquire holder restore "$artifact"
jq '.metadata.annotations["recipe-db/phase"]="recovery-required"' lease.json > lease.next
mv lease.next lease.json
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
jq -e '.status == "reset-ready" and any(.priorWorkloads[]; .name == "browse" and .replicas == 0)' \
  "$RECOVERY_STATE/restore-state.json"
grep -q '^wipe$' "$MOCK_LOG"
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
}

@test "old-only cleanup uses exact delete preconditions behind the guard and barrier" {
  cat >> harness.sh << 'EOF'
restore_state=$FIXTURE_ROOT/state
recovery_inventory_source=previous
jq -n '{reset:{liveInventory:{source:"previous",entries:[
  {name:"old-only",uid:"old-uid"}],removed:[],pending:null}}}' > "$restore_state/restore-state.json"
jq -n '{source:"previous",entries:[{name:"old-only",uid:"old-uid"}],
  removed:[],pending:null}' > "$work/reset-prior-uid-journal.json"
jq -n '[{metadata:{name:"old-only",labels:{"recipe-db.io/startup-group":"backend"}},
  spec:{template:{metadata:{annotations:{"recipe-db/release":"old-release"}}}}}]' \
  > "$work/reset-expected-live.json"
printf '[]\n' > "$work/reset-startup-rendered.json"
jq -n --arg ns "$namespace" '{items:[{metadata:{name:"old-only",namespace:$ns,uid:"old-uid",
  resourceVersion:"17",labels:{"app.kubernetes.io/part-of":"recipe-db",
  "app.kubernetes.io/name":"old-only","recipe-db.io/startup-group":"backend"}},
  spec:{replicas:0,template:{metadata:{annotations:{"recipe-db/release":"old-release"}}}},
  status:{replicas:0,readyReplicas:0}}]}' > live.json
kube() {
  case "$1" in
    get) cat live.json ;;
    delete)
      jq -e '.preconditions == {uid:"old-uid",resourceVersion:"18"}' "$5" >/dev/null
      printf 'delete\n' >> "$MOCK_LOG"
      printf '{"items":[]}\n' > live.json ;;
    wait) : ;;
    *) return 1 ;;
  esac
}
restore_guard_check() {
  echo guard >> "$MOCK_LOG"
  [[ ${CASE:-success} != lost-guard || ! -f "$work/pods-waited" ]]
}
recovery_assert_lease() { echo lease >> "$MOCK_LOG"; }
recovery_assert_identity() { echo identity >> "$MOCK_LOG"; }
restore_verify_installed_public_barrier() { echo barrier >> "$MOCK_LOG"; }
backup_wait_pods_gone() {
  echo pods-gone >> "$MOCK_LOG"
  touch "$work/pods-waited"
  jq --arg case "${CASE:-success}" '.items[0].metadata.resourceVersion="18"
    | if $case == "replacement" then .items[0].metadata.uid="replacement" else . end' \
    live.json > "$work/live.next"
  mv "$work/live.next" live.json
}
restore_cluster_state=false
recovery_validate_live_deployments stopped
if [[ ${CASE:-success} != success ]]; then
  if recovery_delete_old_deployments; then exit 1; fi
  ! grep -q '^delete$' "$MOCK_LOG"
  exit 0
fi
recovery_delete_old_deployments
jq -e '.reset.liveInventory.removed == ["old-only"] and .reset.liveInventory.pending == null' \
  "$restore_state/restore-state.json"
grep -q '^guard$' "$MOCK_LOG"
grep -q '^barrier$' "$MOCK_LOG"
grep -q '^pods-gone$' "$MOCK_LOG"
grep -q '^delete$' "$MOCK_LOG"
[[ $(grep -c '^guard$' "$MOCK_LOG") == 2 ]]
EOF
  for case in success lost-guard replacement; do
    rm -f work/reset-initial-live.json work/pods-waited
    : > "$MOCK_LOG"
    run env CASE="$case" bash harness.sh
    [ "$status" -eq 0 ]
  done
}

@test "reset validates a closed-release handoff against its exact live release" {
  cat >> harness.sh << 'EOF'
RECOVERY_STATE=$FIXTURE_ROOT/state
restore_state=$RECOVERY_STATE
jq -n '{status:"reset-planned",phase:"discard-preview",
  reset:{liveInventory:null,pendingRestore:false,previousRestore:null,
    adoptedStandaloneRestore:false},restoreMode:null}' \
  > "$RECOVERY_STATE/restore-state.json"
jq -n '[{metadata:{name:"api"}}]' > "$work/reset-startup-rendered.json"
cat > lease.json <<'LEASE'
{"metadata":{"uid":"lease-1","labels":{"app.kubernetes.io/part-of":"recipe-db"},
  "annotations":{"recipe-db/operation":"restore","recipe-db/phase":"recovery-ready",
    "recipe-db/release":"source-release"}},"spec":{"holderIdentity":"reset-holder"}}
LEASE
cat > live.json <<'LIVE'
{"items":[{"metadata":{"name":"api","namespace":"recipe-db","uid":"api-uid",
  "resourceVersion":"1","labels":{"app.kubernetes.io/part-of":"recipe-db",
  "app.kubernetes.io/name":"api","recipe-db.io/startup-group":"backend"}},
  "spec":{"replicas":0,"template":{"metadata":{"labels":{"app.kubernetes.io/name":"api",
  "recipe-db.io/startup-group":"backend"},"annotations":{"recipe-db/release":"candidate-release"}},
  "spec":{"containers":[{"name":"api","image":"candidate-image","command":["run"]}]}}},
  "status":{"replicas":0,"readyReplicas":0}}]}
LIVE
cluster_operation_lock_status() { cat lease.json; }
recovery_read_handoff() {
  jq -e '.metadata.annotations["recipe-db/phase"] == "recovery-ready"' <<< "$1" > /dev/null
  jq -n '{targetArtifact:"candidate-release"}' > "$work/recovery-handoff.json"
}
pull_release() {
  [[ $1 == candidate-release ]] || return 1
  artifact=$1
  revision=candidate-revision
}
render() {
  cat > "$work/rendered.yml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: api
  namespace: recipe-db
  labels:
    app.kubernetes.io/part-of: recipe-db
    app.kubernetes.io/name: api
    recipe-db.io/startup-group: backend
spec:
  replicas: 1
  template:
    metadata:
      labels:
        app.kubernetes.io/name: api
        recipe-db.io/startup-group: backend
      annotations:
        recipe-db/release: candidate-release
    spec:
      containers:
        - name: api
          image: candidate-image
          command: [run]
YAML
}
kube() {
  [[ $* == 'get deployments -o json' ]] || return 1
  cat live.json
}
recovery_prepare_live_inventory "$RECOVERY_STATE"
[[ $recovery_inventory_source == handoff ]]
[[ $recovery_handoff_inventory_artifact == candidate-release ]]
[[ $recovery_handoff_inventory_revision == candidate-revision ]]
recovery_validate_live_deployments stopped
jq '.items[0].spec.template.metadata.annotations["recipe-db/release"]="source-release"' \
  live.json > live.next
mv live.next live.json
if recovery_validate_live_deployments stopped; then exit 1; fi
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
}

@test "cleanup retry reconciles pending old-only deletion before other names" {
  cat >> harness.sh << 'EOF'
restore_state=$FIXTURE_ROOT/state
recovery_inventory_source=previous
jq -n '{reset:{liveInventory:{source:"previous",entries:[
  {name:"old-a",uid:"a-uid"},{name:"old-b",uid:"b-uid"}],
  removed:[],pending:"old-b"}}}' > "$restore_state/restore-state.json"
jq -n '{source:"previous",entries:[{name:"old-a",uid:"a-uid"},
  {name:"old-b",uid:"b-uid"}],removed:[],pending:null}' > "$work/reset-prior-uid-journal.json"
jq -n '["old-a","old-b"] | map({metadata:{name:.},
  spec:{template:{metadata:{annotations:{"recipe-db/release":"old-release"}}}}})' \
  > "$work/reset-expected-live.json"
printf '[]\n' > "$work/reset-startup-rendered.json"
jq -n --arg ns "$namespace" '{items:[{metadata:{name:"old-a",namespace:$ns,uid:"a-uid",
  resourceVersion:"17",labels:{"app.kubernetes.io/part-of":"recipe-db",
  "app.kubernetes.io/name":"old-a"}},
  spec:{replicas:0,template:{metadata:{annotations:{"recipe-db/release":"old-release"}}}},
  status:{replicas:0,readyReplicas:0}}]}' > live.json
kube() {
  case "$1" in
    get) cat live.json ;;
    delete)
      jq -e '.preconditions == {uid:"a-uid",resourceVersion:"17"}' "$5" >/dev/null
      jq -e '.reset.liveInventory.removed == ["old-b"] and
        .reset.liveInventory.pending == "old-a"' "$restore_state/restore-state.json" >/dev/null
      printf '{"items":[]}\n' > live.json ;;
    wait) : ;;
    *) return 1 ;;
  esac
}
restore_guard_check() { :; }
recovery_assert_lease() { :; }
recovery_assert_identity() { :; }
restore_verify_installed_public_barrier() { :; }
backup_wait_pods_gone() { :; }
restore_cluster_state=false
recovery_validate_live_deployments stopped
jq '(.reset.liveInventory.entries[] | select(.name == "old-b") | .uid)="replacement"' \
  "$restore_state/restore-state.json" > "$work/state.next"
mv "$work/state.next" "$restore_state/restore-state.json"
if recovery_validate_live_deployments stopped; then exit 1; fi
jq '(.reset.liveInventory.entries[] | select(.name == "old-b") | .uid)="b-uid"' \
  "$restore_state/restore-state.json" > "$work/state.next"
mv "$work/state.next" "$restore_state/restore-state.json"
recovery_delete_old_deployments
jq -e '.reset.liveInventory.removed == ["old-b","old-a"] and .reset.liveInventory.pending == null' \
  "$restore_state/restore-state.json"
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
}

@test "cleanup journal cannot excuse a missing selected-release workload" {
  cat >> harness.sh << 'EOF'
restore_state=$FIXTURE_ROOT/state
recovery_inventory_source=previous
jq -n '[{metadata:{name:"shared"},spec:{template:{metadata:{annotations:{"recipe-db/release":"old"}}}}}]' \
  > "$work/reset-expected-live.json"
printf '[{"metadata":{"name":"shared"}}]\n' > "$work/reset-startup-rendered.json"
kube() { printf '{"items":[]}\n'; }
for journal in '{"removed":["shared"],"pending":null}' '{"removed":[],"pending":"shared"}'; do
  jq -n --argjson journal "$journal" \
    '{reset:{liveInventory:({source:"previous",entries:[{name:"shared",uid:"uid"}]} + $journal)}}' \
    > "$restore_state/restore-state.json"
  if recovery_validate_live_deployments stopped; then exit 1; fi
done
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
}

@test "pending restore handoff accepts unavailable reads while preserving exact Lease checks" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
work="$FIXTURE_ROOT/work"
mkdir -p "$work"
target=pi
cluster=recipe-db-pi
context=recipe-db-pi
namespace=recipe-db
backup_id=selected-backup
release_root="$FIXTURE_ROOT/release"
artifact=ghcr.io/dhhyi/recipe-db-releases@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
revision=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
recovery_identity() { printf '{}\n' > "$work/reset-identity.json"; }
production_restore_identity_matches() { return 0; }
pull_release() { return 77; }
kube() { cat "$work/cluster-configmap.json"; }
jq -n --arg artifact "$artifact" --arg revision "$revision" '{
  version:1,target:"pi",cluster:"recipe-db-pi",context:"recipe-db-pi",namespace:"recipe-db",
  status:"awaiting-signoff",phase:"pending-signoff",import:{status:"complete"},
  readChecks:{status:"unavailable"},writesMayHaveOpened:false,
  backupId:"backup-20260101000000-1",artifact:$artifact,revision:$revision,
  holder:"restore-holder",leaseUid:"restore-lease"
}' > "$work/pending-state.json"
jq -n --arg ns "$namespace" --slurpfile saved "$work/pending-state.json" '{
  metadata:{namespace:$ns,labels:{"app.kubernetes.io/part-of":"recipe-db"}},
  data:{"restore-state.json":($saved[0] | tojson)}
}' > "$work/cluster-configmap.json"
lease=$(jq -n --arg artifact "$artifact" '{
  spec:{holderIdentity:"restore-holder"},
  metadata:{uid:"restore-lease",labels:{"app.kubernetes.io/part-of":"recipe-db"},
    annotations:{"recipe-db/operation":"restore","recipe-db/release":$artifact,
      "recipe-db/phase":"awaiting-signoff"}}
}')
recovery_validate_pending_restore_handoff "$lease"
EOF
  run bash harness.sh
  [ "$status" -eq 77 ]
  [[ $output != *"pending restore state, target, read checks"* ]]
}

@test "cross-release pending restore preview preserves old evidence without reusing its workloads" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
recovery_validate_pending_restore_handoff() {
  cp "$FIXTURE_ROOT/pending.json" "$work/pending-restore-state.json"
  jq -n --slurpfile pending "$work/pending-restore-state.json" \
    '{data:{"restore-state.json":($pending[0] | tojson)}}' > "$work/pending-restore-configmap.json"
}
recovery_summary() { :; }
cluster_operation_lock_status() { echo '{}'; }
recovery_identity
jq --slurpfile identity "$work/reset-identity.json" \
  '. + $identity[0] | . + {version:1,status:"awaiting-signoff",phase:"pending-signoff",
    backupId:"old-backup",artifact:"old-release",revision:"old-revision",
    priorWorkloads:[{name:"old-only",replicas:1,release:"old-release"}]}' \
  "$work/reset-identity.json" > "$FIXTURE_ROOT/pending.json"
mkdir -m 700 "$RECOVERY_STATE"
cp "$FIXTURE_ROOT/pending.json" "$RECOVERY_STATE/restore-state.json"
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
jq -e --slurpfile pending "$FIXTURE_ROOT/pending.json" \
  '.artifact != "old-release" and (has("priorWorkloads") | not)
    and .reset.pendingRestoreState == $pending[0]
    and .reset.pendingRestoreState.priorWorkloads[0].name == "old-only"' \
  "$RECOVERY_STATE/restore-state.json"
jq '.source.artifact="old-release" | .source.revision="old-revision"' "$MANIFEST" > "$work/manifest.next"
mv "$work/manifest.next" "$MANIFEST"
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
jq -e --slurpfile pending "$FIXTURE_ROOT/pending.json" \
  '.artifact == "old-release" and .priorWorkloads == $pending[0].priorWorkloads
    and .reset.pendingRestoreState == $pending[0]' "$RECOVERY_STATE/restore-state.json"
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
  [[ $output == *"rendered default replica counts and modes"* ]]
}

@test "cross-release reset handoff retains the complete prior restore evidence" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
recovery_validate_pending_restore_handoff() {
  cp "$FIXTURE_ROOT/pending.json" "$work/pending-restore-state.json"
  jq -n --slurpfile pending "$work/pending-restore-state.json" \
    '{data:{"restore-state.json":($pending[0] | tojson)}}' > "$work/pending-restore-configmap.json"
  recovery_pending_guard_backup_id=
}
recovery_summary() { :; }
recovery_identity
jq '. + {version:1,status:"awaiting-signoff",phase:"pending-signoff",
  backupId:"old-backup",artifact:"old-release",revision:"old-revision",
  holder:"old-holder",leaseUid:"lease-1",
  priorWorkloads:[{name:"old-only",replicas:2,release:"old-release",mode:"maintenance"}],
  evidence:{operatorNote:"retain this"}}' "$work/reset-identity.json" > "$FIXTURE_ROOT/pending.json"
mkdir -m 700 "$RECOVERY_STATE"
cp "$FIXTURE_ROOT/pending.json" "$RECOVERY_STATE/restore-state.json"
cluster_operation_lock_acquire old-holder restore old-release
jq '.metadata.annotations["recipe-db/phase"]="awaiting-signoff"' lease.json > lease.next
mv lease.next lease.json
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
jq -e --slurpfile pending "$FIXTURE_ROOT/pending.json" \
  '.status == "reset-ready" and .reset.previousRestore == $pending[0]
    and (has("priorWorkloads") | not)' "$RECOVERY_STATE/restore-state.json"
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
  grep -q '^wipe$' "$MOCK_LOG"
}

reset_cross_release_fixture() {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
recovery_validate_pending_restore_handoff() {
  cp "$FIXTURE_ROOT/pending.json" "$work/pending-restore-state.json"
  jq -n --slurpfile pending "$work/pending-restore-state.json" \
    '{data:{"restore-state.json":($pending[0] | tojson)}}' > "$work/pending-restore-configmap.json"
  recovery_pending_guard_backup_id=
}
application_project_metadata_to_jsonl() {
  printf '%s\n' '{"name":"common","category":"backend"}' \
    '{"name":"old-only","category":"backend"}' > "$2"
}
render() {
  application_project_metadata_to_jsonl ignored "$work/projects.jsonl"
  jq -nr --arg artifact "$artifact" --arg ns "$namespace" '
    (if $artifact == "old-release" then ["common","old-only"] else ["common","new-only"] end)[] |
    {kind:"Deployment",metadata:{name:.,namespace:$ns,
      labels:{"app.kubernetes.io/part-of":"recipe-db","app.kubernetes.io/name":.}},
      spec:{replicas:1,template:{metadata:{annotations:{"recipe-db/release":$artifact}},
        spec:{containers:[{name:.}]}}}} | "---\n" + @json' > "$work/rendered.yml"
}
recovery_preflight_restore_workloads() {
  yq -o=json -I=0 'select(.kind == "Deployment")' "$work/rendered.yml" |
    jq -s '.' > "$work/reset-startup-rendered.json"
  if jq -e 'has("priorWorkloads")' "$1/restore-state.json" > /dev/null; then
    restore_prepare_workloads "$1/restore-state.json"
  fi
}
recovery_prepare_live_inventory() { real_recovery_prepare_live_inventory "$@"; }
recovery_validate_live_deployments() { real_recovery_validate_live_deployments "$@"; }
recovery_delete_old_deployments() { real_recovery_delete_old_deployments "$@"; }
recovery_summary() { :; }
recovery_stop_workers() {
  echo workers-stopped >> "$MOCK_LOG"
  jq '.items[] |= (.spec.replicas=0 | .status={replicas:0,readyReplicas:0}
    | .metadata.resourceVersion="2")' live.json > "$work/live.next"
  mv "$work/live.next" live.json
}
backup_wait_pods_gone() { echo pods-gone >> "$MOCK_LOG"; }
kube() {
  case "$1 $2" in
    "get configmap") cat cluster-state.json ;;
    "get deployments") cat live.json ;;
    "get deployments,statefulsets,replicasets,replicationcontrollers,daemonsets,jobs,cronjobs,horizontalpodautoscalers,pods")
      printf '{"items":[]}\n' ;;
    "apply -f") cp "$3" cluster-state.json ;;
    "delete --raw")
      echo delete >> "$MOCK_LOG"
      [[ ${CASE:-success} != fail ]] || return 1
      jq '.items |= map(select(.metadata.name != "old-only"))' live.json > "$work/live.next"
      mv "$work/live.next" live.json ;;
    "wait --for=delete") : ;;
    *) return 1 ;;
  esac
}
recovery_identity
jq '. + {version:1,status:"awaiting-signoff",phase:"pending-signoff",
  backupId:"old-backup",artifact:"old-release",revision:"old-revision",
  holder:"old-holder",leaseUid:"lease-1",priorWorkloads:[
    {name:"common",replicas:1,release:"old-release",mode:"production"},
    {name:"old-only",replicas:1,release:"old-release",mode:"production"}]}' \
  "$work/reset-identity.json" > "$FIXTURE_ROOT/pending.json"
jq -n --arg ns "$namespace" '{items:(["common","old-only"] |
  map({metadata:{name:.,namespace:$ns,uid:(. + "-uid"),resourceVersion:"1",
    labels:{"app.kubernetes.io/part-of":"recipe-db","app.kubernetes.io/name":.}},
    spec:{replicas:1,template:{metadata:{annotations:{"recipe-db/release":"old-release"}}}},
    status:{replicas:1,readyReplicas:1}}))}' > live.json
mkdir -m 700 "$RECOVERY_STATE"
cp "$FIXTURE_ROOT/pending.json" "$RECOVERY_STATE/restore-state.json"
cluster_operation_lock_acquire old-holder restore old-release
jq '.metadata.annotations["recipe-db/phase"]="awaiting-signoff"' lease.json > lease.next
mv lease.next lease.json
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
if [[ ${CASE:-success} == import-retry || ${CASE:-success} == rebuild-retry ||
  ${CASE:-success} == signoff-retry || ${CASE:-success} == journal-pending ||
  ${CASE:-success} == cluster-mismatch || ${CASE:-success} == selected-reset-retry ||
  ${CASE:-success} == import-shared-replaced || ${CASE:-success} == signoff-shared-replaced ||
  ${CASE:-success} == legacy-selected || ${CASE:-success} == selected-reset-legacy ||
  ${CASE:-success} == signoff-interrupted || ${CASE:-success} == signoff-interrupted-replaced ||
  ${CASE:-success} == signoff-interrupted-mismatch || ${CASE:-success} == signoff-interrupted-synced ||
  ${CASE:-success} == signoff-interrupted-synced-replaced ]]; then
  jq '.reset.liveInventory' "$RECOVERY_STATE/restore-state.json" > "$FIXTURE_ROOT/previous-journal.json"
  restore_run() {
    [[ $6 == existing-reset ]] || return 1
    jq --arg case "$CASE" --arg release "$artifact" '
      .restoreMode="existing-reset" | .leaseUid=.reset.leaseUid
      | .priorWorkloads=[{name:"common",replicas:1,release:$release,mode:"production"},
        {name:"new-only",replicas:1,release:$release,mode:"production"}]
      | .writesMayHaveOpened=false | .import={status:"complete"}
      | if ($case | startswith("signoff-")) then
          .status="awaiting-signoff" | .phase="pending-signoff" | .readChecks={status:"passed"}
        else .status="recovery-required" |
          .phase=(if ($case == "import-retry" or $case == "import-shared-replaced") then "import-recipes" else "rebuilding" end)
        end' "$RECOVERY_STATE/restore-state.json" > "$work/state.next"
    mv "$work/state.next" "$RECOVERY_STATE/restore-state.json"
    [[ $CASE == signoff-* ]]
  }
  if recovery_restore "$RECOVERY_STATE" "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "RESTORE-$BACKUP_ID"; then
    [[ $CASE == signoff-* ]]
  else
    [[ $CASE != signoff-* ]]
  fi
  if [[ $CASE == journal-pending ]]; then
    jq '.reset.liveInventory.pending="old-only"' \
      "$RECOVERY_STATE/restore-state.json" > "$work/state.next"
    mv "$work/state.next" "$RECOVERY_STATE/restore-state.json"
  fi
  if [[ $CASE == legacy-selected ]]; then
    jq '.reset.liveInventory={source:"selected",entries:[
      {name:"common",uid:"common-uid"},{name:"new-only",uid:"new-only-created-uid"}],
      removed:[],pending:null}' "$RECOVERY_STATE/restore-state.json" > "$work/state.next"
    mv "$work/state.next" "$RECOVERY_STATE/restore-state.json"
  fi
  jq -n --arg ns "$namespace" --rawfile state "$RECOVERY_STATE/restore-state.json" \
    '{metadata:{namespace:$ns,labels:{"app.kubernetes.io/part-of":"recipe-db"}},
      data:{"restore-state.json":$state}}' > cluster-state.json
  if [[ $CASE == cluster-mismatch ]]; then
    jq '(.data["restore-state.json"] | fromjson | .priorWorkloads[0].replicas=9 | tojson) as $changed
      | .data["restore-state.json"]=$changed' cluster-state.json > "$work/cluster.next"
    mv "$work/cluster.next" cluster-state.json
  fi
  if [[ $CASE == signoff-* ]]; then
    cp "$RECOVERY_STATE/restore-state.json" "$FIXTURE_ROOT/pending.json"
    cluster_operation_lock_update awaiting-signoff
  else
    cluster_operation_lock_update recovery-required
  fi
  render
  yq -o=json -I=0 'select(.kind == "Deployment")' "$work/rendered.yml" |
    jq -s '{items:[.[] | .metadata.uid=(if .metadata.name == "new-only" then
        "new-only-created-uid" else .metadata.name + "-uid" end) |
      .metadata.resourceVersion="3" | .status={replicas:1,readyReplicas:1}]}' > live.json
  if [[ $CASE == import-shared-replaced || $CASE == signoff-shared-replaced ]]; then
    jq '(.items[] | select(.metadata.name == "common") | .metadata.uid)="replacement-uid"' \
      live.json > "$work/live.next"
    mv "$work/live.next" live.json
  fi
  rm -f "$work/reset-initial-live.json"
  recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
  echo replan-completed >> "$MOCK_LOG"
  if [[ $CASE == signoff-* ]]; then
    jq -e --slurpfile previous "$FIXTURE_ROOT/previous-journal.json" '
      .reset.liveInventory == null and .reset.pendingRestoreState.reset.liveInventory == $previous[0]' \
      "$RECOVERY_STATE/restore-state.json"
  fi
  if [[ $CASE == signoff-interrupted* ]]; then
    jq '.reset.previousRestore=.reset.pendingRestoreState |
      del(.reset.pendingRestore,.reset.pendingRestoreState) |
      .status="in-progress" | .phase="reset-prepared" | .reset.leaseUid="lease-1"' \
      "$RECOVERY_STATE/restore-state.json" > "$work/state.next"
    mv "$work/state.next" "$RECOVERY_STATE/restore-state.json"
    cluster_operation_lock_update reset-prepared
    rm -f "$work/reset-initial-live.json"
    if [[ $CASE == signoff-interrupted-synced* ]]; then
      jq -n --arg ns "$namespace" --rawfile state "$RECOVERY_STATE/restore-state.json" \
        '{metadata:{namespace:$ns,labels:{"app.kubernetes.io/part-of":"recipe-db"}},
          data:{"restore-state.json":$state}}' > cluster-state.json
    fi
    if [[ $CASE == signoff-interrupted-replaced || $CASE == signoff-interrupted-synced-replaced ]]; then
      jq '(.items[] | select(.metadata.name == "common") | .metadata.uid)="replacement-uid"' \
        live.json > "$work/live.next"
      mv "$work/live.next" live.json
    elif [[ $CASE == signoff-interrupted-mismatch ]]; then
      jq '(.data["restore-state.json"] | fromjson |
        .reset.liveInventory.entries[0].uid="other-uid" | tojson) as $changed |
        .data["restore-state.json"]=$changed' cluster-state.json > "$work/cluster.next"
      mv "$work/cluster.next" cluster-state.json
    fi
  fi
  recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
  if [[ $CASE == signoff-* ]]; then
    jq -e --slurpfile previous "$FIXTURE_ROOT/previous-journal.json" '
      .reset.previousRestore.reset.liveInventory == $previous[0]' \
      "$RECOVERY_STATE/restore-state.json"
  else
    jq -e --slurpfile previous "$FIXTURE_ROOT/previous-journal.json" '
      .reset.liveInventory.source == "selected"
      and .reset.liveInventory.artifact == .artifact
      and .reset.liveInventoryHistory[-1] == $previous[0]' \
      "$RECOVERY_STATE/restore-state.json"
  fi
  if [[ $CASE == selected-reset-retry || $CASE == selected-reset-legacy ]]; then
    jq '.status="recovery-required" | .phase="reset-stopping-workers"' \
      "$RECOVERY_STATE/restore-state.json" > "$work/state.next"
    mv "$work/state.next" "$RECOVERY_STATE/restore-state.json"
    if [[ $CASE == selected-reset-legacy ]]; then
      jq 'del(.reset.liveInventory.artifact, .reset.liveInventory.revision)' \
        "$RECOVERY_STATE/restore-state.json" > "$work/state.next"
      mv "$work/state.next" "$RECOVERY_STATE/restore-state.json"
    fi
    jq -n --arg ns "$namespace" --rawfile state "$RECOVERY_STATE/restore-state.json" \
      '{metadata:{namespace:$ns,labels:{"app.kubernetes.io/part-of":"recipe-db"}},
        data:{"restore-state.json":$state}}' > cluster-state.json
    cluster_operation_lock_update recovery-required
    rm -f "$work/reset-initial-live.json"
    recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
    recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
    jq -e --slurpfile previous "$FIXTURE_ROOT/previous-journal.json" '
      .reset.liveInventory.source == "selected" and .reset.liveInventoryHistory == [$previous[0]]' \
      "$RECOVERY_STATE/restore-state.json"
  fi
fi
EOF
}

@test "reset removes old-only workloads behind the barrier and refuses clearing on delete failure" {
  reset_cross_release_fixture
  for case in success fail; do
    rm -rf "$RECOVERY_STATE" lease.json
    rm -f work/reset-initial-live.json
    : > "$MOCK_LOG"
    run env CASE="$case" bash harness.sh
    if [[ $case == fail ]]; then
      [ "$status" -ne 0 ]
      grep -q '^delete$' "$MOCK_LOG"
      ! grep -q '^wipe$' "$MOCK_LOG"
      jq -e '.reset.liveInventory.pending == "old-only"' "$RECOVERY_STATE/restore-state.json"
    else
      [ "$status" -eq 0 ]
      awk '/^barrier$/ && !b {b=NR} /^workers-stopped$/ && !s {s=NR}
        /^pods-gone$/ && !p {p=NR} /^delete$/ && !d {d=NR}
        /^wipe$/ && !w {w=NR} END {exit !(b && b<s && s<p && p<d && d<w)}' "$MOCK_LOG"
      jq -e '.reset.liveInventory.removed == ["old-only"]' "$RECOVERY_STATE/restore-state.json"
    fi
  done
}

@test "reset starts a new inventory generation after restore or signoff" {
  reset_cross_release_fixture
  for case in import-retry rebuild-retry signoff-retry selected-reset-retry journal-pending cluster-mismatch \
    import-shared-replaced signoff-shared-replaced legacy-selected selected-reset-legacy \
    signoff-interrupted signoff-interrupted-replaced signoff-interrupted-mismatch \
    signoff-interrupted-synced signoff-interrupted-synced-replaced; do
    rm -rf "$RECOVERY_STATE" lease.json
    rm -f work/reset-initial-live.json
    : > "$MOCK_LOG"
    run env CASE="$case" bash harness.sh
    grep -q '^replan-completed$' "$MOCK_LOG"
    if [[ $case == journal-pending || $case == cluster-mismatch || $case == signoff-interrupted-mismatch ]]; then
      [ "$status" -ne 0 ]
      [[ $output == *"cannot establish the retained live workload inventory"* ]]
      [ "$(grep -c '^wipe$' "$MOCK_LOG")" -eq 1 ]
    elif [[ $case == import-shared-replaced || $case == signoff-shared-replaced ||
      $case == signoff-interrupted-replaced || $case == signoff-interrupted-synced-replaced ]]; then
      [ "$status" -ne 0 ]
      [[ $output == *"live deployment membership, ownership, release, group or UID differs"* ]]
      [ "$(grep -c '^wipe$' "$MOCK_LOG")" -eq 1 ]
    elif [[ $case == legacy-selected || $case == selected-reset-legacy ]]; then
      [ "$status" -ne 0 ]
      [[ $output == *"legacy selected inventory lacks release identity"* ]]
      if [[ $case == legacy-selected ]]; then
        [ "$(grep -c '^wipe$' "$MOCK_LOG")" -eq 1 ]
      else
        [ "$(grep -c '^wipe$' "$MOCK_LOG")" -eq 2 ]
      fi
    else
      [ "$status" -eq 0 ]
      if [[ $case == selected-reset-retry ]]; then
        [ "$(grep -c '^wipe$' "$MOCK_LOG")" -eq 3 ]
      else
        [ "$(grep -c '^wipe$' "$MOCK_LOG")" -eq 2 ]
      fi
    fi
  done
}

@test "cross-release reset refuses to start pending zero-replica workloads before handoff or clearing" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
recovery_validate_pending_restore_handoff() {
  cp "$FIXTURE_ROOT/pending.json" "$work/pending-restore-state.json"
  jq -n --slurpfile pending "$work/pending-restore-state.json" \
    '{data:{"restore-state.json":($pending[0] | tojson)}}' > "$work/pending-restore-configmap.json"
  recovery_pending_guard_backup_id=
}
recovery_summary() { :; }
render() {
  application_project_metadata_to_jsonl ignored "$work/projects.jsonl"
  jq -n --arg artifact "$artifact" --arg case "${CASE:-backend}" '
    (["recipes","browse"] + (if $artifact == "old-release" then ["old-only"] else [] end)) |
    .[] | {kind:"Deployment",metadata:{name:.},spec:{
      replicas:(if . == "browse" and $case == "safe" then 0 else 1 end),
      template:{metadata:{annotations:{"recipe-db/release":$artifact}},spec:{containers:[]}}}} |
    "---\n" + @json' -r > "$work/rendered.yml"
}
recovery_identity
jq --arg case "${CASE:-backend}" '
  . + {version:1,status:"awaiting-signoff",phase:"pending-signoff",
    backupId:"old-backup",artifact:"old-release",revision:"old-revision",
    holder:"old-holder",leaseUid:"lease-1"} |
  if $case == "missing" then . else .priorWorkloads=([
    {name:"recipes",replicas:(if $case == "backend" then 0 else 1 end),release:"old-release"},
    {name:"browse",replicas:(if $case == "frontend" or $case == "safe" then 0 else 1 end),release:"old-release"}] +
    (if $case == "incomplete" then [] else [
      {name:"old-only",replicas:(if $case == "old-only" or $case == "retry" then 0 else 1 end),
        release:"old-release"}] end)) end' \
  "$work/reset-identity.json" > "$FIXTURE_ROOT/pending.json"
mkdir -m 700 "$RECOVERY_STATE"
cp "$FIXTURE_ROOT/pending.json" "$RECOVERY_STATE/restore-state.json"
cluster_operation_lock_acquire old-holder restore old-release
jq '.metadata.annotations["recipe-db/phase"]="awaiting-signoff"' lease.json > lease.next
mv lease.next lease.json
printf 'public barrier retained\n' > barrier.json
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
if [[ ${CASE:-backend} == retry ]]; then
  jq '.status="in-progress" | .phase="reset-prepared"
    | .reset.previousRestore=.reset.pendingRestoreState
    | del(.reset.pendingRestore,.reset.pendingRestoreState)' \
    "$RECOVERY_STATE/restore-state.json" > "$work/state.next"
  mv "$work/state.next" "$RECOVERY_STATE/restore-state.json"
fi
cp "$RECOVERY_STATE/restore-state.json" "$FIXTURE_ROOT/planned.json"
cp lease.json lease.saved
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
EOF
  for case in backend frontend old-only retry incomplete missing; do
    rm -rf "$RECOVERY_STATE" lease.json lease.saved
    : > "$MOCK_LOG"
    run env CASE="$case" bash harness.sh
    [ "$status" -ne 0 ]
    case "$case" in
      backend) [[ $output == *"deployment/recipes"* ]] ;;
      frontend) [[ $output == *"deployment/browse"* ]] ;;
      old-only | retry) [[ $output == *"deployment/old-only"* ]] ;;
      incomplete | missing) [[ $output == *"replica evidence is incomplete"* ]] ;;
    esac
    cmp "$RECOVERY_STATE/restore-state.json" planned.json
    cmp lease.json lease.saved
    grep -Fxq 'public barrier retained' barrier.json
    ! grep -Eq '^(wipe|barrier|workers-stopped|guard-start|lock-api)' "$MOCK_LOG"
  done
  rm -rf "$RECOVERY_STATE" lease.json lease.saved
  : > "$MOCK_LOG"
  run env CASE=safe bash harness.sh
  [ "$status" -eq 0 ]
  grep -q '^wipe$' "$MOCK_LOG"
  grep -Fxq 'pull old-release' "$MOCK_LOG"
  yq -o=json -I=0 'select(.kind == "Deployment") | .metadata.name' \
    work/reset-previous-release/rendered.yml | jq -se 'index("old-only") != null'
  yq -o=json -I=0 'select(.kind == "Deployment") | .metadata.name' \
    work/rendered.yml | jq -se 'index("old-only") == null and index("browse") != null'
}

@test "same-release reset requires the exact retained pending workload inventory before handoff" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
recovery_validate_pending_restore_handoff() {
  cp "$FIXTURE_ROOT/pending.json" "$work/pending-restore-state.json"
  jq -n --slurpfile pending "$work/pending-restore-state.json" \
    '{data:{"restore-state.json":($pending[0] | tojson)}}' > "$work/pending-restore-configmap.json"
  recovery_pending_guard_backup_id=
}
recovery_summary() { :; }
render() {
  application_project_metadata_to_jsonl ignored "$work/projects.jsonl"
  jq -n --arg artifact "$artifact" '{kind:"Deployment",metadata:{name:"recipes"},
    spec:{replicas:1,template:{metadata:{annotations:{"recipe-db/release":$artifact}},
      spec:{containers:[]}}}}' > "$work/rendered.yml"
}
recovery_identity
jq --slurpfile manifest "$MANIFEST" --arg case "${CASE:-valid}" '
  . + {version:1,status:"awaiting-signoff",phase:"pending-signoff",
    backupId:"old-backup",artifact:$manifest[0].source.artifact,
    revision:$manifest[0].source.revision,holder:"old-holder",leaseUid:"lease-1"} |
  if $case == "missing" then . else .priorWorkloads=[
    {name:"recipes",replicas:1,release:$manifest[0].source.artifact}] end' \
  "$work/reset-identity.json" > "$FIXTURE_ROOT/pending.json"
mkdir -m 700 "$RECOVERY_STATE"
cp "$FIXTURE_ROOT/pending.json" "$RECOVERY_STATE/restore-state.json"
cluster_operation_lock_acquire old-holder restore "$(jq -r .artifact "$FIXTURE_ROOT/pending.json")"
jq '.metadata.annotations["recipe-db/phase"]="awaiting-signoff"' lease.json > lease.next
mv lease.next lease.json
printf 'public barrier retained\n' > barrier.json
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
if [[ ${CASE:-valid} == mismatch ]]; then
  jq '.priorWorkloads[0].replicas=2' "$RECOVERY_STATE/restore-state.json" > "$work/state.next"
  mv "$work/state.next" "$RECOVERY_STATE/restore-state.json"
fi
cp "$RECOVERY_STATE/restore-state.json" "$FIXTURE_ROOT/planned.json"
cp lease.json lease.saved
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
EOF
  for case in missing mismatch; do
    rm -rf "$RECOVERY_STATE" lease.json lease.saved
    : > "$MOCK_LOG"
    run env CASE="$case" bash harness.sh
    [ "$status" -ne 0 ]
    [[ $output == *"workload evidence is missing or differs"* ]]
    cmp "$RECOVERY_STATE/restore-state.json" planned.json
    cmp lease.json lease.saved
    grep -Fxq 'public barrier retained' barrier.json
    ! grep -Eq '^(wipe|barrier|workers-stopped|guard-start|lock-api)' "$MOCK_LOG"
  done
  rm -rf "$RECOVERY_STATE" lease.json lease.saved
  : > "$MOCK_LOG"
  run env CASE=valid bash harness.sh
  [ "$status" -eq 0 ]
  grep -q '^wipe$' "$MOCK_LOG"
}

@test "identity comparison refuses changed PVC UID PV binding namespace and context" {
  cat >> harness.sh << 'EOF'
restore_state=$FIXTURE_ROOT/state
recovery_identity() { cp "$FIXTURE_ROOT/actual.json" "$work/reset-identity.json"; }
recovery_assert_identity
EOF
  printf '{"context":"explicit","namespaceUid":"ns-1","volumes":[{"name":"recipes","uid":"pvc-1","volumeUid":"pv-1","pvSpec":{"local":{"path":"/srv/recipes"}}}]}\n' > expected.json
  jq '{reset:{identity:.}}' expected.json > state/restore-state.json
  cp expected.json actual.json
  run bash harness.sh
  [ "$status" -eq 0 ]
  for mutation in '.context="other"' '.namespaceUid="ns-2"' '.volumes[0].uid="pvc-2"' \
    '.volumes[0].volumeUid="pv-2"' '.volumes[0].pvSpec.local.path="/srv/unrelated"'; do
    jq "$mutation" expected.json > actual.json
    run bash harness.sh
    [ "$status" -ne 0 ]
    [[ $output == *"identity changed"* ]]
  done
}

@test "shutdown refuses foreign storage controllers before changing workloads" {
  cat > workers.json << 'EOF'
{"items":[{"kind":"Deployment","metadata":{"name":"foreign"},"spec":{"template":{"spec":{"volumes":[{"persistentVolumeClaim":{"claimName":"recipes"}}]}}}}]}
EOF
  cat >> harness.sh << 'EOF'
kube() {
  if [[ $1 == get ]]; then cat "$FIXTURE_ROOT/workers.json"
  else echo "$*" >> "$MOCK_LOG"; fi
}
recovery_stop_workers
EOF
  run bash harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"foreign controller"* ]]
  [ ! -s "$MOCK_LOG" ]
}

@test "shutdown handles all owned controllers but preserves unrelated workloads" {
  jq -n '{items:([["Deployment","writer"],["StatefulSet","stateful"],["ReplicaSet","replica"],
    ["ReplicationController","legacy"],["Job","worker"],["CronJob","schedule"],
    ["HorizontalPodAutoscaler","autoscaler"],["DaemonSet","daemon"]] |
      map({kind:.[0],metadata:{name:.[1],labels:{"app.kubernetes.io/part-of":"recipe-db"}}}))} |
      .items += (["Deployment","ReplicaSet"] | map({
        kind:.,metadata:{name:(if . == "Deployment" then "grafana" else "grafana-abc123" end),
          labels:{"app.kubernetes.io/part-of":"recipe-db",
          "app.kubernetes.io/name":"grafana"}},spec:{replicas:1,template:{spec:{
          containers:[{name:"grafana"}],
          volumes:[{persistentVolumeClaim:{claimName:"grafana"}}]}}}})) |
      .items += [
        {kind:"HorizontalPodAutoscaler",metadata:{name:"unsafe-autoscaler",
          labels:{"app.kubernetes.io/part-of":"recipe-db","app.kubernetes.io/name":"grafana"}},
          spec:{scaleTargetRef:{kind:"Deployment",name:"writer"}}},
        {kind:"CronJob",metadata:{name:"unsafe-schedule",
          labels:{"app.kubernetes.io/part-of":"recipe-db","app.kubernetes.io/name":"grafana"}},
          spec:{jobTemplate:{spec:{template:{spec:{containers:[{name:"writer"}],
            volumes:[{persistentVolumeClaim:{claimName:"recipes"}}]}}}}}}]' > workers.json
  cat >> harness.sh << 'EOF'
kube() {
  if [[ $* == *horizontalpodautoscalers,pods* ]]; then cat "$FIXTURE_ROOT/workers.json"
  elif [[ $* == get\ deployments,* ]]; then
    jq '.items |= map(select(.kind != "HorizontalPodAutoscaler") |
      if .kind == "Deployment" or .kind == "ReplicaSet" then
        if .metadata.labels["app.kubernetes.io/name"] == "grafana" then . else .spec.replicas=0 end
      else .spec.replicas=0 | .spec.suspend=true | .status.desiredNumberScheduled=0 end)' "$FIXTURE_ROOT/workers.json"
  elif [[ $* == 'get pods -o json' ]]; then
    echo '{"items":[{"kind":"Pod","metadata":{"name":"unrelated"},"spec":{"volumes":[{"persistentVolumeClaim":{"claimName":"unrelated"}}]}},{"kind":"Pod","metadata":{"name":"grafana-pod","labels":{"app.kubernetes.io/part-of":"recipe-db","app.kubernetes.io/name":"grafana"}},"spec":{"containers":[{"name":"grafana"}],"volumes":[{"persistentVolumeClaim":{"claimName":"grafana"}}]}}]}'
  else echo "$*" >> "$MOCK_LOG"; fi
}
backup_wait_pod_gone() { :; }
recovery_stop_workers
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
  grep -q '^scale deployment/writer --replicas=0' "$MOCK_LOG"
  grep -q '^scale statefulset/stateful --replicas=0' "$MOCK_LOG"
  grep -q '^scale replicaset/replica --replicas=0' "$MOCK_LOG"
  grep -q '^scale replicationcontroller/legacy --replicas=0' "$MOCK_LOG"
  grep -q '^patch job/worker .*suspend' "$MOCK_LOG"
  grep -q '^patch cronjob/schedule .*suspend' "$MOCK_LOG"
  grep -q '^delete horizontalpodautoscaler/autoscaler' "$MOCK_LOG"
  grep -q '^delete horizontalpodautoscaler/unsafe-autoscaler' "$MOCK_LOG"
  grep -q '^patch cronjob/unsafe-schedule .*suspend' "$MOCK_LOG"
  grep -q '^patch daemonset/daemon .*recovery-stopped' "$MOCK_LOG"
  run ! grep -q unrelated "$MOCK_LOG"
  run ! grep -q grafana "$MOCK_LOG"
}

@test "shutdown retry skips already-stopped deployments with the same UID" {
  jq -n '{items:[
    {kind:"Deployment",metadata:{name:"first",uid:"uid-1",resourceVersion:"2",labels:{"app.kubernetes.io/part-of":"recipe-db"}},spec:{replicas:0}},
    {kind:"Deployment",metadata:{name:"second",uid:"uid-2",resourceVersion:"10",labels:{"app.kubernetes.io/part-of":"recipe-db"}},spec:{replicas:1}}]}' > workers.json
  jq '{items:(.items | map(if .metadata.name == "first" then .metadata.resourceVersion="1" else . end))}' \
    workers.json > work/reset-live-deployments.json
  cat >> harness.sh << 'EOF'
command=recovery-reset
kube() {
  if [[ $* == *horizontalpodautoscalers,pods* ]]; then cat "$FIXTURE_ROOT/workers.json"
  elif [[ $* == get\ deployments,* ]]; then jq '.items |= map(.spec.replicas=0)' "$FIXTURE_ROOT/workers.json"
  elif [[ $* == 'get pods -o json' ]]; then echo '{"items":[]}'
  else echo "$*" >> "$MOCK_LOG"; fi
}
recovery_stop_workers
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
  run ! grep -q 'scale deployment/first' "$MOCK_LOG"
  grep -q '^scale deployment/second --replicas=0 --resource-version=10$' "$MOCK_LOG"
  jq '.items[0].metadata.uid="replacement"' workers.json > workers.next
  mv workers.next workers.json
  : > "$MOCK_LOG"
  run bash harness.sh
  [ "$status" -ne 0 ]
  run ! grep -q '^scale deployment/' "$MOCK_LOG"
}

@test "handoff refuses replacement Lease UID or different holder" {
  cat > state/restore-state.json << 'EOF'
{"holder":"reset-exact","artifact":"exact-release","reset":{"leaseUid":"lease-1"}}
EOF
  cat > lease.json << 'EOF'
{"metadata":{"uid":"lease-1","labels":{"app.kubernetes.io/part-of":"recipe-db"},"annotations":{"recipe-db/operation":"restore","recipe-db/release":"exact-release","recipe-db/phase":"reset-ready"}},"spec":{"holderIdentity":"reset-exact"}}
EOF
  cat >> harness.sh << 'EOF'
restore_state=$FIXTURE_ROOT/state
cluster_operation_lock_status() { cat "$FIXTURE_ROOT/current.json"; }
recovery_assert_lease
EOF
  cp lease.json current.json
  run bash harness.sh
  [ "$status" -eq 0 ]
  for mutation in '.metadata.uid="replacement"' '.spec.holderIdentity="another"' \
    '.metadata.annotations["recipe-db/operation"]="backup"' \
    '.metadata.annotations["recipe-db/phase"]="acquired"'; do
    jq "$mutation" lease.json > current.json
    run bash harness.sh
    [ "$status" -ne 0 ]
    [[ $output == *"exact retained"* ]]
  done
}

@test "planned reset arms guard before stopping workers and retains empty-target Lease handoff" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
[[ $retain_lock == true && $locked == true ]]
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
  jq -e '.status == "reset-ready" and .phase == "empty-target"
    and .reset.previewedAt == null and .holder != null' "$RECOVERY_STATE/restore-state.json"
  jq -e '.metadata.annotations["recipe-db/phase"] == "reset-ready"' lease.json
  local barrier guard stop wipe
  barrier=$(grep -n '^barrier$' "$MOCK_LOG" | head -1 | cut -d: -f1)
  guard=$(grep -n '^guard-start$' "$MOCK_LOG" | cut -d: -f1)
  stop=$(grep -n '^workers-stopped$' "$MOCK_LOG" | cut -d: -f1)
  wipe=$(grep -n '^wipe$' "$MOCK_LOG" | cut -d: -f1)
  [ "$barrier" -lt "$guard" ] && [ "$guard" -lt "$stop" ] && [ "$stop" -lt "$wipe" ]
}

@test "reset initial phase failure retains a reconcilable acquired Lease and can reset again" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
cluster_operation_lock_update() {
  [[ ! -f "$FIXTURE_ROOT/fail-phase" ]] || return 1
  jq --arg phase "$1" '.metadata.annotations["recipe-db/phase"]=$phase' lease.json > lease.next
  mv lease.next lease.json
}
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
EOF
  touch fail-phase
  run bash harness.sh
  [ "$status" -ne 0 ]
  jq -e '.status == "recovery-required" and .reset.acquisitionPending == true
    and .reset.leaseUid == "lease-1"' "$RECOVERY_STATE/restore-state.json"
  run ! grep -q '^wipe$' "$MOCK_LOG"
  rm fail-phase
  run bash harness.sh
  [ "$status" -eq 0 ]
  jq -e '.status == "reset-ready"' "$RECOVERY_STATE/restore-state.json"
}

@test "initializing cleanup stops workers if barrier activation fails" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
cluster_operation_lock_update() { return 1; }
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
EOF
  FAIL_BARRIER=true run bash harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"isolate ingress immediately"* ]]
  [ "$(grep -c '^barrier$' "$MOCK_LOG")" -eq 1 ]
  [ "$(grep -c '^workers-stopped$' "$MOCK_LOG")" -eq 1 ]
  run ! grep -q '^wipe$' "$MOCK_LOG"
  jq -e '.metadata.uid == "lease-1" and .metadata.annotations["recipe-db/phase"] == "acquired"' lease.json
}

@test "reset reconciles a crash after acquisition before UID persistence" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
if [[ ! -f lease.json ]]; then
  artifact=$(jq -er .artifact "$RECOVERY_STATE/restore-state.json")
  jq '.holder="reset-before-uid" | .reset.acquisitionPending=true' \
    "$RECOVERY_STATE/restore-state.json" > state.next
  mv state.next "$RECOVERY_STATE/restore-state.json"
  cluster_operation_lock_acquire reset-before-uid restore "$artifact"
fi
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
  jq -e '.holder == "reset-before-uid" and .reset.leaseUid == "lease-1"
    and .status == "reset-ready"' "$RECOVERY_STATE/restore-state.json"
}

@test "real CLI cleanup retains acquired Lease through UID capture or state rename failures and retry" {
  state_machine_fixture
  sed -n '/^cleanup() {/,/^}/p' "$BATS_TEST_DIRNAME/../production-k3d.sh" >> harness.sh
  cat >> harness.sh << 'EOF'
locked=false
retain_lock=false
command=recovery-reset
release_migration_claimed=false
release_mutation_started=false
pod_watch_pid=
recovery_command_release() { printf 'recovery-command-release\n' >> "$MOCK_LOG"; }
restore_backup_record_cleanup_failure() {
  printf 'restore-backup-failure-recording\n' >> "$MOCK_LOG"
}
release_recovery_reopen_cleanup() { :; }
cluster_operation_lock_release() {
  echo erroneous-primary-release >> "$MOCK_LOG"
  rm lease.json
}
cluster_operation_lock_status() {
  if [[ -f lease.json ]]; then
    if [[ -f "$FIXTURE_ROOT/fail-uid" ]]; then jq 'del(.metadata.uid)' lease.json
    else cat lease.json; fi
  fi
}
mv() {
  if [[ -f "$FIXTURE_ROOT/fail-mv" && $1 == "$RECOVERY_STATE/restore-state.next" ]] &&
    jq -e '.reset.leaseUid != null and .status == "in-progress"' "$1" > /dev/null; then
    return 1
  fi
  command mv "$@"
}
trap cleanup EXIT
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
EOF
  local failure holder
  for failure in fail-uid fail-mv; do
    mkdir -p work
    printf '{"volumes":{"recipes":"1Gi","images":"1Gi"}}\n' > work/config.json
    touch "$failure"
    : > "$MOCK_LOG"
    run bash harness.sh
    [ "$status" -ne 0 ]
    awk '/^restore-backup-failure-recording$/ {recorded=1}
      /^recovery-command-release$/ {if (!recorded) exit 1; recorded=0; releases++}
      END {exit !(releases > 0)}' "$MOCK_LOG"
    jq -e '.metadata.uid == "lease-1" and .metadata.annotations["recipe-db/phase"] == "acquired"' lease.json
    jq -e '.status == "reset-planned" and .reset.acquisitionPending == true
      and .reset.leaseUid == null and (.holder | startswith("reset-"))' "$RECOVERY_STATE/restore-state.json"
    holder=$(jq -er .spec.holderIdentity lease.json)
    ! grep -q '^erroneous-primary-release$' "$MOCK_LOG"
    [ "$(grep -c '^barrier$' "$MOCK_LOG")" -eq 1 ]
    [ "$(grep -c '^workers-stopped$' "$MOCK_LOG")" -eq 1 ]
    ! grep -q '^wipe$' "$MOCK_LOG"
    mkdir -p work
    printf '{"volumes":{"recipes":"1Gi","images":"1Gi"}}\n' > work/config.json
    : > "$MOCK_LOG"
    run bash harness.sh
    [ "$status" -ne 0 ]
    awk '/^restore-backup-failure-recording$/ {recorded=1}
      /^recovery-command-release$/ {if (!recorded) exit 1; recorded=0; releases++}
      END {exit !(releases > 0)}' "$MOCK_LOG"
    jq -e --arg holder "$holder" '.spec.holderIdentity == $holder and .metadata.uid == "lease-1"
      and .metadata.annotations["recipe-db/phase"] == "acquired"' lease.json
    jq -e '.status == "reset-planned" and .reset.acquisitionPending == true
      and .reset.leaseUid == null' "$RECOVERY_STATE/restore-state.json"
    [ "$(grep -c '^barrier$' "$MOCK_LOG")" -eq 1 ]
    [ "$(grep -c '^workers-stopped$' "$MOCK_LOG")" -eq 1 ]
    ! grep -q '^wipe$' "$MOCK_LOG"
    rm "$failure"
    mkdir -p work
    printf '{"volumes":{"recipes":"1Gi","images":"1Gi"}}\n' > work/config.json
    run bash harness.sh
    [ "$status" -eq 0 ]
    awk '/^restore-backup-failure-recording$/ {recorded=1}
      /^recovery-command-release$/ {if (!recorded) exit 1; recorded=0; releases++}
      END {exit !(releases > 0)}' "$MOCK_LOG"
    jq -e --arg holder "$holder" '.spec.holderIdentity == $holder and .metadata.uid == "lease-1"
      and .metadata.annotations["recipe-db/phase"] == "reset-ready"' lease.json
    jq -e --arg holder "$holder" '.holder == $holder and .reset.leaseUid == "lease-1"
      and .status == "reset-ready"' "$RECOVERY_STATE/restore-state.json"
    rm -rf "$RECOVERY_STATE"
    rm lease.json
  done
}

@test "closed release reset adopts the same Lease holder UID and selected artifact" {
  closeout_fixture
  cat >> harness.sh << 'EOF'
recovery_release_closeout "$snapshot" "$BACKUP_ID" "CLOSEOUT-$BACKUP_ID"
jq '.source.artifact="ghcr.io/dhhyi/recipe-db-releases@sha256:" + ("c"*64)' "$MANIFEST" > selected.next
mv selected.next "$MANIFEST"
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
  jq -e --arg holder "$BACKUP_ID" '.spec.holderIdentity == $holder and .metadata.uid == "lease-1"
    and .metadata.annotations["recipe-db/operation"] == "restore"
    and .metadata.annotations["recipe-db/phase"] == "reset-ready"
    and .metadata.annotations["recipe-db/release"] == ("ghcr.io/dhhyi/recipe-db-releases@sha256:" + ("c"*64))' lease.json
  jq -e --arg holder "$BACKUP_ID" '.holder == $holder and .reset.leaseUid == "lease-1"
    and .status == "reset-ready"' "$RECOVERY_STATE/restore-state.json"
}

@test "initializing cleanup does not isolate a competing operation when acquisition fails" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
cluster_operation_lock_acquire() {
  jq -n '{metadata:{uid:"foreign-lease",labels:{"app.kubernetes.io/part-of":"recipe-db"},
    annotations:{"recipe-db/operation":"restore","recipe-db/phase":"acquired"}},
    spec:{holderIdentity:"another-operation"}}' > lease.json
  return 1
}
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
EOF
  run bash harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"refusing to change another operation"* ]]
  jq -e '.metadata.uid == "foreign-lease" and .spec.holderIdentity == "another-operation"' lease.json
  jq -e '.status == "reset-planned" and .reset.acquisitionPending == true
    and .reset.leaseUid == null' "$RECOVERY_STATE/restore-state.json"
  run ! grep -Eq '^(barrier|workers-stopped|wipe)$' "$MOCK_LOG"
}

@test "reset rejects replacement primary UID holder or unknown phase after closeout without wiping" {
  closeout_fixture
  cat >> harness.sh << 'EOF'
recovery_release_closeout "$snapshot" "$BACKUP_ID" "CLOSEOUT-$BACKUP_ID"
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
jq "$MUTATION" lease.json > lease.next
mv lease.next lease.json
cp lease.json expected-lease.json
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
EOF
  local mutation
  for mutation in '.metadata.uid="replacement"' '.spec.holderIdentity="other"' \
    '.metadata.annotations["recipe-db/phase"]="unknown"'; do
    rm -rf "$RECOVERY_STATE"
    rm -f lease.json handoff.json
    jq '.status="recovery-required" | .phase="post-release-backup-failed" | del(.recoveryCloseout)' \
      state/backup-state.json > state/state.next
    mv state/state.next state/backup-state.json
    : > "$MOCK_LOG"
    run env MUTATION="$mutation" bash harness.sh
    [ "$status" -ne 0 ]
    ! grep -q '^wipe$' "$MOCK_LOG"
    cmp lease.json expected-lease.json
  done
}

@test "reset rejects altered closeout receipt or replacement Lease before wiping" {
  closeout_fixture
  cat >> harness.sh << 'EOF'
recovery_release_closeout "$snapshot" "$BACKUP_ID" "CLOSEOUT-$BACKUP_ID"
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
jq "$MUTATION" handoff.json > handoff.next
mv handoff.next handoff.json
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
EOF
  local mutation
  for mutation in '.data["handoff.json"] |= (fromjson | .leaseUid="replacement" | tojson)' \
    '.data["handoff.json"] |= (fromjson | .holder="other" | tojson)' \
    '.data["handoff.json"] |= (fromjson | .configSha256="other" | tojson)' \
    '.data["handoff.json"] |= (fromjson | .identity.systemUid="replacement" | tojson)' \
    '.data["handoff.json"] |= (fromjson | .artifact="other" | tojson)'; do
    rm -rf "$RECOVERY_STATE"
    rm -f lease.json handoff.json
    jq '.status="recovery-required" | .phase="post-release-backup-failed" | del(.recoveryCloseout)' \
      state/backup-state.json > state/state.next
    mv state/state.next state/backup-state.json
    : > "$MOCK_LOG"
    run env MUTATION="$mutation" bash harness.sh
    [ "$status" -ne 0 ]
    [[ $output == *"handoff receipt does not match"* ]]
    ! grep -q '^wipe$' "$MOCK_LOG"
  done
}

@test "Pi reset accepts the provisioned values representation without accepting changed settings" {
  export HOME="$FIXTURE_ROOT/home"
  closeout_fixture
  cat >> harness.sh << 'EOF'
target=pi
production_storage_preflight() { :; }
printf '%s\n' '{
  "secrets": {
    "auth-accounts": "/etc/recipe-db/application-inputs/auth-accounts"
  },
  "volumes": {
    "recipes": "1Gi"
  }
}' > "$work/config.json"
recovery_release_closeout "$snapshot" "$BACKUP_ID" "CLOSEOUT-$BACKUP_ID"
jq -n --arg path "$HOME/.config/recipe-db/deployment/accounts.json" \
  --arg size "$SIZE" \
  '{volumes:{recipes:$size},secrets:{"auth-accounts":$path}}' > "$work/config.json"
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
EOF
  run env SIZE=2Gi bash harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"handoff receipt does not match"* ]]
  run ! grep -q '^wipe$' "$MOCK_LOG"
  rm -f "$RECOVERY_STATE/restore-state.json" lease.json handoff.json
  rmdir "$RECOVERY_STATE"
  jq '.status="recovery-required" | .phase="post-release-backup-failed" | del(.recoveryCloseout)' \
    state/backup-state.json > state/state.next
  mv state/state.next state/backup-state.json
  run env SIZE=1Gi bash harness.sh
  [ "$status" -eq 0 ]
  grep -q '^wipe$' "$MOCK_LOG"
}

@test "Pi reset refuses failed real host-path and filesystem UUID inspection before wipe" {
  state_machine_fixture
  cp "$BATS_TEST_DIRNAME/../lib/production-storage.sh" .scripts/
  cat >> harness.sh << 'EOF'
source "$FIXTURE_ROOT/.scripts/production-storage.sh"
target=pi
cluster_operation_lock_assert_held() { :; }
production_storage_validate_config() { :; }
production_storage_require_config() { :; }
production_storage_node() { :; }
production_storage_ensure_class() { :; }
production_storage_inspect_existing_volumes() { :; }
kube() {
  echo "$*" >> "$MOCK_LOG"
  case "$*" in
    *"get nodes"*) echo '{"items":[{"metadata":{"name":"pi"},"status":{"nodeInfo":{"architecture":"arm64"},"conditions":[{"type":"Ready","status":"True"}]}}]}' ;;
    *"get deployment local-path-provisioner"*) echo '{"metadata":{"name":"local-path-provisioner"}}' ;;
    *"wait "*) return 1 ;;
    *"logs "*) printf '%s\n' "$HOST_FAILURE" >&2 ;;
    *) echo '{"items":[]}' ;;
  esac
}
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
EOF
  for reason in wrong-filesystem-uuid symlinked-storage-path; do
    rm -rf "$RECOVERY_STATE"
    rm -f lease.json
    : > "$MOCK_LOG"
    run env HOST_FAILURE="$reason" bash harness.sh
    [ "$status" -ne 0 ]
    ! grep -q '^wipe$' "$MOCK_LOG"
  done
}

@test "Pi identity permits only Delete-to-Retain policy strengthening and pins it" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
target=pi
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
restore_state=$RECOVERY_STATE
jq '.reset.identity.volumes[0] += {pvSpec:{persistentVolumeReclaimPolicy:"Delete",
  local:{path:"/data/recipes"},claimRef:{uid:"claim-1"},nodeAffinity:{required:{node:"pi"}}}}' \
  "$restore_state/restore-state.json" > state.next
mv state.next "$restore_state/restore-state.json"
jq '.reset.identity | .volumes[0].pvSpec.persistentVolumeReclaimPolicy="Retain"' \
  "$restore_state/restore-state.json" > retained.json
recovery_identity() { cp "$FIXTURE_ROOT/retained.json" "$work/reset-identity.json"; }
recovery_assert_identity
jq -e '.reset.identity.volumes[0].pvSpec.persistentVolumeReclaimPolicy == "Retain"' \
  "$restore_state/restore-state.json"
jq "$MUTATION" retained.json > retained.next
mv retained.next retained.json
recovery_assert_identity
EOF
  for mutation in '.volumes[0].pvSpec.persistentVolumeReclaimPolicy="Delete"' \
    '.volumes[0].volumeUid="replacement"' '.volumes[0].pvSpec.local.path="/other"' \
    '.volumes[0].pvSpec.nodeAffinity.required.node="other"'; do
    rm -rf "$RECOVERY_STATE"
    run env MUTATION="$mutation" bash harness.sh
    [ "$status" -ne 0 ]
    [[ $output == *"PVC UID or PV identity changed"* ]]
  done
}

@test "namespace handoff accepts only exact reset receipt and retained Lease" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
jq -n --arg ns "$namespace" --rawfile state "$RECOVERY_STATE/restore-state.json" \
  '{metadata:{namespace:$ns,labels:{"app.kubernetes.io/part-of":"recipe-db"}},
    data:{"restore-state.json":$state}}' > receipt.json
jq '.status="in-progress" | .phase="preparing-target"' \
  "$RECOVERY_STATE/restore-state.json" > state.next
mv state.next "$RECOVERY_STATE/restore-state.json"
recovery_validate_namespace_handoff receipt.json
jq '.data["restore-state.json"] |= (fromjson | .reset.leaseUid="another" | tojson)' \
  receipt.json > receipt.next
mv receipt.next receipt.json
recovery_validate_namespace_handoff receipt.json
EOF
  run bash harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"not this exact reset-ready"* ]]
}

@test "closeout retries retained handoff after final checkpoint failure without deleting Lease" {
  closeout_fixture
  cat >> harness.sh << 'EOF'
eval "$(declare -f release_state_write | sed '1s/release_state_write/original_state_write/')"
release_state_write() {
  if [[ $1 == recovery-closed && -f "$FIXTURE_ROOT/fail-final" ]]; then return 1; fi
  original_state_write "$@"
}
recovery_release_closeout "$snapshot" "$BACKUP_ID" "CLOSEOUT-$BACKUP_ID"
EOF
  touch fail-final
  run bash harness.sh
  [ "$status" -ne 0 ]
  [ -e lease.json ]
  jq -e '.phase == "recovery-closeout-pending"
    and .recoveryCloseout.leaseUid == "lease-1"' state/backup-state.json
  jq -e '.metadata.uid == "lease-1" and .metadata.annotations["recipe-db/phase"] == "recovery-ready"' lease.json
  rm fail-final
  run bash harness.sh
  [ "$status" -eq 0 ]
  jq -e '.status == "recovery-closed" and .recoveryCloseout.ownershipRetained == true
    and .recoveryCloseout.ownershipReleased == false' state/backup-state.json
}

@test "reset failure reasserts barrier stops workers and persists exact retained recovery state" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
FAIL_WIPE=true
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
EOF
  run bash harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"Reset again"* ]]
  jq -e '.status == "recovery-required" and .phase == "reset-clearing-application-data"
    and .reset.leaseUid == "lease-1"' "$RECOVERY_STATE/restore-state.json"
  local holder
  holder=$(jq -r .holder "$RECOVERY_STATE/restore-state.json")
  jq -e --arg holder "$holder" '.spec.holderIdentity == $holder
    and .metadata.annotations["recipe-db/phase"] == "recovery-required"' lease.json
  [ "$(grep -c '^barrier$' "$MOCK_LOG")" -eq 2 ]
  [ "$(grep -c '^workers-stopped$' "$MOCK_LOG")" -eq 2 ]
  [ "$(grep -c '^wipe$' "$MOCK_LOG")" -eq 1 ]
  : > "$MOCK_LOG"
  run bash harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"Reset again"* ]]
  jq -e '.status == "recovery-required" and .phase == "reset-clearing-application-data"
    and .reset.leaseUid == "lease-1"' "$RECOVERY_STATE/restore-state.json"
  jq -e --arg holder "$holder" '.spec.holderIdentity == $holder and .metadata.uid == "lease-1"
    and .metadata.annotations["recipe-db/phase"] == "recovery-required"' lease.json
  [ "$(grep -c '^barrier$' "$MOCK_LOG")" -eq 2 ]
  [ "$(grep -c '^workers-stopped$' "$MOCK_LOG")" -eq 2 ]
  [ "$(grep -c '^wipe$' "$MOCK_LOG")" -eq 1 ]
}

@test "barrier activation failure still stops workers without clearing data" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
EOF
  FAIL_BARRIER=true run bash harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"isolate ingress immediately"* ]]
  [ "$(grep -c '^barrier$' "$MOCK_LOG")" -eq 2 ]
  [ "$(grep -c '^workers-stopped$' "$MOCK_LOG")" -eq 1 ]
  run ! grep -q '^wipe$' "$MOCK_LOG"
  jq -e '.metadata.uid == "lease-1" and .metadata.annotations["recipe-db/phase"] == "recovery-required"' lease.json
}

@test "reset-ready retry failure uses active recovery cleanup rather than initialization cleanup" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
: > "$MOCK_LOG"
FAIL_WIPE=true
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
EOF
  run bash harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"Reset again"* ]]
  jq -e '.status == "recovery-required" and .phase == "reset-clearing-application-data"
    and .reset.leaseUid == "lease-1"' "$RECOVERY_STATE/restore-state.json"
  jq -e '.metadata.uid == "lease-1" and .metadata.annotations["recipe-db/phase"] == "recovery-required"' lease.json
  [ "$(grep -c '^barrier$' "$MOCK_LOG")" -eq 2 ]
  [ "$(grep -c '^workers-stopped$' "$MOCK_LOG")" -eq 2 ]
  [ "$(grep -c '^wipe$' "$MOCK_LOG")" -eq 1 ]
}

@test "PVC or namespace identity drift between preview and approval prevents reset claims and writes" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
jq '.reset.identity.namespaceUid="replacement"' "$RECOVERY_STATE/restore-state.json" > changed.json
mv changed.json "$RECOVERY_STATE/restore-state.json"
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
EOF
  run bash harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"identity changed"* ]]
  [ ! -f lease.json ]
  run ! grep -Eq '^(claim|barrier|wipe)$' "$MOCK_LOG"
}

@test "failed standalone restore can be previewed and reset using its exact original retained holder" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
recovery_validate_package
recovery_identity
mkdir -m 700 "$RECOVERY_STATE"
jq --arg id "$BACKUP_ID" --arg artifact "$artifact" '
  . + {version:1,backupId:$id,artifact:$artifact,holder:"restore-original",
    status:"recovery-required",phase:"import-recipes"}' "$work/reset-identity.json" \
  > "$RECOVERY_STATE/restore-state.json"
cluster_operation_lock_acquire restore-original restore "$artifact"
cluster_operation_lock_update recovery-required
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
recovery_reset "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "RESET-$BACKUP_ID"
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
  jq -e '.status == "reset-ready" and .holder == "restore-original"
    and .reset.adoptedStandaloneRestore == true' "$RECOVERY_STATE/restore-state.json"
  jq -e '.spec.holderIdentity == "restore-original"' lease.json
}

@test "replanning refuses changed backup bytes instead of authorizing a different package" {
  state_machine_fixture
  cat >> harness.sh << 'EOF'
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
printf 'changed archive\n' > "$ARCHIVE"
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE"
EOF
  run bash harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"backup package differs"* ]]
  [ ! -f lease.json ]
}

@test "preview lists newer local archive integrity evidence and labels missing archives unverified" {
  state_machine_fixture
  printf 'newer data' > point.tar.gz
  jq --arg sha "$(sha256sum point.tar.gz | cut -d ' ' -f1)" \
    '.backupId="backup-20260102000000-1" | .capturedAt="2026-01-02T00:00:00Z" |
      .archive={name:"point.tar.gz",sizeBytes:10,sha256:$sha}' "$MANIFEST" > point.manifest.json
  jq '.backupId="backup-20260103000000-1" | .capturedAt="2026-01-03T00:00:00Z" |
    .archive.name="missing.tar.gz"' point.manifest.json > missing.manifest.json
  cat >> harness.sh << 'EOF'
recovery_known_backups "$MANIFEST"
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
  [[ $output == *"backup-20260102000000-1"* && $output == *"local archive hash matches"* ]]
  [[ $output == *"backup-20260103000000-1"* && $output == *"UNVERIFIED"* ]]
}

@test "preview binds a deployment-matching verified catalog and shows newer remote releases" {
  state_machine_fixture
  jq '{format:"recipe-db-backup-catalog",formatVersion:1,deploymentId,checkedAt:"2026-01-04T00:00:00+00:00",
    points:[{backupId:"backup-20260103000000-1",capturedAt:"2026-01-03T00:00:00Z",source}]}' \
    "$MANIFEST" > catalog.json
  chmod 600 catalog.json
  cat >> harness.sh << 'EOF'
recovery_plan "$MANIFEST" "$ARCHIVE" "$BACKUP_ID" "$RECOVERY_STATE" "$FIXTURE_ROOT/catalog.json"
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
  [[ $output == *"Verified remote catalog checked at 2026-01-04"* && $output == *"backup-20260103000000-1"* ]]
  jq -e '.reset.catalog.deploymentId == "production" and
    (.reset.catalogSha256 | test("^[0-9a-f]{64}$"))' "$RECOVERY_STATE/restore-state.json"
}

@test "closeout rejects unknown terminal and active release states without claiming or stopping workloads" {
  closeout_fixture
  echo 'recovery_release_closeout "$snapshot" "$BACKUP_ID" "CLOSEOUT-$BACKUP_ID"' >> harness.sh
  cp state/backup-state.json original-state.json
  for phase in candidate-staged migration-running website-passed post-release-backup-captured \
    operator-accepted arbitrary-failure; do
    jq --arg phase "$phase" '.phase=$phase' original-state.json > state/backup-state.json
    : > "$MOCK_LOG"
    run bash harness.sh
    [ "$status" -ne 0 ]
    [[ $output == *"terminal retained failed post-release backup"* ]]
    run ! grep -Eq '^(claim|barrier|workers-stopped|exact-lease-deleted)$' "$MOCK_LOG"
  done
}

@test "terminal failed release closeout isolates and retains exact holder with durable handoff" {
  closeout_fixture
  jq -n '{items:([["Deployment","grafana"],["Pod","prometheus"]] | map({
    kind:.[0],metadata:{labels:{"app.kubernetes.io/part-of":"recipe-db",
      "app.kubernetes.io/name":.[1]}},
    spec:{replicas:1,template:{spec:{containers:[{name:.[1]}],
      volumes:[{persistentVolumeClaim:{claimName:.[1]}}]}}},
    status:{replicas:1,phase:"Running"}} |
    if .kind == "Pod" then .spec=.spec.template.spec else . end))}' > closeout-workers.json
  cat >> harness.sh << 'EOF'
if [[ ${VERIFY_ONLY:-false} == true ]]; then
  recovery_closeout_verify_isolation
else
  recovery_release_closeout "$snapshot" "$BACKUP_ID" "CLOSEOUT-$BACKUP_ID"
fi
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
  [ -f lease.json ]
  jq -e --arg holder "$BACKUP_ID" '.status == "recovery-closed" and .phase == "recovery-closed"
    and .recoveryCloseout.ownershipReleased == false and .recoveryCloseout.ownershipRetained == true
    and .recoveryCloseout.leaseUid == "lease-1" and .recoveryCloseout.barrierVerified == true
    and .recoveryCloseout.workersStopped == true and .recoveryCloseout.holder == $holder
    and (.recoveryCloseout.closedAt | type == "string" and length > 0)
    and .source.artifact != null' state/backup-state.json
  jq -e --arg holder "$BACKUP_ID" '.metadata.uid == "lease-1" and .spec.holderIdentity == $holder
    and .metadata.annotations["recipe-db/operation"] == "restore"
    and .metadata.annotations["recipe-db/phase"] == "recovery-ready"' lease.json
  jq -e '.data["handoff.json"] | fromjson | .leaseUid == "lease-1" and .ownershipRetained == true' handoff.json
  local barrier stop retained
  barrier=$(grep -n '^barrier$' "$MOCK_LOG" | cut -d: -f1)
  stop=$(grep -n '^workers-stopped$' "$MOCK_LOG" | cut -d: -f1)
  retained=$(grep -n '^lock-api replace .*recovery-lease-next.json' "$MOCK_LOG" | tail -1 | cut -d: -f1)
  [ "$barrier" -lt "$stop" ] && [ "$stop" -lt "$retained" ]
  run ! grep -q '^exact-lease-deleted$' "$MOCK_LOG"
  jq '.items[0].spec.template.spec.volumes[0].persistentVolumeClaim.claimName="recipes"' \
    closeout-workers.json > unsafe-workers.json
  mv unsafe-workers.json closeout-workers.json
  VERIFY_ONLY=true run bash harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"closeout requires all workloads stopped"* ]]
}

@test "failed closeout retains pending state and Lease while attempting isolation again" {
  closeout_fixture
  echo 'recovery_release_closeout "$snapshot" "$BACKUP_ID" "CLOSEOUT-$BACKUP_ID"' >> harness.sh
  FAIL_STOP=true run bash harness.sh
  [ "$status" -ne 0 ]
  jq -e '.status == "recovery-required" and .phase == "recovery-closeout-pending"
    and .recoveryCloseout.ownershipReleased == null' state/backup-state.json
  [ -f lease.json ]
  [ "$(grep -c '^barrier$' "$MOCK_LOG")" -eq 2 ]
  run ! grep -q '^exact-lease-deleted$' "$MOCK_LOG"
}

@test "closeout barrier activation failure still stops workers and retains the Lease" {
  closeout_fixture
  echo 'recovery_release_closeout "$snapshot" "$BACKUP_ID" "CLOSEOUT-$BACKUP_ID"' >> harness.sh
  FAIL_BARRIER=true run bash harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"isolate ingress"* ]]
  [ "$(grep -c '^barrier$' "$MOCK_LOG")" -eq 2 ]
  [ "$(grep -c '^workers-stopped$' "$MOCK_LOG")" -eq 1 ]
  [ -f lease.json ]
  jq -e '.status == "recovery-required" and .phase == "recovery-closeout-pending"' state/backup-state.json
}

@test "barrier renders real routes with existing runtime ingress credential without rotating secrets" {
  sed -n '/^routes() {/,/^}/p' "$BATS_TEST_DIRNAME/../production-k3d.sh" >> harness.sh
  printf '%s\n' \
    '{"name":"images","category":"backend","devcontainer":{"ports":[8082]}}' \
    '{"name":"graphql","category":"api","devcontainer":{"ports":[4000]},"traefik":{"labels":{"http":{"services":{"graphql":{"loadBalancer":{}}}}}}}' \
    > work/projects.jsonl
  cat >> harness.sh << 'EOF'
google_enabled=false
monitoring_enabled=false
release_root=$root
artifact=ghcr.io/dhhyi/recipe-db-releases@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
revision=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
ytt() {
  printf '{"http":{"routers":{"graphql":{"entrypoints":["web"],"rule":"PathPrefix(`/graphql`)","service":"graphql"}},"services":{},"middlewares":{}}}\n'
}

kube() {
  printf '%s\n' "$*" >> "$MOCK_LOG"
  if [[ $* == *'rollout restart deployment/traefik'* && ${FAIL_RESTART:-false} == true ]]; then
    return 1
  fi
  if [[ $* == 'get secret recipe-db-runtime -o json' ]]; then
    jq -n --arg token "$(printf '%043d' 0 | tr 0 a | base64 -w0)" \
      '{metadata:{namespace:"recipe-db",labels:{"app.kubernetes.io/part-of":"recipe-db"}},
        data:{"graphql-ingress-secret":$token}}'
  fi
}
restore_routes_apply() { cp "$1" "$work/installed-routes.json"; }
restore_verify_installed_public_barrier() { restore_validate_public_barrier "$work/installed-routes.json"; }
restore_set_public_ingress_type() { printf 'ingress-type %s\n' "$1" >> "$MOCK_LOG"; }
restore_patch_public_ingress_type() { printf 'ingress-patch %s\n' "$1" >> "$MOCK_LOG"; }
restore_ensure_route_secret() { :; }
restore_wait_public_ingress_type() { printf 'ingress-wait %s\n' "$1" >> "$MOCK_LOG"; }
restore_forward() {
  echo forward-start >> "$MOCK_LOG"
  [[ ${FAIL_FORWARD:-false} == false ]] || return 1
  echo 12345
}
restore_wait_public_routes() {
  printf 'wait-active %s %s\n' "$1" "$restore_graphql_port" >> "$MOCK_LOG"
  [[ ${FAIL_CONVERGENCE:-false} == false ]]
}
restore_stop_forwards() { echo forward-stop >> "$MOCK_LOG"; }
recovery_install_barrier
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
  jq -e --arg token "$(printf '%043d' 0 | tr 0 a)" \
    '.http.middlewares["graphql-ingress"].headers.customRequestHeaders["X-Internal-Ingress-Token"] == $token
      and .http.routers["graphql-internal"] != null
      and .http.routers["restore-public-barrier"] == null' work/installed-routes.json
  grep -q '^wait-active .*/restore-barrier-routes.json 12345$' "$MOCK_LOG"
  grep -q '^ingress-type ClusterIP$' "$MOCK_LOG"
  grep -q '^ingress-patch ClusterIP$' "$MOCK_LOG"
  grep -q '^ingress-wait ClusterIP$' "$MOCK_LOG"
  grep -q '^forward-stop$' "$MOCK_LOG"
  awk '/^forward-stop$/ {if (!firstStop) firstStop=NR; stop=NR}
    /rollout restart deployment\/traefik/ {restart=NR}
    /rollout status deployment\/traefik/ {ready=NR}
    /^forward-start$/ {start=NR} /^wait-active / {active=NR}
    /patch service recipe-db-internal/ {patch=NR}
    END {exit !(firstStop && firstStop < restart && restart < ready && ready < start &&
      start < active && active < stop && stop < patch)}' "$MOCK_LOG"
  run ! grep -Eq 'create secret|apply .*runtime|set env' "$MOCK_LOG"
  for failure in FAIL_RESTART FAIL_FORWARD FAIL_CONVERGENCE; do
    : > "$MOCK_LOG"
    run env "$failure=true" bash harness.sh
    [ "$status" -ne 0 ]
    grep -q '^forward-stop$' "$MOCK_LOG"
    run ! grep -q 'patch service recipe-db-internal' "$MOCK_LOG"
  done
}

@test "restore cleanup clears forward handles before recovery cleanup" {
  cat >> harness.sh << 'EOF'
sleep 60 &
restore_forward_pid=$!
sleep 60 &
restore_browse_pid=$!
graphql_pid=$restore_forward_pid
browse_pid=$restore_browse_pid
restore_graphql_port=12345
restore_browse_port=12346
restore_cleanup 0
[[ -z $restore_forward_pid && -z $restore_browse_pid &&
  -z $restore_graphql_port && -z $restore_browse_port ]]
! kill -0 "$graphql_pid" 2>/dev/null
! kill -0 "$browse_pid" 2>/dev/null
EOF
  run bash harness.sh
  [ "$status" -eq 0 ]
}
