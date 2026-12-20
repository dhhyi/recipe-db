#!/usr/bin/env bats
# Test-local environment overrides are intentional; MOCK_LOG comes from test_helper.
# shellcheck disable=SC2030,SC2031,SC2153

load production-k3d-setup

load production-k3d-backup-helpers

prepare_recovery_gateway() {
  export MOCK_RECOVERY_GATEWAY=true
  prepare_grouped_backup
  jq '.items += [{metadata:{name:"mcp",labels:{"recipe-db.io/startup-group":"gateway"}},
    spec:{replicas:1,template:{metadata:{annotations:{"recipe-db/release":env.ARTIFACT}},
      spec:{containers:[{name:"mcp",image:("ghcr.io/dhhyi/recipe-db-mcp@sha256:"+("b"*64)),
        env:[{name:"MODE",value:"production"}]}]}}},status:{readyReplicas:1}}]' \
    "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
}

@test "startup inventory rejects incomplete groups and changed workload membership" {
  local test_work="$FIXTURE_ROOT/startup-inventory"
  mkdir -p "$test_work"
  printf 'legacy\n' > "$test_work/startup-mode"
  jq -n '[{name:"recipes",category:"backend",startupGroup:"backend"},
    {name:"search",category:"api",startupGroup:"projection"}][]' > "$test_work/projects.jsonl"
  jq -n '[{name:"recipes",group:"backend"},{name:"search",group:"projection"},
    {name:"nats",group:"foundation"}] | map({
      metadata:{name:.name,labels:{"recipe-db.io/startup-group":.group}},
      spec:{template:{metadata:{annotations:{"recipe-db/release":"release"}}}}})' > "$test_work/expected.json"
  jq '{items:.}' "$test_work/expected.json" > "$test_work/live.json"
  jq '[.[] | {name:.metadata.name,replicas:1,release:"release"}]' \
    "$test_work/expected.json" > "$test_work/saved.json"
  {
    sed -n '/^lifecycle_inventory() {/,/^}/p' "$BATS_TEST_DIRNAME/../production-k3d.sh"
    # shellcheck disable=SC2016
    printf '%s\n' 'work="$FIXTURE_ROOT/startup-inventory"'
    # shellcheck disable=SC2016
    printf '%s\n' 'lifecycle_inventory "$work/live.json" "$work/expected.json" "$work/saved.json" release'
  } > "$test_work/harness.sh"
  run bash "$test_work/harness.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$test_work/startup-mode")" = grouped ]
  jq -e 'any(.[]; .name == "search" and .group == "projection")' "$test_work/startup-inventory.json"
  local mutation
  for mutation in \
    'del(.items[0].metadata.labels["recipe-db.io/startup-group"])' \
    '.items[0].metadata.labels["recipe-db.io/startup-group"]="gateway"' \
    '.items |= .[1:]' \
    '.items += [.items[0]]' \
    '.items[0].spec.template.metadata.annotations["recipe-db/release"]="other"' \
    '.items[2].metadata.labels["recipe-db.io/startup-group"]="backend"'; do
    jq "$mutation" "$test_work/live.json" > "$test_work/changed.json"
    mv "$test_work/live.json" "$test_work/original.json"
    mv "$test_work/changed.json" "$test_work/live.json"
    run bash "$test_work/harness.sh"
    [ "$status" -ne 0 ]
    mv "$test_work/original.json" "$test_work/live.json"
  done
  jq '.[0].replicas=-1' "$test_work/saved.json" > "$test_work/changed.json"
  mv "$test_work/saved.json" "$test_work/original.json"
  mv "$test_work/changed.json" "$test_work/saved.json"
  run bash "$test_work/harness.sh"
  [ "$status" -ne 0 ]
  mv "$test_work/original.json" "$test_work/saved.json"
  jq -s '.[0] |= del(.startupGroup) | .[]' "$test_work/projects.jsonl" > "$test_work/changed.json"
  mv "$test_work/projects.jsonl" "$test_work/original.json"
  mv "$test_work/changed.json" "$test_work/projects.jsonl"
  run bash "$test_work/harness.sh"
  [ "$status" -ne 0 ]
  mv "$test_work/original.json" "$test_work/projects.jsonl"
  jq 'del(.startupGroup)' "$test_work/projects.jsonl" > "$test_work/legacy-projects"
  mv "$test_work/legacy-projects" "$test_work/projects.jsonl"
  jq 'map(del(.metadata.labels["recipe-db.io/startup-group"]))' "$test_work/expected.json" > "$test_work/legacy-expected"
  mv "$test_work/legacy-expected" "$test_work/expected.json"
  jq '{items:.}' "$test_work/expected.json" > "$test_work/live.json"
  run bash "$test_work/harness.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$test_work/startup-mode")" = legacy ]
  jq '.items[0].metadata.labels["recipe-db.io/startup-group"]="backend"' "$test_work/live.json" > "$test_work/changed.json"
  mv "$test_work/changed.json" "$test_work/live.json"
  run bash "$test_work/harness.sh"
  [ "$status" -ne 0 ]
}

@test "candidate-only recovery validation checks stopped ownership without deleting" {
  local test_work="$FIXTURE_ROOT/candidate-validation"
  mkdir -p "$test_work"
  jq -n '{priorWorkloads:[{name:"recipes"}],candidate:{artifact:"candidate",
    workloads:[{name:"new-service"}]}}' > "$test_work/backup-state.json"
  jq -n '{items:[{metadata:{name:"recipes"}},
    {metadata:{name:"new-service",uid:"uid",resourceVersion:"rv",
      labels:{"app.kubernetes.io/part-of":"recipe-db"}},
      spec:{replicas:0,template:{metadata:{annotations:{"recipe-db/release":"candidate"}}}},
      status:{replicas:0,readyReplicas:0}}]}' > "$test_work/deployments.json"
  cat > "$test_work/harness.sh" << 'EOF'
work="$FIXTURE_ROOT/candidate-validation"
snapshot=$work
timeout=60
production_fail() { printf '%s\n' "$*" >&2; exit 1; }
backup_wait_pods_gone() { printf 'wait %s\n' "$*" >> "$work/commands.log"; }
kube() {
  printf '%s\n' "$*" >> "$work/commands.log"
  if [[ $* == "get deployments -o json" ]]; then cat "$work/deployments.json"; fi
}
EOF
  sed -n '/^release_recovery_remove_candidate_only_deployments() {/,/^}/p' \
    "$BATS_TEST_DIRNAME/../production-k3d.sh" >> "$test_work/harness.sh"
  printf '%s\n' 'release_recovery_remove_candidate_only_deployments validate-only' >> "$test_work/harness.sh"
  run bash "$test_work/harness.sh"
  [ "$status" -eq 0 ]
  grep -Fqx 'wait new-service' "$test_work/commands.log"
  run ! grep -q '^delete ' "$test_work/commands.log"
  jq 'del(.items[1].metadata.labels["app.kubernetes.io/part-of"])' \
    "$test_work/deployments.json" > "$test_work/changed.json"
  mv "$test_work/changed.json" "$test_work/deployments.json"
  run bash "$test_work/harness.sh"
  [ "$status" -ne 0 ]
  run ! grep -q '^delete ' "$test_work/commands.log"
}

@test "migration recovery preopen rejects late mode group barrier and Lease drift" {
  local test_work="$FIXTURE_ROOT/migration-preopen" mutation
  mkdir -p "$test_work/pulled"
  jq -c '.[]' << 'JSON' > "$test_work/projects.jsonl"
[
  {"name":"recipes","category":"backend","startupGroup":"backend"},
  {"name":"tags","category":"backend","startupGroup":"backend"},
  {"name":"search","category":"api","startupGroup":"projection"},
  {"name":"graphql","category":"api","startupGroup":"gateway"},
  {"name":"browse","category":"frontend","startupGroup":"gateway"}
]
JSON
  jq -n --slurpfile projects "$test_work/projects.jsonl" '
    {items:([$projects[] | {name,group:.startupGroup}] +
      [{name:"nats",group:"foundation"}] | map({
        metadata:{name:.name,labels:{"recipe-db.io/startup-group":.group}},
        spec:{replicas:1,template:{metadata:{annotations:{"recipe-db/release":"previous"}},
          spec:{containers:[{name:.name,image:(.name + "-image"),
            env:[{name:"MODE",value:(if .name == "graphql" then "backup"
              elif .name == "browse" then "preview" else "production" end)}]}]}}},
        status:{readyReplicas:1}}))}
  ' > "$test_work/deployments.json"
  jq '.items' "$test_work/deployments.json" > "$test_work/expected.json"
  jq '[.items[] | {name:.metadata.name,replicas:1,release:"previous",
    mode:(if .metadata.name == "browse" then "preview" else "production" end)}]' \
    "$test_work/deployments.json" > "$test_work/prior-workloads.json"
  jq -n --slurpfile projects "$test_work/projects.jsonl" \
    '{images:([$projects[] | {key:.name,value:(.name + "-image")}] | from_entries)}' \
    > "$test_work/pulled/release.json"
  jq -n '{spec:{holderIdentity:"holder"},metadata:{
    labels:{"app.kubernetes.io/part-of":"recipe-db"},
    annotations:{"recipe-db/operation":"backup","recipe-db/release":"previous",
      "recipe-db/phase":"migration-reopening"}}}' > "$test_work/lease.json"
  jq -n '{metadata:{labels:{"app.kubernetes.io/part-of":"recipe-db"}},
    data:{"routes.yml":("{\"blocked\":true}" | @base64)}}' > "$test_work/barrier.json"
  cat > "$test_work/harness.sh" << 'EOF'
work="$FIXTURE_ROOT/migration-preopen"
backup_id=holder
kube() {
  printf '%s\n' "$*" >> "$work/commands.log"
  case "$*" in
    'get deployments -o json') cat "$work/deployments.json" ;;
    '--namespace kube-system get secret recipe-db-routes -o json') cat "$work/barrier.json" ;;
    *) return 1 ;;
  esac
}
cluster_operation_lock_status() { cat "$work/lease.json"; }
backup_validate_startup_inventory() {
  lifecycle_inventory "$1" "$work/expected.json" "$work/prior-workloads.json" "$2"
}
restore_validate_public_barrier() { jq -e '.blocked == true' "$1" > /dev/null; }
restore_verify_installed_public_barrier() { return 0; }
EOF
  for function in lifecycle_inventory backup_validate_workload_images backup_verify_recovered_workloads release_recovery_verify_preopen; do
    sed -n "/^$function() {/,/^}/p" "$BATS_TEST_DIRNAME/../production-k3d.sh" \
      >> "$test_work/harness.sh"
  done
  printf '%s\n' 'release_recovery_verify_preopen previous' >> "$test_work/harness.sh"
  run bash "$test_work/harness.sh"
  [ "$status" -eq 0 ]
  for mutation in \
    '(.items[] | select(.metadata.name == "recipes").spec.template.spec.containers[0].env[0].value)="backup"' \
    '(.items[] | select(.metadata.name == "tags").status.readyReplicas)=0' \
    '(.items[] | select(.metadata.name == "recipes").metadata.labels["recipe-db.io/startup-group"])="gateway"' \
    '(.items[] | select(.metadata.name == "graphql").spec.template.spec.containers[0].env[0].value)="production"'; do
    cp "$test_work/deployments.json" "$test_work/original.json"
    jq "$mutation" "$test_work/original.json" > "$test_work/deployments.json"
    run bash "$test_work/harness.sh"
    [ "$status" -ne 0 ]
    mv "$test_work/original.json" "$test_work/deployments.json"
  done
  jq '.data["routes.yml"]=("{\"blocked\":false}" | @base64)' "$test_work/barrier.json" \
    > "$test_work/changed.json"
  mv "$test_work/barrier.json" "$test_work/original.json"
  mv "$test_work/changed.json" "$test_work/barrier.json"
  run bash "$test_work/harness.sh"
  [ "$status" -ne 0 ]
  mv "$test_work/original.json" "$test_work/barrier.json"
  jq '.spec.holderIdentity="foreign"' "$test_work/lease.json" > "$test_work/changed.json"
  mv "$test_work/changed.json" "$test_work/lease.json"
  run bash "$test_work/harness.sh"
  [ "$status" -ne 0 ]
  run ! grep -Eq 'set env|scale |apply |delete ' "$test_work/commands.log"
}

@test "grouped backup batches transitions and rebuilds projections before reopening" {
  prepare_grouped_backup
  local snapshot="$FIXTURE_ROOT/backups/grouped"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  local backend_resume projection_scale projection_wait reopen
  backend_resume=$(awk '/patch deployment\/tags .*"value":"production"/ {line=NR} END {print line}' "$MOCK_LOG")
  [ -n "$backend_resume" ]
  projection_scale=$(awk '/scale deployment\/browse --replicas=1/ {line=NR} END {print line}' "$MOCK_LOG")
  projection_wait=$(awk '/rollout status deployment\/search / {line=NR} END {print line}' "$MOCK_LOG")
  reopen=$(awk '/set env deployment\/graphql MODE=production/ {print NR; exit}' "$MOCK_LOG")
  [ "$projection_scale" -lt "$projection_wait" ]
  [ "$projection_wait" -lt "$reopen" ]
  jq -e 'any(.items[]; .metadata.name == "browse" and .spec.replicas == 0)' "$MOCK_LOG.deployments"
}

@test "group label drift during backup recovery retains the barrier and Lease" {
  prepare_grouped_backup
  local snapshot="$FIXTURE_ROOT/backups/grouped-drift" holder before
  run bash .scripts/production-k3d.sh backup-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  holder=$(jq -r .backupId "$snapshot/backup-state.json")
  jq 'del(.items[] | select(.metadata.name == "recipes").metadata.labels["recipe-db.io/startup-group"])' \
    "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  before=$(grep -Ec 'scale deployment/|set env deployment/' "$MOCK_LOG")
  run bash .scripts/production-k3d.sh backup-exit "$VALUES" "$snapshot" "$holder" "EXIT-$holder"
  [ "$status" -ne 0 ]
  [[ $output == *"startup groups"* ]]
  [ -e "$MOCK_LOG.lease" ]
  [ "$(grep -Ec 'scale deployment/|set env deployment/' "$MOCK_LOG")" -eq "$before" ]
  jq -e 'any(.items[]; .metadata.name == "graphql" and
    any(.spec.template.spec.containers[]; .name == "graphql" and
      any(.env[]?; .name == "MODE" and .value == "backup")))' "$MOCK_LOG.deployments"
}

@test "group label drift during recovery is detected before reopening" {
  prepare_grouped_backup
  export MOCK_FINAL_INVENTORY_DRIFT=true
  local snapshot="$FIXTURE_ROOT/backups/grouped-late-drift"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"recovered workload inventory changed"* ]]
  [ -e "$MOCK_LOG.lease" ]
  jq -e '.status == "recovery-required"' "$snapshot/backup-state.json"
  run ! grep -q 'set env deployment/graphql MODE=production' "$MOCK_LOG"
}

inject_preopen_backup_drift() {
  export MOCK_LATE_DRIFT=$1 MOCK_LATE_DRIFT_READ=${2:-2}
  mv bin/kubectl bin/kubectl-real
  cat > bin/kubectl << 'EOF'
#!/usr/bin/env bash
if [[ $* == *" get deployments -o json" && -f $MOCK_LOG.projection-port &&
  $(cat "$MOCK_LOG.projection-port") == 4000 && ! -f $MOCK_LOG.late-drift-applied ]]; then
  count=0
  [[ ! -f $MOCK_LOG.preopen-reads ]] || count=$(cat "$MOCK_LOG.preopen-reads")
  count=$((count + 1))
  printf '%s\n' "$count" > "$MOCK_LOG.preopen-reads"
  if [[ $count -eq $MOCK_LATE_DRIFT_READ ]]; then
    jq "$MOCK_LATE_DRIFT" "$MOCK_LOG.deployments" > "$MOCK_LOG.deployments.next"
    mv "$MOCK_LOG.deployments.next" "$MOCK_LOG.deployments"
    touch "$MOCK_LOG.late-drift-applied"
  fi
fi
exec "$(dirname "$0")/kubectl-real" "$@"
EOF
  chmod +x bin/kubectl
}

assert_backup_preopen_drift_blocks() {
  export MOCK_BACKUP=true
  inject_preopen_backup_drift "$1"
  local snapshot="$FIXTURE_ROOT/backups/preopen-drift"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"preopen workload state or GraphQL barrier changed"* ]]
  [ -e "$MOCK_LOG.late-drift-applied" ]
  [ -e "$MOCK_LOG.lease" ]
  jq -e '.status == "recovery-required"' "$snapshot/backup-state.json"
  run ! grep -q 'set env deployment/graphql MODE=production' "$MOCK_LOG"
  jq -e 'any(.items[]; .metadata.name == "graphql" and
    ((.spec.replicas // 1) == 0 or any(.spec.template.spec.containers[];
      .name == "graphql" and any(.env[]?; .name == "MODE" and .value == "backup"))))' \
    "$MOCK_LOG.deployments"
}

@test "late backend mode drift blocks backup recovery reopen" {
  assert_backup_preopen_drift_blocks \
    '(.items[] | select(.metadata.name == "recipes").spec.template.spec.containers[] |
      select(.name == "recipes").env[] | select(.name == "MODE").value)="backup"'
}

@test "late backend replica drift blocks backup recovery reopen" {
  assert_backup_preopen_drift_blocks \
    '(.items[] | select(.metadata.name == "recipes").spec.replicas)=0'
}

@test "late GraphQL mode drift reestablishes the backup barrier" {
  assert_backup_preopen_drift_blocks \
    '(.items[] | select(.metadata.name == "graphql").spec.template.spec.containers[] |
      select(.name == "graphql").env[] | select(.name == "MODE").value)="production"'
}

@test "late GraphQL replica drift blocks backup recovery reopen" {
  assert_backup_preopen_drift_blocks \
    '(.items[] | select(.metadata.name == "graphql").spec.replicas)=0'
}

@test "maintenance restoration detects late backend drift before changing GraphQL mode" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/maintenance" holder before
  run bash .scripts/production-k3d.sh maintenance-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  holder=$(jq -r .backupId "$snapshot/backup-state.json")
  run bash .scripts/production-k3d.sh backup-capture "$VALUES" "$snapshot"
  [ "$status" -eq 0 ]
  jq -n --arg id "$holder" '{backupId:$id,status:"verified-upload"}' > "$FIXTURE_ROOT/backups/status.json"
  inject_preopen_backup_drift \
    '(.items[] | select(.metadata.name == "recipes").spec.replicas)=0' 1
  before=$(wc -l < "$MOCK_LOG")
  run bash .scripts/production-k3d.sh maintenance-restore "$VALUES" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"preopen workload state or GraphQL barrier changed"* ]]
  [ -e "$MOCK_LOG.late-drift-applied" ]
  [ -e "$MOCK_LOG.lease" ]
  run ! awk -v before="$before" 'NR > before && /set env deployment\/graphql MODE=maintenance/ {found=1}
    END {exit !found}' "$MOCK_LOG"
  jq -e 'any(.items[]; .metadata.name == "graphql" and
    any(.spec.template.spec.containers[]; .name == "graphql" and
      any(.env[]?; .name == "MODE" and .value == "backup")))' "$MOCK_LOG.deployments"
}

@test "resume update failure after capture preserves the published snapshot and barrier" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/maintenance" holder before manifest_hash
  run bash .scripts/production-k3d.sh maintenance-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  holder=$(jq -r .backupId "$snapshot/backup-state.json")
  run bash .scripts/production-k3d.sh backup-capture "$VALUES" "$snapshot"
  [ "$status" -eq 0 ]
  manifest_hash=$(sha256sum "$snapshot/manifest.json")
  jq -n --arg id "$holder" '{backupId:$id,status:"verified-upload"}' > "$FIXTURE_ROOT/backups/status.json"
  before=$(wc -l < "$MOCK_LOG")
  export MOCK_RESUME_PATCH_FAIL=tags
  run bash .scripts/production-k3d.sh maintenance-restore "$VALUES" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"backend recovery failed"* ]]
  [ -e "$MOCK_LOG.resume-patch-failed" ]
  [ "$(sha256sum "$snapshot/manifest.json")" = "$manifest_hash" ]
  local service hash
  while IFS= read -r service; do
    hash=$(sha256sum "$snapshot/$service.tar")
    [ "${hash%% *}" = "$(jq -r --arg service "$service" '.inventory[] | select(.service == $service) | .sha256' "$snapshot/manifest.json")" ]
  done < <(jq -r '.inventory[].service' "$snapshot/manifest.json")
  awk -v before="$before" 'NR > before && /patch deployment\/recipes .*"value":"production"/ {found=1}
    END {exit !found}' "$MOCK_LOG"
  [ -e "$MOCK_LOG.lease" ]
  jq -e '.status == "backup-mode" and .phase == "restoration-pending"' "$snapshot/backup-state.json"
  run ! awk -v before="$before" 'NR > before && /set env deployment\/graphql MODE=(production|maintenance)/ {found=1}
    END {exit !found}' "$MOCK_LOG"
  jq -e '.items[] | select(.metadata.name == "graphql") |
    any(.spec.template.spec.containers[].env[]?; .name == "MODE" and .value == "backup")' \
    "$MOCK_LOG.deployments"
}

@test "recovery stop failure after maintenance capture preserves the published snapshot and barrier" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/maintenance" holder before manifest_hash
  run bash .scripts/production-k3d.sh maintenance-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  holder=$(jq -r .backupId "$snapshot/backup-state.json")
  run bash .scripts/production-k3d.sh backup-capture "$VALUES" "$snapshot"
  [ "$status" -eq 0 ]
  manifest_hash=$(sha256sum "$snapshot/manifest.json")
  jq -n --arg id "$holder" '{backupId:$id,status:"verified-upload"}' > "$FIXTURE_ROOT/backups/status.json"
  jq '(.items[] | select(.metadata.name == "tags").spec.replicas)=1' \
    "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  before=$(wc -l < "$MOCK_LOG")
  export MOCK_TRANSITION_PATCH_FAIL=tags
  run bash .scripts/production-k3d.sh maintenance-restore "$VALUES" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"backend recovery failed"* ]]
  [ -e "$MOCK_LOG.transition-patch-failed" ]
  [ "$(sha256sum "$snapshot/manifest.json")" = "$manifest_hash" ]
  local service hash
  while IFS= read -r service; do
    hash=$(sha256sum "$snapshot/$service.tar")
    [ "${hash%% *}" = "$(jq -r --arg service "$service" '.inventory[] | select(.service == $service) | .sha256' "$snapshot/manifest.json")" ]
  done < <(jq -r '.inventory[].service' "$snapshot/manifest.json")
  [ -e "$MOCK_LOG.lease" ]
  jq -e '.status == "backup-mode" and .phase == "restoration-pending"' "$snapshot/backup-state.json"
  run ! awk -v before="$before" 'NR > before && /patch deployment\/.*"value":"production"/ {found=1}
    END {exit !found}' "$MOCK_LOG"
  run ! awk -v before="$before" 'NR > before && /set env deployment\/graphql MODE=(production|maintenance)/ {found=1}
    END {exit !found}' "$MOCK_LOG"
}

@test "unexpected selected PVC user blocks maintenance recovery after capture" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/maintenance" holder before manifest_hash
  run bash .scripts/production-k3d.sh maintenance-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  holder=$(jq -r .backupId "$snapshot/backup-state.json")
  run bash .scripts/production-k3d.sh backup-capture "$VALUES" "$snapshot"
  [ "$status" -eq 0 ]
  manifest_hash=$(sha256sum "$snapshot/manifest.json")
  jq -n --arg id "$holder" '{backupId:$id,status:"verified-upload"}' > "$FIXTURE_ROOT/backups/status.json"
  before=$(wc -l < "$MOCK_LOG")
  export MOCK_RECOVERY_PVC_USER=true
  run bash .scripts/production-k3d.sh maintenance-restore "$VALUES" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"selected PVCs are still mounted by Pods"* ]]
  [ "$(sha256sum "$snapshot/manifest.json")" = "$manifest_hash" ]
  [ -e "$MOCK_LOG.lease" ]
  jq -e '.status == "backup-mode" and .phase == "restoration-pending"' "$snapshot/backup-state.json"
  run ! awk -v before="$before" 'NR > before && /patch deployment\/.*"value":"production"/ {found=1}
    END {exit !found}' "$MOCK_LOG"
  run ! awk -v before="$before" 'NR > before && /set env deployment\/graphql MODE=(production|maintenance)/ {found=1}
    END {exit !found}' "$MOCK_LOG"
}

@test "resume watch failure retains the GraphQL barrier and recovery Lease" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/resume-watch" holder before
  run bash .scripts/production-k3d.sh backup-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  holder=$(jq -r .backupId "$snapshot/backup-state.json")
  before=$(wc -l < "$MOCK_LOG")
  export MOCK_RESUME_WATCH_FAIL=true
  run bash .scripts/production-k3d.sh backup-exit "$VALUES" "$snapshot" "$holder" "EXIT-$holder"
  [ "$status" -ne 0 ]
  [[ $output == *"backend recovery failed"* ]]
  [[ $output == *"Pod termination watch"* ]]
  [ -e "$MOCK_LOG.resume-watch-fail" ]
  [ -e "$MOCK_LOG.lease" ]
  jq -e '.status == "recovery-required"' "$snapshot/backup-state.json"
  run ! awk -v before="$before" 'NR > before && /set env deployment\/graphql MODE=production/ {found=1}
    END {exit !found}' "$MOCK_LOG"
}

@test "gateway can become ready while a recovery backend is delayed behind the barrier" {
  prepare_recovery_gateway
  local snapshot="$FIXTURE_ROOT/backups/delayed-gateway" holder before
  run bash .scripts/production-k3d.sh backup-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  holder=$(jq -r .backupId "$snapshot/backup-state.json")
  before=$(wc -l < "$MOCK_LOG")
  export MOCK_RESUME_STALL=delayed
  run bash .scripts/production-k3d.sh backup-exit "$VALUES" "$snapshot" "$holder" "EXIT-$holder"
  [ "$status" -eq 0 ]
  [ -e "$MOCK_LOG.resume-gateway-observed" ]
  [ -e "$MOCK_LOG.resume-stall-observed" ]
  [ ! -e "$MOCK_LOG.resume-stalled" ]
  local gateway reopen
  gateway=$(awk -v before="$before" 'NR > before && /patch deployment\/mcp .*"replicas":1/ {print NR; exit}' "$MOCK_LOG")
  reopen=$(awk -v before="$before" 'NR > before && /set env deployment\/graphql MODE=production/ {print NR; exit}' "$MOCK_LOG")
  [ -n "$gateway" ] && [ -n "$reopen" ] && [ "$gateway" -lt "$reopen" ]
  [ ! -e "$MOCK_LOG.lease" ]
}

@test "stalled recovery backend keeps the early gateway behind the barrier and retains the Lease" {
  prepare_recovery_gateway
  jq '.timeoutSeconds=5' "$VALUES" > values.next
  mv values.next "$VALUES"
  local snapshot="$FIXTURE_ROOT/backups/stalled-gateway" holder before
  run bash .scripts/production-k3d.sh backup-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  holder=$(jq -r .backupId "$snapshot/backup-state.json")
  before=$(wc -l < "$MOCK_LOG")
  export MOCK_RESUME_STALL=stalled
  run bash .scripts/production-k3d.sh backup-exit "$VALUES" "$snapshot" "$holder" "EXIT-$holder"
  [ "$status" -ne 0 ]
  [[ $output == *"workload or PVC users did not converge"* ]]
  [ -e "$MOCK_LOG.resume-gateway-observed" ]
  [ -e "$MOCK_LOG.resume-stall-observed" ]
  [ -e "$MOCK_LOG.lease" ]
  jq -e '.status == "recovery-required"' "$snapshot/backup-state.json"
  run ! awk -v before="$before" 'NR > before && /set env deployment\/graphql MODE=production/ {found=1}
    END {exit !found}' "$MOCK_LOG"
}

@test "new backup refuses zero-replica participants before acquiring a Lease or barrier" {
  export MOCK_BACKUP=true
  jq '(.items[] | select(.metadata.name == "recipes" or .metadata.name == "tags") |
      .spec.replicas, .status.readyReplicas) = 0' "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  local command snapshot
  for command in backup-run backup-enter; do
    snapshot="$FIXTURE_ROOT/backups/zero-$command"
    : > "$MOCK_LOG"
    run bash .scripts/production-k3d.sh "$command" "$VALUES" "$ARTIFACT" "$snapshot"
    [ "$status" -ne 0 ]
    [[ $output == *"positive saved replicas"* && $output == *"recipes"* && $output == *"tags"* ]]
    [ ! -e "$MOCK_LOG.lease" ]
    [ ! -e "$snapshot" ]
    run ! grep -Eq 'create -f .*recipe-db-deploy|replace -f .*recipe-db-deploy|scale deployment/|set env deployment/' "$MOCK_LOG"
  done
}

@test "maintenance capture preserves its barrier state and Lease for zero-replica participants" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/maintenance" before state_hash lease_hash
  run bash .scripts/production-k3d.sh maintenance-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  jq '(.priorWorkloads[] | select(.name == "tags").replicas)=0' \
    "$snapshot/backup-state.json" > "$snapshot/backup-state.next"
  mv "$snapshot/backup-state.next" "$snapshot/backup-state.json"
  jq '(.items[] | select(.metadata.name == "tags") | .spec.replicas, .status.readyReplicas)=0' \
    "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  state_hash=$(sha256sum "$snapshot/backup-state.json")
  lease_hash=$(sha256sum "$MOCK_LOG.lease")
  before=$(wc -l < "$MOCK_LOG")
  run bash .scripts/production-k3d.sh backup-capture "$VALUES" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"positive saved replicas"* && $output == *"tags"* ]]
  [ "$(sha256sum "$snapshot/backup-state.json")" = "$state_hash" ]
  [ "$(sha256sum "$MOCK_LOG.lease")" = "$lease_hash" ]
  [ ! -e "$snapshot/manifest.json" ]
  run ! awk -v before="$before" 'NR > before && /scale deployment\/|set env deployment\/|replace -f .*recipe-db-deploy/ {found=1}
      END {exit !found}' "$MOCK_LOG"
  jq -e 'any(.items[]; .metadata.name == "graphql" and
      any(.spec.template.spec.containers[]; .name == "graphql" and
        any(.env[]?; .name == "MODE" and .value == "maintenance")))' "$MOCK_LOG.deployments"
}

@test "backup capture records the named frontend mode rather than a preceding sidecar" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/maintenance"
  jq '(.items[] | select(.metadata.name == "browse").spec.template.spec.containers) |=
        ([{name:"sidecar",image:"sidecar",env:[{name:"MODE",value:"sidecar-mode"}]}] +
          (map(if .name == "browse" then .env=[{name:"MODE",value:"preview"}] else . end)))' \
    "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  run bash .scripts/production-k3d.sh maintenance-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  jq -e 'any(.priorWorkloads[]; .name == "browse" and .mode == "preview"
        and .modeSource == "named-container")' "$snapshot/backup-state.json"
}

@test "backup capture treats an absent frontend mode as production, not a sidecar mode" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/maintenance"
  jq '(.items[] | select(.metadata.name == "browse").spec.template.spec.containers) |=
        ([{name:"sidecar",image:"sidecar",env:[{name:"MODE",value:"sidecar-mode"}]}] +
          (map(if .name == "browse" then del(.env) else . end)))' \
    "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  run bash .scripts/production-k3d.sh maintenance-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  jq -e 'any(.priorWorkloads[]; .name == "browse" and .mode == "production"
        and .modeSource == "named-container")' "$snapshot/backup-state.json"
}

@test "backup capture rejects duplicate frontend MODE values before the barrier" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/maintenance"
  jq '(.items[] | select(.metadata.name == "browse").spec.template.spec.containers[] |
        select(.name == "browse").env)=[{name:"MODE",value:"preview"},{name:"MODE",value:"production"}]' \
    "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  run bash .scripts/production-k3d.sh maintenance-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"frontend MODE must be absent or a single literal value"* ]]
  [ ! -e "$snapshot" ]
  [ ! -e "$MOCK_LOG.lease" ]
  run ! grep -Eq 'scale deployment/|set env deployment/' "$MOCK_LOG"
}

@test "backup-exit refuses ambiguous historical frontend mode without changing retained recovery" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/historical-mode" holder state_hash lease_hash before
  run bash .scripts/production-k3d.sh backup-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  holder=$(jq -r .backupId "$snapshot/backup-state.json")
  jq '(.priorWorkloads[] | select(.name == "browse")) |= del(.modeSource)' \
    "$snapshot/backup-state.json" > "$snapshot/backup-state.next"
  mv "$snapshot/backup-state.next" "$snapshot/backup-state.json"
  jq '(.items[] | select(.metadata.name == "browse").spec.template.spec.containers) |=
    ([{name:"sidecar",image:"sidecar",env:[{name:"MODE",value:"other"}]}] + .)' \
    "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  state_hash=$(sha256sum "$snapshot/backup-state.json")
  lease_hash=$(sha256sum "$MOCK_LOG.lease")
  before=$(wc -l < "$MOCK_LOG")
  run bash .scripts/production-k3d.sh backup-exit "$VALUES" "$snapshot" "$holder" "EXIT-$holder"
  [ "$status" -ne 0 ]
  [[ $output == *"historical frontend MODE is ambiguous"* ]]
  [ "$(sha256sum "$snapshot/backup-state.json")" = "$state_hash" ]
  [ "$(sha256sum "$MOCK_LOG.lease")" = "$lease_hash" ]
  run ! awk -v before="$before" 'NR > before && /scale deployment\/|set env deployment\/|replace -f .*recipe-db-deploy/ {found=1}
    END {exit !found}' "$MOCK_LOG"
  jq -e 'any(.items[]; .metadata.name == "graphql" and
    any(.spec.template.spec.containers[]; .name == "graphql" and
      any(.env[]?; .name == "MODE" and .value == "backup")))' "$MOCK_LOG.deployments"
}

@test "backup-exit recovers unambiguous historical frontend mode without a provenance marker" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/historical-safe" holder
  run bash .scripts/production-k3d.sh backup-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  holder=$(jq -r .backupId "$snapshot/backup-state.json")
  jq '(.priorWorkloads[] | select(.name == "browse")) |= del(.modeSource)' \
    "$snapshot/backup-state.json" > "$snapshot/backup-state.next"
  mv "$snapshot/backup-state.next" "$snapshot/backup-state.json"
  run bash .scripts/production-k3d.sh backup-exit "$VALUES" "$snapshot" "$holder" "EXIT-$holder"
  [ "$status" -eq 0 ]
  jq -e '.status == "recovered"' "$snapshot/backup-state.json"
  [ ! -e "$MOCK_LOG.lease" ]
}

@test "unmarked migration frontend mode never passes an empty provenance cache" {
  local test_work="$FIXTURE_ROOT/empty-mode-cache"
  mkdir -p "$test_work"
  printf '[{"name":"browse","mode":"production"}]\n' > "$test_work/prior-workloads.json"
  printf '{"name":"browse","category":"frontend"}\n' > "$test_work/projects.jsonl"
  {
    # shellcheck disable=SC2016
    printf '%s\n' 'set -u' 'work="$FIXTURE_ROOT/empty-mode-cache"' 'command=release-migration-recover'
    sed -n '/^backup_validate_saved_frontend_modes() {/,/^}/p' "$BATS_TEST_DIRNAME/../production-k3d.sh"
    # shellcheck disable=SC2016
    printf '%s\n' 'if [[ $1 == empty ]]; then snapshot=; else unset snapshot; fi'
    printf '%s\n' 'backup_validate_saved_frontend_modes'
  } > "$test_work/harness.sh"
  local snapshot_case
  for snapshot_case in empty unset; do
    run bash "$test_work/harness.sh" "$snapshot_case"
    [ "$status" -ne 0 ]
    [[ $output == *"historical frontend MODE provenance cannot be proved"* ]]
  done
}

@test "backup-exit refuses saved-zero search and infrastructure without starting them" {
  prepare_grouped_backup
  local snapshot="$FIXTURE_ROOT/backups/zero-recovery" holder name state_hash lease_hash before
  run bash .scripts/production-k3d.sh backup-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  holder=$(jq -r .backupId "$snapshot/backup-state.json")
  cp "$snapshot/backup-state.json" "$MOCK_LOG.original-state"
  for name in search nats; do
    jq --arg name "$name" '(.priorWorkloads[] | select(.name == $name).replicas)=0' \
      "$MOCK_LOG.original-state" > "$snapshot/backup-state.json"
    state_hash=$(sha256sum "$snapshot/backup-state.json")
    lease_hash=$(sha256sum "$MOCK_LOG.lease")
    before=$(wc -l < "$MOCK_LOG")
    run bash .scripts/production-k3d.sh backup-exit "$VALUES" "$snapshot" "$holder" "EXIT-$holder"
    [ "$status" -ne 0 ]
    [[ $output == *"zero-replica backend or infrastructure"* && $output == *"deployment/$name"* ]]
    [ "$(sha256sum "$snapshot/backup-state.json")" = "$state_hash" ]
    [ "$(sha256sum "$MOCK_LOG.lease")" = "$lease_hash" ]
    run ! awk -v before="$before" 'NR > before && /scale deployment\/|set env deployment\/|replace -f .*recipe-db-deploy/ {found=1}
      END {exit !found}' "$MOCK_LOG"
  done
  jq -e 'any(.items[]; .metadata.name == "graphql" and
    any(.spec.template.spec.containers[]; .name == "graphql" and
      any(.env[]?; .name == "MODE" and .value == "backup")))' "$MOCK_LOG.deployments"
}

@test "backup mode submits every saved participant and stops nonparticipants together" {
  local test_work="$FIXTURE_ROOT/start-modes"
  mkdir -p "$test_work"
  printf 'legacy\n' > "$test_work/startup-mode"
  jq -n '[{name:"future-storage",replicas:2},{name:"another-storage",replicas:1}]' \
    > "$test_work/prior-workloads.json"
  printf '["future-storage","another-storage","search"]\n' > "$test_work/maintenance-workloads.json"
  printf '{"name":"future-storage"}\n{"name":"another-storage"}\n' > "$test_work/backup-pvcs.jsonl"
  cat > "$test_work/harness.sh" << 'EOF'
backup_transition_run() {
  printf '%s\n' "$*" >> "$FIXTURE_ROOT/start-modes/commands.log"
  cp "$1" "$FIXTURE_ROOT/start-modes/submitted.json"
  [[ $2 == "$FIXTURE_ROOT/start-modes/backup-pvcs.jsonl" ]]
}
EOF
  {
    sed -n '/^backup_require_active_participants() {/,/^}/p' "$BATS_TEST_DIRNAME/../production-k3d.sh"
    sed -n '/^backup_start_modes() {/,/^}/p' "$BATS_TEST_DIRNAME/../production-k3d.sh"
    cat << 'EOF'
work="$FIXTURE_ROOT/start-modes"
timeout=60
backup_start_modes
EOF
  } >> "$test_work/harness.sh"

  run bash "$test_work/harness.sh"
  [ "$status" -eq 0 ]
  jq -e '. == [{name:"another-storage",mode:"backup",replicas:1},
    {name:"future-storage",mode:"backup",replicas:2},
    {name:"search",replicas:0}]' "$test_work/submitted.json"
  [ "$(wc -l < "$test_work/commands.log")" -eq 1 ]
  printf '[{"name":"future-storage","replicas":0},{"name":"another-storage","replicas":1}]\n' \
    > "$test_work/prior-workloads.json"
  : > "$test_work/commands.log"
  run bash "$test_work/harness.sh"
  [ "$status" -ne 0 ]
  [[ $output == *"future-storage"* ]]
  [ ! -s "$test_work/commands.log" ]
  rm "$test_work/startup-mode"
  : > "$test_work/commands.log"
  run bash "$test_work/harness.sh"
  [ "$status" -ne 0 ]
  [ ! -s "$test_work/commands.log" ]
  printf 'legacy\n' > "$test_work/startup-mode"
  printf '{invalid\n' > "$test_work/backup-pvcs.jsonl"
  run bash "$test_work/harness.sh"
  [ "$status" -ne 0 ]
  [ ! -s "$test_work/commands.log" ]
  rm "$test_work/backup-pvcs.jsonl"
  run bash "$test_work/harness.sh"
  [ "$status" -ne 0 ]
  [ ! -s "$test_work/commands.log" ]
}

@test "backup recovered workload verification rejects a helper left in backup mode" {
  local test_work="$FIXTURE_ROOT/verify-helpers"
  mkdir -p "$test_work"
  printf 'legacy\n' > "$test_work/startup-mode"
  printf '["recipes"]\n' > "$test_work/maintenance-workloads.json"
  printf '{"name":"recipes","category":"backend"}\n' > "$test_work/projects.jsonl"
  printf '[{"name":"recipes","replicas":1,"release":"r"}]\n' > "$test_work/prior-workloads.json"
  jq -n '{items:[{metadata:{name:"recipes"},spec:{replicas:1,template:{
    metadata:{annotations:{"recipe-db/release":"r"}},spec:{
      containers:[{name:"recipes",env:[{name:"MODE",value:"production"}]},
        {name:"storage-version",env:[{name:"MODE",value:"production"}]}],
      initContainers:[{name:"storage-version-gate",env:[{name:"MODE",value:"production"}]},
        {name:"unrelated",env:[{name:"MODE",value:"custom"}]}]}}},
    status:{readyReplicas:1}}]}' > "$test_work/deployments.json"
  cat > "$test_work/harness.sh" << 'EOF'
work="$FIXTURE_ROOT/verify-helpers"
kube() { cat "$work/deployments.json"; }
backup_validate_workload_images() { :; }
EOF
  sed -n '/^backup_verify_recovered_workloads() {/,/^}/p' "$BATS_TEST_DIRNAME/../production-k3d.sh" \
    >> "$test_work/harness.sh"
  cat >> "$test_work/harness.sh" << 'EOF'
names=${VERIFY_NAMES:-}
[[ -n $names ]] || names='["recipes"]'
backup_verify_recovered_workloads "$names"
EOF
  run bash "$test_work/harness.sh"
  [ "$status" -eq 0 ]
  local path
  for path in '.initContainers[0]' '.containers[1]'; do
    jq "(.items[0].spec.template.spec$path.env[0].value) = \"backup\"" \
      "$test_work/deployments.json" > "$test_work/drift.json"
    cp "$test_work/deployments.json" "$test_work/healthy.json"
    cp "$test_work/drift.json" "$test_work/deployments.json"
    run bash "$test_work/harness.sh"
    [ "$status" -ne 0 ]
    cp "$test_work/healthy.json" "$test_work/deployments.json"
  done
  printf '{invalid\n' > "$test_work/maintenance-workloads.json"
  run bash "$test_work/harness.sh"
  [ "$status" -ne 0 ]
  printf '["recipes"]\n' > "$test_work/maintenance-workloads.json"
  run env VERIFY_NAMES='["missing"]' bash "$test_work/harness.sh"
  [ "$status" -ne 0 ]
  rm "$test_work/startup-mode"
  run bash "$test_work/harness.sh"
  [ "$status" -ne 0 ]
}

@test "grouped recovery verifies saved frontend modes as well as backend modes" {
  local test_work="$FIXTURE_ROOT/verify-frontend-modes"
  mkdir -p "$test_work"
  printf 'grouped\n' > "$test_work/startup-mode"
  printf '["recipes","browse"]\n' > "$test_work/maintenance-workloads.json"
  jq -n '{name:"recipes",category:"backend"},{name:"browse",category:"frontend"},
    {name:"web",category:"frontend"}' > "$test_work/projects.jsonl"
  jq -n '[{name:"recipes",replicas:1,release:"r",mode:"production"},
    {name:"browse",replicas:1,release:"r",mode:"preview"},
    {name:"web",replicas:1,release:"r",mode:"production"}]' > "$test_work/prior-workloads.json"
  jq -n '{items:[{name:"recipes",mode:"production"},{name:"browse",mode:"preview"},
    {name:"web",mode:null}] | map({
      metadata:{name:.name},spec:{replicas:1,template:{
        metadata:{annotations:{"recipe-db/release":"r"}},
        spec:{containers:[{name:.name,env:(if .mode == null then []
          else [{name:"MODE",value:.mode}] end)}]}}},status:{readyReplicas:1}})}' > "$test_work/deployments.json"
  cat > "$test_work/harness.sh" << 'EOF'
work="$FIXTURE_ROOT/verify-frontend-modes"
kube() { cat "$work/deployments.json"; }
backup_validate_workload_images() { :; }
EOF
  sed -n '/^backup_verify_recovered_workloads() {/,/^}/p' "$BATS_TEST_DIRNAME/../production-k3d.sh" \
    >> "$test_work/harness.sh"
  printf '%s\n' 'backup_verify_recovered_workloads '"'"'["recipes","browse","web"]'"'" \
    >> "$test_work/harness.sh"
  run bash "$test_work/harness.sh"
  [ "$status" -eq 0 ]
  jq '(.items[] | select(.metadata.name == "web").spec.template.spec.containers[0].env)=[{name:"MODE",value:"drift"}]' \
    "$test_work/deployments.json" > "$test_work/drift.json"
  cp "$test_work/deployments.json" "$test_work/healthy.json"
  mv "$test_work/drift.json" "$test_work/deployments.json"
  run bash "$test_work/harness.sh"
  [ "$status" -ne 0 ]
  cp "$test_work/healthy.json" "$test_work/deployments.json"
  jq '(.items[] | select(.metadata.name == "browse").spec.template.spec.containers[0].env[0].value)="production"' \
    "$test_work/deployments.json" > "$test_work/drift.json"
  mv "$test_work/drift.json" "$test_work/deployments.json"
  run bash "$test_work/harness.sh"
  [ "$status" -ne 0 ]
  cp "$test_work/healthy.json" "$test_work/deployments.json"
  printf 'legacy\n' > "$test_work/startup-mode"
  printf '["recipes","browse","web"]\n' > "$test_work/maintenance-workloads.json"
  jq '(.[] | select(.name == "web").mode)="preview"' "$test_work/prior-workloads.json" > "$test_work/saved.json"
  mv "$test_work/saved.json" "$test_work/prior-workloads.json"
  jq '(.items[] | select(.metadata.name == "web").spec.template.spec.containers[0].env)=[{name:"MODE",value:"preview"}]' \
    "$test_work/deployments.json" > "$test_work/changed.json"
  mv "$test_work/changed.json" "$test_work/deployments.json"
  run bash "$test_work/harness.sh"
  [ "$status" -eq 0 ]
  jq '(.items[] | select(.metadata.name == "web").spec.template.spec.containers[0].env[0].value)="production"' \
    "$test_work/deployments.json" > "$test_work/drift.json"
  mv "$test_work/drift.json" "$test_work/deployments.json"
  run bash "$test_work/harness.sh"
  [ "$status" -ne 0 ]
}

@test "projection group starts other members without treating them as rebuilds" {
  local test_work="$FIXTURE_ROOT/projection-group"
  mkdir -p "$test_work"
  printf 'grouped\n' > "$test_work/startup-mode"
  jq -n '[{name:"search",group:"projection",replicas:1},
    {name:"browse",group:"gateway",replicas:0,mode:"preview"},
    {name:"future",group:"projection",replicas:2},
    {name:"web",group:"projection",replicas:0}]' > "$test_work/startup-inventory.json"
  cp "$test_work/startup-inventory.json" "$test_work/prior-workloads.json"
  jq -n '{name:"search",category:"api"},{name:"browse",category:"frontend"},
    {name:"future",category:"backend"},{name:"web",category:"frontend"}' > "$test_work/projects.jsonl"
  jq -n '{items:[{metadata:{name:"search"},spec:{template:{spec:{containers:[{name:"search"}]}}}},
    {metadata:{name:"browse"},spec:{template:{spec:{containers:[{name:"browse",
      env:[{name:"MODE",value:"production"}]}]}}}},
    {metadata:{name:"web"},spec:{template:{spec:{containers:[{name:"web"}]}}}},
    {metadata:{name:"future"},spec:{template:{spec:{
      containers:[{name:"future"},{name:"storage-version"}],
      initContainers:[{name:"storage-version-gate"}]}}}}]}' > "$test_work/deployments.json"
  cat > "$test_work/harness.sh" << 'EOF'
work="$FIXTURE_ROOT/projection-group"
timeout=60
command=restore
cluster_operation_lock_update() { :; }
backup_projection_route() { :; }
backup_stop() { printf 'stop %s\n' "$*" >> "$work/commands.log"; }
backup_wait_pods_gone() { printf 'gone %s\n' "$*" >> "$work/commands.log"; }
backup_state_write() { :; }
kube() {
  printf '%s\n' "$*" >> "$work/commands.log"
  if [[ $* == "get deployments -o json" ]]; then cat "$work/deployments.json"; fi
}
EOF
  for function in backup_mode_containers backup_set_backend_mode backup_refresh_projections; do
    sed -n "/^$function() {/,/^}/p" "$BATS_TEST_DIRNAME/../production-k3d.sh" >> "$test_work/harness.sh"
  done
  printf '%s\n' 'backup_refresh_projections' >> "$test_work/harness.sh"
  run bash "$test_work/harness.sh"
  [ "$status" -eq 0 ]
  for container in future storage-version storage-version-gate; do
    grep -Fqx "set env deployment/future MODE=production --containers=$container" "$test_work/commands.log"
  done
  grep -Fqx 'scale deployment/future --replicas=2' "$test_work/commands.log"
  grep -Fqx 'set env deployment/browse MODE=preview --containers=browse' "$test_work/commands.log"
  grep -Fqx 'scale deployment/web --replicas=0' "$test_work/commands.log"
  grep -Fqx 'gone web' "$test_work/commands.log"
  run ! grep -Eq 'rollout restart deployment/(future|web)|set env deployment/web' "$test_work/commands.log"
  [ "$(awk '/scale deployment\/web / {print NR}' "$test_work/commands.log")" -lt \
    "$(awk '/rollout status deployment\/search / {print NR}' "$test_work/commands.log")" ]
  printf 'legacy\n' > "$test_work/startup-mode"
  : > "$test_work/commands.log"
  run bash "$test_work/harness.sh"
  [ "$status" -eq 0 ]
  grep -Fqx 'set env deployment/browse MODE=preview --containers=browse' "$test_work/commands.log"
  printf '["web"]\n' > "$test_work/maintenance-workloads.json"
  jq '(.[] | select(.name == "web").mode)="preview"' "$test_work/prior-workloads.json" > "$test_work/saved.json"
  mv "$test_work/saved.json" "$test_work/prior-workloads.json"
  sed -n '/^backup_resume_workloads() {/,/^}/p' "$BATS_TEST_DIRNAME/../production-k3d.sh" \
    > "$test_work/resume-function.sh"
  {
    sed '/^backup_refresh_projections$/d' "$test_work/harness.sh"
    cat << 'EOF'
backup_transition_run() { cp "$1" "$work/submitted.json"; }
EOF
    cat "$test_work/resume-function.sh"
    printf '%s\n' 'backup_resume_workloads'
  } > "$test_work/resume-harness.sh"
  jq '(.[] | select(.name == "web").replicas)=1' "$test_work/prior-workloads.json" > "$test_work/saved.json"
  mv "$test_work/saved.json" "$test_work/prior-workloads.json"
  : > "$test_work/commands.log"
  run bash "$test_work/resume-harness.sh"
  [ "$status" -eq 0 ]
  jq -e '. == [{name:"web",replicas:1,mode:"preview",storageMode:"production"}]' "$test_work/submitted.json"
  jq '(.[] | select(.name == "web")) |= del(.mode)' "$test_work/prior-workloads.json" > "$test_work/saved.json"
  mv "$test_work/saved.json" "$test_work/prior-workloads.json"
  : > "$test_work/commands.log"
  run bash "$test_work/resume-harness.sh"
  [ "$status" -eq 0 ]
  jq -e '. == [{name:"web",replicas:1,mode:"production",storageMode:"production"}]' "$test_work/submitted.json"
  printf 'grouped\n' > "$test_work/startup-mode"
  printf '{invalid\n' > "$test_work/projects.jsonl"
  : > "$test_work/commands.log"
  run bash "$test_work/harness.sh"
  [ "$status" -ne 0 ]
  run ! grep -q '^scale deployment/' "$test_work/commands.log"
}

@test "recovery submits backend and gateway desired states together including saved zero replicas" {
  local test_work="$FIXTURE_ROOT/resume-desired"
  mkdir -p "$test_work"
  printf 'grouped\n' > "$test_work/startup-mode"
  printf '["recipes","web","offline","search","browse"]\n' > "$test_work/maintenance-workloads.json"
  jq -n '[{name:"recipes",replicas:2,group:"backend"},
    {name:"web",replicas:1,group:"gateway"},
    {name:"offline",replicas:0,group:"gateway"},
    {name:"search",replicas:1,group:"projection"},
    {name:"browse",replicas:1,group:"gateway"}]' > "$test_work/startup-inventory.json"
  jq 'map(. + {mode:(if .name == "web" then "preview" else "production" end)})' \
    "$test_work/startup-inventory.json" > "$test_work/prior-workloads.json"
  jq -n '{name:"recipes",category:"backend"},{name:"web",category:"frontend"},
    {name:"offline",category:"frontend"},{name:"search",category:"api"},
    {name:"browse",category:"frontend"}' > "$test_work/projects.jsonl"
  cat > "$test_work/harness.sh" << 'EOF'
work="$FIXTURE_ROOT/resume-desired"
backup_transition_run() {
  cp "$1" "$work/submitted.json"
  [[ ${FAIL_TRANSITION:-false} != true ]]
}
EOF
  sed -n '/^backup_resume_workloads() {/,/^}/p' "$BATS_TEST_DIRNAME/../production-k3d.sh" \
    >> "$test_work/harness.sh"
  printf '%s\n' 'backup_resume_workloads' >> "$test_work/harness.sh"
  run bash "$test_work/harness.sh"
  [ "$status" -eq 0 ]
  jq -e '. == [{name:"recipes",replicas:2,mode:"production"},
    {name:"web",replicas:1,mode:"preview",storageMode:"production"},
    {name:"offline",replicas:0}]' "$test_work/submitted.json"
  export FAIL_TRANSITION=true
  run bash "$test_work/harness.sh"
  [ "$status" -ne 0 ]
  unset FAIL_TRANSITION
  jq 'if .name == "offline" then .category="unknown" else . end' \
    "$test_work/projects.jsonl" > "$test_work/invalid.jsonl"
  mv "$test_work/invalid.jsonl" "$test_work/projects.jsonl"
  run bash "$test_work/harness.sh"
  [ "$status" -ne 0 ]
}

@test "projection failure retains the barrier Lease and recovery state" {
  export MOCK_BACKUP=true MOCK_PROJECTION_FAIL=true
  local snapshot="$FIXTURE_ROOT/backups/projection-failed"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"projection recovery failed"* ]]
  [ ! -e "$snapshot/manifest.json" ]
  [ -e "$MOCK_LOG.lease" ]
  jq -e '.status == "recovery-required"' "$snapshot/backup-state.json"
  run ! grep -q 'set env deployment/graphql MODE=production' "$MOCK_LOG"
}

@test "manual recovery refuses changed target values and holders without touching workloads" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/recovery-identity" holder before
  run bash .scripts/production-k3d.sh backup-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  holder=$(jq -r .backupId "$snapshot/backup-state.json")
  before=$(wc -l < "$MOCK_LOG")
  run bash .scripts/production-k3d.sh backup-exit "$VALUES" "$snapshot" wrong EXIT-wrong
  [ "$status" -ne 0 ]
  [ "$(wc -l < "$MOCK_LOG")" -eq "$before" ]
  set_value '.timeoutSeconds=601'
  run bash .scripts/production-k3d.sh backup-exit "$VALUES" "$snapshot" "$holder" "EXIT-$holder"
  [ "$status" -ne 0 ]
  [[ $output == *"original values"* ]]
  [ -e "$MOCK_LOG.lease" ]
  [ "$(wc -l < "$MOCK_LOG")" -eq "$before" ]
}

@test "projection refresh completes before the GraphQL client barrier is removed" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/projections"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  local refresh reopen
  refresh=$(awk '/rollout status deployment\/search / {line=NR} END {print line}' "$MOCK_LOG")
  reopen=$(awk '/set env deployment\/graphql MODE=production/ {print NR; exit}' "$MOCK_LOG")
  [ "$refresh" -lt "$reopen" ]
  grep -q '"targetPort":4001' "$MOCK_LOG"
  grep -q '"targetPort":4000' "$MOCK_LOG"
  jq -e '.inventory[] | select(.service == "tags") |
    any(.files[]; .path == "tags.sqlite-wal")' "$snapshot/manifest.json"
  jq -e 'all(.inventory[]; .service != "search" and .service != "browse")' "$snapshot/manifest.json"
}

@test "manual recovery refuses changed container digests before touching workloads" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/recovery-image-drift" holder before
  run bash .scripts/production-k3d.sh backup-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  holder=$(jq -r .backupId "$snapshot/backup-state.json")
  jq '(.items[] | select(.metadata.name == "recipes").spec.template.spec.containers[0].image)="foreign:latest"' \
    "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  before=$(grep -Ec 'scale deployment/|set env deployment/' "$MOCK_LOG")
  run bash .scripts/production-k3d.sh backup-exit "$VALUES" "$snapshot" "$holder" "EXIT-$holder"
  [ "$status" -ne 0 ]
  [[ $output == *"container images do not match"* ]]
  [ -e "$MOCK_LOG.lease" ]
  [ "$(grep -Ec 'scale deployment/|set env deployment/' "$MOCK_LOG")" -eq "$before" ]
}

@test "acquired backup Lease can be explicitly recovered before any workload mutation" {
  jq -n '{metadata:{name:"recipe-db-deploy",namespace:"kube-system",uid:"lease-uid",resourceVersion:"42",
    labels:{"app.kubernetes.io/part-of":"recipe-db"},
    annotations:{"recipe-db/operation":"backup","recipe-db/phase":"acquired"}},
    spec:{holderIdentity:"backup-preflight"}}' > "$MOCK_LOG.lease"
  run bash .scripts/production-k3d.sh lock-recover "$VALUES" backup-preflight RECOVER-backup-preflight
  [ "$status" -eq 0 ]
  [ ! -e "$MOCK_LOG.lease" ]
  run ! grep -Eq 'scale deployment/|set env deployment/' "$MOCK_LOG"
}

@test "recovered backend validation happens before GraphQL is reopened" {
  export MOCK_BACKUP=true MOCK_RECOVERY_DRIFT=true
  local snapshot="$FIXTURE_ROOT/backups/recovery-count-drift"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"backend recovery failed"* ]]
  [ -e "$MOCK_LOG.lease" ]
  [ ! -e "$snapshot/manifest.json" ]
  run ! grep -q 'set env deployment/graphql MODE=production' "$MOCK_LOG"
}

@test "failed GraphQL reopen and reblock rollout falls back to stopping all GraphQL Pods" {
  export MOCK_BACKUP=true MOCK_GRAPHQL_REOPEN_FAIL=true
  local snapshot="$FIXTURE_ROOT/backups/reopen-failure"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"stopping GraphQL to preserve the client barrier"* ]]
  [ -e "$MOCK_LOG.lease" ]
  jq -e 'any(.items[]; .metadata.name == "graphql" and .spec.replicas == 0)' "$MOCK_LOG.deployments"
  jq -e '.status == "recovery-required"' "$snapshot/backup-state.json"
}

@test "backup-exit stops cleanup workers before production backends resume" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/cleanup-interrupted" holder before stopped restored
  run bash .scripts/production-k3d.sh backup-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  holder=$(jq -r .backupId "$snapshot/backup-state.json")
  [ -e "$MOCK_LOG.cleanup-job" ]
  before=$(wc -l < "$MOCK_LOG")
  run bash .scripts/production-k3d.sh backup-exit "$VALUES" "$snapshot" "$holder" "EXIT-$holder"
  [ "$status" -eq 0 ]
  [ ! -e "$MOCK_LOG.cleanup-job" ]
  stopped=$(awk -v before="$before" 'NR > before && /get pods -l job-name=backup-cleanup/ {print NR; exit}' "$MOCK_LOG")
  restored=$(awk -v before="$before" 'NR > before && /patch deployment\/recipes .*"value":"production"/ {print NR; exit}' "$MOCK_LOG")
  [ -n "$stopped" ] && [ -n "$restored" ]
  [ "$stopped" -lt "$restored" ]
  [ ! -e "$MOCK_LOG.lease" ]
}

@test "backup-exit retains the barrier and Lease if cleanup workers cannot be deleted" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/cleanup-not-stopped" holder
  run bash .scripts/production-k3d.sh backup-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  holder=$(jq -r .backupId "$snapshot/backup-state.json")
  export MOCK_CLEANUP_DELETE_FAIL=true
  run bash .scripts/production-k3d.sh backup-exit "$VALUES" "$snapshot" "$holder" "EXIT-$holder"
  [ "$status" -ne 0 ]
  [[ $output == *"cleanup workers could not be stopped"* ]]
  [ -e "$MOCK_LOG.lease" ]
  run ! grep -Eq 'set env deployment/graphql MODE=production|patch deployment/recipes .*"value":"production"' "$MOCK_LOG"
}

@test "backup-exit credential unlink failure never restores public production" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/credential-cleanup-failure" holder
  run bash .scripts/production-k3d.sh backup-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  holder=$(jq -r .backupId "$snapshot/backup-state.json")
  mkdir "$snapshot.previous-runtime-secret.json"
  run bash .scripts/production-k3d.sh backup-exit "$VALUES" "$snapshot" "$holder" "EXIT-$holder"
  [ "$status" -ne 0 ]
  [ -e "$MOCK_LOG.lease" ]
  run ! grep -Eq 'set env deployment/graphql MODE=production|patch deployment/recipes .*"value":"production"' "$MOCK_LOG"
  jq -e '.status == "recovery-required"' "$snapshot/backup-state.json" > /dev/null
}
