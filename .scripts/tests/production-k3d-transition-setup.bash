# shellcheck disable=SC2154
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
        {name:"storage-version",image:"immutable",env:[{name:"MODE",value:"production"}]}],
        initContainers:[{name:"storage-version-gate",image:"immutable",env:[{name:"MODE",value:"production"}]},
          {name:"unrelated",image:"immutable",env:[{name:"MODE",value:"custom"}]}],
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
artifact=test
trap 'backup_transition_cleanup; exit 143' TERM
trap 'backup_transition_cleanup; exit 130' INT
kube() {
  printf '%s\n' "$*" >> "$MOCK_LOG"
  case "$*" in
    "get deployments -o json")
      if [[ $MOCK_TRANSITION_FAULT == barrier-entry-* && ! -e $MOCK_LOG.transition-patches ||
        $MOCK_TRANSITION_FAULT == barrier-final-* && -e $MOCK_LOG.transition-patches ]]; then
        echo "fault:$MOCK_TRANSITION_FAULT" >> "$MOCK_LOG"
        transition_deployments | jq --arg fault "$MOCK_TRANSITION_FAULT" '
          if $fault | endswith("mode") then
            (.items[] | select(.metadata.name == "graphql").spec.template.spec.containers[0].env[0].value)="production"
          else (.items[] | select(.metadata.name == "graphql").spec.replicas)=2 end'
        return
      fi
      if [[ $MOCK_TRANSITION_FAULT == deadline && -e $MOCK_LOG.transition-patches ]]; then
        echo fault:deadline >> "$MOCK_LOG"
        sleep 3
      fi
      if [[ $MOCK_TRANSITION_FAULT == final-api-error &&
        ( -e $MOCK_LOG.transition-patches || ${MOCK_SELECTIVE_STOP:-false} == true && -e $MOCK_LOG.original-pods ) ]]; then
        echo fault:final-api-error >> "$MOCK_LOG"
        return 1
      fi
      if [[ $MOCK_TRANSITION_FAULT == stale &&
        ( -e $MOCK_LOG.transition-patches || ${MOCK_SELECTIVE_STOP:-false} == true && -e $MOCK_LOG.original-pods ) ]]; then
        echo fault:stale >> "$MOCK_LOG"
        transition_deployments | jq '.items[0].status.observedGeneration=0'
      elif [[ $MOCK_TRANSITION_FAULT == barrier-final-generation && -e $MOCK_LOG.transition-patches ]]; then
        echo fault:barrier-final-generation >> "$MOCK_LOG"
        transition_deployments | jq '(.items[] | select(.metadata.name == "graphql").status.observedGeneration)=0'
      elif [[ $MOCK_TRANSITION_FAULT == stalled && -e $MOCK_LOG.transition-patches ]]; then
        echo fault:stalled >> "$MOCK_LOG"
        transition_deployments | jq '.items[0].status.readyReplicas=0'
      elif [[ $MOCK_TRANSITION_FAULT == failed-rollout && -e $MOCK_LOG.transition-patches ]]; then
        echo fault:failed-rollout >> "$MOCK_LOG"
        transition_deployments | jq '.items[0].status.conditions=[
          {type:"Progressing",status:"False",reason:"ProgressDeadlineExceeded"}]'
      else transition_deployments; fi ;;
    "get replicasets -o json")
      if [[ -e $MOCK_LOG.transition-patches ]]; then
        case "$MOCK_TRANSITION_FAULT" in
          wrong-deployment | wrong-template) echo "fault:$MOCK_TRANSITION_FAULT" >> "$MOCK_LOG" ;;
        esac
      fi
      if [[ $MOCK_TRANSITION_FAULT == wrong-deployment && -e $MOCK_LOG.transition-patches ]]; then
        transition_replicasets | jq '.items[0].metadata.ownerReferences[0].uid="foreign"'
      elif [[ $MOCK_TRANSITION_FAULT == wrong-template && -e $MOCK_LOG.transition-patches ]]; then
        transition_replicasets | jq '.items[0].spec.template.spec.containers[0].image="old"'
      else transition_replicasets; fi ;;
    "get --raw /api/v1/namespaces/recipe-db/pods" | "get pods -o json")
      if [[ $MOCK_TRANSITION_FAULT == initial-api-error ]]; then
        echo fault:initial-api-error >> "$MOCK_LOG"; return 1
      fi
      if [[ ! -e $MOCK_LOG.transition-patches ]]; then
        [[ -n $MOCK_TRANSITION_RV ]] || echo "fault:$MOCK_TRANSITION_FAULT" >> "$MOCK_LOG"
        transition_pods "" | jq --arg lingering "${MOCK_LINGERING_POD:-}" '
          if $lingering != "" then .items += [{
            metadata:{name:"search-terminating",uid:"search-terminating",
              labels:{"app.kubernetes.io/name":"search"},deletionTimestamp:"2026-01-01T00:00:00Z"},
            spec:{containers:[{name:"search"}]},status:{phase:"Running"}}] else . end
        ' | tee "$MOCK_LOG.original-pods"
        if [[ ${MOCK_LINGERING_POD:-} == clean ]]; then
          jq -c '.items[] | select(.metadata.uid == "search-terminating") |
            .status.containerStatuses=[{name:"search",state:{terminated:{
              exitCode:0,finishedAt:"2026-12-05T22:00:00Z"}}}] |
            {type:"DELETED",object:.}' "$MOCK_LOG.original-pods" >> "$MOCK_LOG.events"
        fi
      else
        case "$MOCK_TRANSITION_FAULT" in
          terminating | original | missing | extra | wrong-owner | wrong-mode | not-ready | pvc-user | container-drift | ephemeral | barrier-final-pod)
            echo "fault:$MOCK_TRANSITION_FAULT" >> "$MOCK_LOG" ;;
        esac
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
          elif $fault == "container-drift" then .items[0].spec.containers[0].command=["foreign-writer"]
          elif $fault == "ephemeral" then .items[0].spec.ephemeralContainers=[{name:"debug",image:"writer"}]
          elif $fault == "barrier-final-pod" then
            (.items[] | select(.metadata.labels["app.kubernetes.io/name"] == "graphql")
              .spec.containers[0].env[0].value)="production"
          elif $fault == "pvc-user" then .items += [{
            metadata:{name:"foreign",uid:"foreign"},spec:{containers:[{name:"foreign"}],
              volumes:[{persistentVolumeClaim:{claimName:"recipes"}}]},
            status:{phase:"Running"}}]
          else . end'
      fi ;;
    "patch deployment/"*)
      if [[ $MOCK_TRANSITION_FAULT == partial && $* == *deployment/search* ]]; then
        echo fault:partial >> "$MOCK_LOG"; return 1
      fi
      if [[ $MOCK_TRANSITION_FAULT == overlap && $* == *deployment/search* ]]; then
        transition_pods "" > "$MOCK_LOG.overlap-pods"
      fi
      if [[ $MOCK_TRANSITION_FAULT == corrupt-response ]]; then
        echo fault:corrupt-response >> "$MOCK_LOG"
        transition_patch "$@" | jq '.spec.template.spec.containers[0].image="unexpected"'
      else
        [[ $MOCK_TRANSITION_FAULT != cas ]] || echo fault:cas >> "$MOCK_LOG"
        transition_patch "$@"
      fi ;;
    "get --raw "*)
      printf '%s\n' "$BASHPID" > "$MOCK_LOG.watch-pid"
      touch "$MOCK_LOG.watch-started"
      case "$MOCK_TRANSITION_FAULT" in
        disconnected | clean-eof | history | watch-error | malformed | truncated-eof | missing-evidence | unclean | incomplete-evidence | late-sidecar | late-production-pod | old-ephemeral | cancelled-unknown | cancelled-error)
          echo "fault:$MOCK_TRANSITION_FAULT" >> "$MOCK_LOG" ;;
      esac
      if [[ $MOCK_TRANSITION_FAULT == ignores-term ]]; then trap '' TERM; fi
      [[ $MOCK_TRANSITION_FAULT != disconnected ]] || return 1
      if [[ $MOCK_TRANSITION_FAULT == history ]]; then
        echo '{"type":"ERROR","object":{"code":410,"reason":"Expired"}}'; return 0
      fi
      if [[ $MOCK_TRANSITION_FAULT == watch-error ]]; then
        echo '{"type":"ERROR","object":{"code":500,"reason":"InternalError"}}'; return 0
      fi
      if [[ $MOCK_TRANSITION_FAULT == malformed ]]; then echo '{bad}'; return 0; fi
      if [[ $MOCK_TRANSITION_FAULT == truncated-eof ]]; then printf '{"type":'; return 0; fi
      if [[ $MOCK_TRANSITION_FAULT == delayed-watch ]]; then
        until [[ -f $MOCK_LOG.transition-patches &&
          $(wc -l < "$MOCK_LOG.transition-patches") -eq 2 ]]; do sleep 0.02; done
        touch "$MOCK_LOG.connected-after-shutdown"
      fi
      if [[ $MOCK_TRANSITION_FAULT == cancelled-partial || $MOCK_TRANSITION_FAULT == cancelled-unknown ||
        $MOCK_TRANSITION_FAULT == cancelled-error || $MOCK_TRANSITION_FAULT == clean-eof ]]; then
        until [[ -f $MOCK_LOG.events && -f $MOCK_LOG.original-pods &&
          $(wc -l < "$MOCK_LOG.events") -eq $(jq '.items | length' "$MOCK_LOG.original-pods") ]]; do
          sleep 0.02
        done
      fi
      while :; do
        if [[ -f $MOCK_LOG.events && $MOCK_TRANSITION_FAULT != missing-evidence ]]; then
          if [[ $MOCK_TRANSITION_FAULT == unclean ]]; then
            jq -c '.object.status.containerStatuses[0].state.terminated.exitCode=137' "$MOCK_LOG.events"
          elif [[ $MOCK_TRANSITION_FAULT == incomplete-evidence ]]; then
            jq -c '.object.status.containerStatuses |= .[0:1] |
              .object.status.initContainerStatuses=[]' "$MOCK_LOG.events"
          elif [[ $MOCK_TRANSITION_FAULT == late-sidecar ]]; then
            jq -c '.object.status.initContainerStatuses=[{name:"storage-version",
              state:{terminated:{exitCode:137,finishedAt:"2026-12-05T22:00:00Z"}}}]' "$MOCK_LOG.events"
          elif [[ $MOCK_TRANSITION_FAULT == old-ephemeral ]]; then
            jq -c '.object.status.ephemeralContainerStatuses=[{name:"debug",
              state:{terminated:{exitCode:137,finishedAt:"2026-12-05T22:00:00Z"}}}]' "$MOCK_LOG.events"
          elif [[ $MOCK_TRANSITION_FAULT == late-production-pod || $MOCK_TRANSITION_FAULT == replacement-pod ]]; then
            jq -sc --arg fault "$MOCK_TRANSITION_FAULT" '.[0] |
              .object.metadata.uid="late-pod" |
              if $fault == "replacement-pod" then
                .object.spec.containers[0].env |=
                  (map(if .name == "MODE" then .value="backup" else . end))
              else . end |
              (.type="ADDED"), (.type="DELETED" |
                .object.status.containerStatuses[0].state.terminated.exitCode=137)' "$MOCK_LOG.events"
            cat "$MOCK_LOG.events"
          else cat "$MOCK_LOG.events"; fi
          if [[ $MOCK_TRANSITION_FAULT == clean-eof ]]; then
            touch "$MOCK_LOG.clean-eof"
            return 0
          fi
          if [[ $MOCK_TRANSITION_FAULT == cancelled-partial || $MOCK_TRANSITION_FAULT == cancelled-unknown ||
            $MOCK_TRANSITION_FAULT == cancelled-error ]]; then
            if [[ $MOCK_TRANSITION_FAULT == cancelled-partial ]]; then
              printf '{"type":"ADDED","object":{"metadata":{"uid":"late-pod"}'
            elif [[ $MOCK_TRANSITION_FAULT == cancelled-error ]]; then printf '{"type":"ERROR","object":{'
            else printf '{"type":"ER'; fi
            while :; do sleep 0.05; done
          fi
        fi
        sleep 0.05
      done ;;
    *) printf 'unexpected kubectl: %s\n' "$*" >&2; return 98 ;;
  esac
}
export -f kube transition_deployments transition_pods transition_replicasets transition_patch
backup_validate_workload_images() { :; }
backup_validate_startup_inventory() { :; }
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
backup_transition_run "$work/desired.json" "${MOCK_TRANSITION_PVCS-$work/backup-pvcs.jsonl}" \
  "${MOCK_TRANSITION_ANCHOR:-}" "${MOCK_SELECTIVE_STOP:-false}"
EOF
}

prepare_anchored_transition() {
  # shellcheck source=.scripts/tests/production-k3d-transition-double.bash
  source "$MOCK_TRANSITION_DOUBLE"
  jq '.items += [{metadata:{name:"graphql"},spec:{replicas:1,template:{metadata:{},
    spec:{containers:[{name:"graphql",image:"immutable",env:[{name:"MODE",value:"backup"}]}],
      volumes:[]}}}}]' "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
  jq '. += [{name:"graphql",replicas:1}]' "$TRANSITION_WORK/prior-workloads.json" > prior.next
  mv prior.next "$TRANSITION_WORK/prior-workloads.json"
  export MOCK_TRANSITION_ANCHOR="$TRANSITION_WORK/anchor.json"
  transition_deployments > "$MOCK_TRANSITION_ANCHOR"
  mkdir -p "$TRANSITION_WORK/graphql-barrier-verification"
  jq -c '.items[] | select(.metadata.name == "graphql")' "$MOCK_TRANSITION_ANCHOR" \
    > "$TRANSITION_WORK/graphql-barrier-verification/submitted.jsonl"
}

run_transition() {
  run bash "$TRANSITION_WORK/harness.sh"
}

assert_transition_refused() {
  run_transition
  [ "$status" -ne 0 ]
  grep -Fq "fault:$MOCK_TRANSITION_FAULT" "$MOCK_LOG"
  case "$MOCK_TRANSITION_FAULT" in
    unclean | incomplete-evidence | late-sidecar | late-production-pod | old-ephemeral)
      [[ $output == *"original Pod shutdown was unclean"* ]]
      ;;
    missing-evidence) [[ $output == *"termination evidence is missing"* ]] ;;
    clean-eof)
      [[ $output == *"watch exited before cancellation (status 0)"* ]]
      [ -e "$MOCK_LOG.clean-eof" ]
      jq -se --slurpfile originals "$TRANSITION_WORK/transition-1/original-identities.json" '
        . as $events | all($originals[0][]; .uid as $uid |
          any($events[]; .type == "DELETED" and .object.metadata.uid == $uid))' \
        "$TRANSITION_WORK/transition-1/termination-events.json"
      ;;
  esac
  if [[ -f $MOCK_LOG.watch-pid ]]; then
    run kill -0 "$(cat "$MOCK_LOG.watch-pid")"
    [ "$status" -ne 0 ]
  fi
}
