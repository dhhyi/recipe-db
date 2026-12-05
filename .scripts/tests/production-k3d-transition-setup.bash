load test_helper

setup() {
  setup_fixture production-k3d.sh
  setup_mock_bin
  use_mise_tools
  export MOCK_TRANSITION_DOUBLE="$BATS_TEST_DIRNAME/production-k3d-transition-double.bash"
  export MOCK_TRANSITION_FAULT="" MOCK_TRANSITION_RV=41
  mkdir -p transition
  export TRANSITION_WORK="$FIXTURE_ROOT/transition"
  jq -n '{items:[
    {metadata:{name:"recipes"},spec:{replicas:2,template:{metadata:{},
      spec:{containers:[{name:"recipes",image:"immutable",
        env:[{name:"MODE",value:"production"},{name:"UNCHANGED",value:"yes"}]},
        {name:"storage-version",env:[{name:"MODE",value:"production"}]}],
        initContainers:[{name:"storage-version-gate",env:[{name:"MODE",value:"production"}]},
          {name:"unrelated",env:[{name:"MODE",value:"custom"}]}],
        volumes:[{name:"data",persistentVolumeClaim:{claimName:"recipes"}}]}}}},
    {metadata:{name:"search"},spec:{replicas:1,template:{metadata:{},
      spec:{containers:[{name:"search",image:"immutable"}],volumes:[]}}}}
  ]}' > "$MOCK_LOG.deployments"
  printf '[{"name":"recipes","replicas":2,"mode":"backup"},{"name":"search","replicas":0}]\n' \
    > "$TRANSITION_WORK/desired.json"
  printf '{"name":"recipes","pvc":"recipes"}\n' > "$TRANSITION_WORK/backup-pvcs.jsonl"
  cp "$TRANSITION_WORK/desired.json" "$TRANSITION_WORK/prior-workloads.json"
  cat > "$TRANSITION_WORK/harness.sh" << 'EOF'
#!/usr/bin/env bash
set -uo pipefail
source "$MOCK_TRANSITION_DOUBLE"
work="$TRANSITION_WORK"
namespace=recipe-db
context=test
pod_watch_pid=
timeout=2
kube() {
  printf '%s\n' "$*" >> "$MOCK_LOG"
  case "$*" in
    "get deployments -o json")
      if [[ $MOCK_TRANSITION_FAULT == stale && -e $MOCK_LOG.transition-patches ]]; then
        transition_deployments | jq '.items[0].status.observedGeneration=0'
      elif [[ $MOCK_TRANSITION_FAULT == stalled && -e $MOCK_LOG.transition-patches ]]; then
        transition_deployments | jq '.items[0].status.readyReplicas=0'
      else transition_deployments; fi ;;
    "get replicasets -o json")
      if [[ $MOCK_TRANSITION_FAULT == wrong-deployment && -e $MOCK_LOG.transition-patches ]]; then
        transition_replicasets | jq '.items[0].metadata.ownerReferences[0].uid="foreign"'
      elif [[ $MOCK_TRANSITION_FAULT == wrong-template && -e $MOCK_LOG.transition-patches ]]; then
        transition_replicasets | jq '.items[0].spec.template.spec.containers[0].image="old"'
      else transition_replicasets; fi ;;
    "get pods -o json")
      if [[ ! -e $MOCK_LOG.transition-patches ]]; then
        transition_pods "" | tee "$MOCK_LOG.original-pods"
      else
        transition_pods "" | jq --arg fault "$MOCK_TRANSITION_FAULT" \
          --slurpfile original "$MOCK_LOG.original-pods" '
          if $fault == "terminating" then
            .items[0].metadata.deletionTimestamp="2026-01-01T00:00:00Z"
          elif $fault == "original" then .items += [$original[0].items[0]]
          elif $fault == "missing" then .items=[]
          elif $fault == "extra" then .items += [.items[0] | .metadata.uid="extra"]
          elif $fault == "wrong-owner" then
            .items[0].metadata.ownerReferences[0].uid="foreign"
          elif $fault == "wrong-mode" then
            .items[0].spec.containers[0].env[0].value="production"
          elif $fault == "not-ready" then .items[0].status.conditions[0].status="False"
          elif $fault == "pvc-user" then .items += [{
            metadata:{name:"foreign",uid:"foreign"},spec:{containers:[{name:"foreign"}],
              volumes:[{persistentVolumeClaim:{claimName:"recipes"}}]},
            status:{phase:"Running"}}]
          else . end'
      fi ;;
    "patch deployment/"*)
      if [[ $MOCK_TRANSITION_FAULT == partial && $* == *deployment/search* ]]; then return 1; fi
      transition_patch "$@" ;;
    "get --raw "*)
      printf '%s\n' "$BASHPID" > "$MOCK_LOG.watch-pid"
      touch "$MOCK_LOG.watch-started"
      [[ $MOCK_TRANSITION_FAULT != disconnected ]] || return 1
      if [[ $MOCK_TRANSITION_FAULT == history ]]; then
        echo '{"type":"ERROR","object":{"code":410,"reason":"Expired"}}'; return 0
      fi
      if [[ $MOCK_TRANSITION_FAULT == watch-error ]]; then
        echo '{"type":"ERROR","object":{"code":500,"reason":"InternalError"}}'; return 0
      fi
      [[ $MOCK_TRANSITION_FAULT != delayed-watch ]] || sleep 0.2
      while :; do
        if [[ -f $MOCK_LOG.events && $MOCK_TRANSITION_FAULT != missing-evidence ]]; then
          if [[ $MOCK_TRANSITION_FAULT == unclean ]]; then
            jq -c '.object.status.containerStatuses[0].state.terminated.exitCode=137' "$MOCK_LOG.events"
          elif [[ $MOCK_TRANSITION_FAULT == incomplete-evidence ]]; then
            jq -c '.object.status.containerStatuses |= .[0:1] |
              .object.status.initContainerStatuses=[]' "$MOCK_LOG.events"
          else cat "$MOCK_LOG.events"; fi
        fi
        sleep 0.05
      done ;;
    *) printf 'unexpected kubectl: %s\n' "$*" >&2; return 98 ;;
  esac
}
export -f kube transition_deployments transition_pods transition_replicasets transition_patch
EOF
  cat > bin/kubectl << 'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 && $1 != get ]]; do shift; done
kube "$@"
EOF
  chmod +x bin/kubectl
  local function
  while IFS= read -r function; do
    sed -n "/^$function() {/,/^}/p" "$BATS_TEST_DIRNAME/../production-k3d.sh" \
      >> "$TRANSITION_WORK/harness.sh"
  done < <(sed -n 's/^\(backup_transition_[a-z_]*\)() {.*/\1/p' "$BATS_TEST_DIRNAME/../production-k3d.sh")
  sed -n '/^backup_mode_containers() {/,/^}/p' "$BATS_TEST_DIRNAME/../production-k3d.sh" \
    >> "$TRANSITION_WORK/harness.sh"
  cat >> "$TRANSITION_WORK/harness.sh" << 'EOF'
backup_transition_run "$work/desired.json" "$work/backup-pvcs.jsonl"
EOF
}

run_transition() {
  run bash "$TRANSITION_WORK/harness.sh"
}

assert_transition_refused() {
  run_transition
  [ "$status" -ne 0 ]
  if [[ -f $MOCK_LOG.watch-pid ]]; then
    run kill -0 "$(cat "$MOCK_LOG.watch-pid")"
    [ "$status" -ne 0 ]
  fi
}
