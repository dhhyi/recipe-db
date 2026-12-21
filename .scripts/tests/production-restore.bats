#!/usr/bin/env bats

load test_helper

@test "restore forward tracks the kubectl process instead of an exported wrapper" {
  mkdir -p bin
  cat > bin/kubectl << 'EOF'
#!/usr/bin/env bash
printf 'Forwarding from 127.0.0.1:12345 -> 3000\n'
exec sleep 60
EOF
  chmod +x bin/kubectl
  cat > forward-harness.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
context=k3d-disposable
namespace=recipe-db
timeout=3
kubectl() {
  printf 'exported wrapper was used\n' > "$FIXTURE_ROOT/work/wrapper-used"
  return 1
}
export -f kubectl
restore_forward deployment/traefik 3000 "$work/forward.log" > "$work/forwarded-port"
[ "$(cat "$work/forwarded-port")" = 12345 ]
pid=$restore_forward_pid
restore_stop_forwards
! kill -0 "$pid" 2> /dev/null
EOF
  run env "PATH=$FIXTURE_ROOT/bin:$PATH" bash forward-harness.sh
  [ "$status" -eq 0 ]
  [ ! -e work/wrapper-used ]
}

@test "restore preserves a LoadBalancer default in historical Traefik values" {
  cat > work/rendered-base.yml << 'EOF'
kind: HelmChartConfig
metadata: {name: traefik, namespace: kube-system}
spec:
  valuesContent: |
    deployment: {replicas: 1}
    ports:
      websecure: {expose: {default: false}}
      rest-internal: {expose: {default: false}}
EOF
  cp work/rendered-base.yml original.yml
  cat > ingress-harness.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
namespace=recipe-db
target=$1
production_fail() { printf '%s\n' "$*" >&2; exit 1; }
restore_ingress_values
EOF
  for target in local pi; do
    cp original.yml work/rendered-base.yml
    run bash ingress-harness.sh "$target"
    [ "$status" -eq 0 ]
    yq -o=json '.spec.valuesContent | from_yaml' work/rendered-base.yml \
      | jq -e '
        .service.spec.type == "LoadBalancer" and
        .service.spec.allocateLoadBalancerNodePorts == false and
        .providers.kubernetesCRD.enabled == true and
        .providers.kubernetesCRD.allowEmptyServices == true and
        .providers.kubernetesCRD.namespaces == ["recipe-db"] and
        .providers.kubernetesCRD.crossProviderNamespaces == ["recipe-db"] and
        .deployment == {replicas:1} and .ports.websecure.expose.default == false and
        .ports["rest-internal"].expose.default == false'
  done
  {
    cat original.yml
    printf '%s\n' '---'
    cat original.yml
  } > work/rendered-base.yml
  run bash ingress-harness.sh local loopback
  [ "$status" -ne 0 ]
  [[ $output == *"exactly one Traefik HelmChartConfig"* ]]
}

@test "restore enables CRD routes and excludes server-managed Traefik metadata" {
  jq -n '{
    apiVersion:"helm.cattle.io/v1",kind:"HelmChartConfig",
    metadata:{name:"traefik",namespace:"kube-system",
      labels:{"app.kubernetes.io/part-of":"recipe-db"},
      annotations:{"example.org/keep":"value"},
      resourceVersion:"123",uid:"fixture",creationTimestamp:"2026-01-01T00:00:00Z",
      generation:2,managedFields:[]},
    spec:{valuesContent:"service:\n  spec:\n    type: ClusterIP\nproviders:\n  kubernetesCRD:\n    enabled: false\n"},status:{}
  }' > work/installed.json
  jq 'del(.metadata.resourceVersion,.metadata.uid,.metadata.creationTimestamp,
    .metadata.generation,.metadata.managedFields,.status)' work/installed.json > work/rendered.yml
  cat > ingress-apply.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
namespace=recipe-db
kube() {
  case "$*" in
    *"get helmchartconfig traefik"*) cat "$work/installed.json" ;;
    *"annotate helmchartconfig traefik kubectl.kubernetes.io/last-applied-configuration-"*)
      touch "$work/repaired" ;;
    *"apply -f "*)
      [[ ${POLLUTED:-false} != true || -f $work/repaired ]]
      yq -o=json '.' "${*: -1}" | jq -e '
        .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
        and .metadata.annotations["example.org/keep"] == "value"
        and (.metadata | has("resourceVersion") | not)
        and (.metadata | has("uid") | not)
        and (.metadata | has("creationTimestamp") | not)
        and (.metadata | has("generation") | not)
        and (.metadata | has("managedFields") | not)
        and (.metadata.annotations | has("kubectl.kubernetes.io/last-applied-configuration") | not)
        and (has("status") | not)' > /dev/null ;;
    *) return 1 ;;
  esac
}
restore_patch_public_ingress_type() { :; }
restore_set_public_ingress_type "$2" "$1"
jq -e '.providers.kubernetesCRD.enabled == true
  and .providers.kubernetesCRD.allowEmptyServices == true
  and .providers.kubernetesCRD.namespaces == ["recipe-db"]
  and .providers.kubernetesCRD.crossProviderNamespaces == ["recipe-db"]' \
  "$work/restore-helm-desired.json" > /dev/null
EOF
  for source in installed rendered; do
    rm -f work/repaired
    run bash ingress-apply.sh "$source" ClusterIP
    [ "$status" -eq 0 ]
    [ ! -e work/repaired ]
    run bash ingress-apply.sh "$source" LoadBalancer
    [ "$status" -eq 0 ]
    jq '.metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"] =
      ({metadata:{resourceVersion:"old",uid:"old"}} | tojson)' \
      work/installed.json > work/polluted.json
    mv work/polluted.json work/installed.json
    POLLUTED=true run bash ingress-apply.sh "$source" ClusterIP
    [ "$status" -eq 0 ]
    [ -e work/repaired ]
    jq 'del(.metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"])' \
      work/installed.json > work/clean.json
    mv work/clean.json work/installed.json
  done
}

@test "route Secret preparation preserves an existing Secret and reports failures" {
  printf '{}\n' > work/restore-barrier-routes.json
  cat > route-secret-harness.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
kube() {
  case "$*" in
    *"get secret recipe-db-routes"*)
      case "$MODE" in
        existing) echo '{"metadata":{"name":"recipe-db-routes"}}' ;;
        read-failure) return 1 ;;
      esac ;;
    *"create secret generic recipe-db-routes"*)
      [[ $MODE != create-failure ]] || return 1
      echo '{"kind":"Secret","metadata":{"name":"recipe-db-routes"}}' ;;
    *"apply -f -")
      jq -e '.kind == "Secret" and .metadata.name == "recipe-db-routes"' > /dev/null || return 1
      touch "$work/applied" ;;
    *) return 1 ;;
  esac
}
restore_ensure_route_secret
EOF
  MODE=existing run bash route-secret-harness.sh
  [ "$status" -eq 0 ]
  [ ! -e work/applied ]
  for mode in read-failure create-failure; do
    MODE="$mode" run bash route-secret-harness.sh
    [ "$status" -ne 0 ]
    [ ! -e work/applied ]
  done
}

@test "public ingress convergence rejects Services with incorrect ownership or no ports" {
  cat > ingress-identity.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
timeout=1
restore_helm_ingress_converged() { return 0; }
case_name=$1
kube() {
  if [[ $* == *"patch service traefik"* ]]; then
    touch "$work/unexpected-patch"
    return 0
  fi
  jq -n --arg invalid "$case_name" '
    {metadata:{name:"traefik",namespace:"kube-system"},
      spec:{type:"ClusterIP",selector:{"app.kubernetes.io/name":"traefik"},
        ports:[{port:80}]},status:{loadBalancer:{}}} |
    if $invalid == "name" then .metadata.name = "other"
    elif $invalid == "namespace" then .metadata.namespace = "other"
    elif $invalid == "selector" then .spec.selector["app.kubernetes.io/name"] = "other"
    else .spec.ports = [] end'
}
if [[ $2 == patch ]]; then
  restore_patch_public_ingress_type ClusterIP
else
  restore_wait_public_ingress_type ClusterIP
fi
EOF
  for case_name in name namespace selector ports; do
    run bash ingress-identity.sh "$case_name" wait
    [ "$status" -ne 0 ]
    run bash ingress-identity.sh "$case_name" patch
    [ "$status" -ne 0 ]
    [ ! -e work/unexpected-patch ]
  done
}

@test "recovery barrier preserves the generated routes without adding a maintenance route" {
  jq -n '{
    http:{routers:{
      graphql:{entrypoints:["web"],service:"graphql"},
      "public-graphql":{entrypoints:["websecure"],service:"graphql"},
      "graphql-internal":{entrypoints:["rest-internal"],service:"graphql-projection"},
      browse:{entrypoints:["web"],service:"browse"},
      "public-browse":{entrypoints:["websecure"],service:"browse"}
    },services:{graphql:{},browse:{}}}
  }' > work/routes.json
  cat > barrier-harness.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
namespace=recipe-db
restore_build_public_barrier_routes work/routes.json work/barrier.json 8082
restore_validate_public_barrier work/barrier.json
EOF
  run bash barrier-harness.sh
  [ "$status" -eq 0 ]
  cmp work/routes.json work/barrier.json
  jq -e '.http.routers.graphql.entrypoints == ["web"]
    and .http.routers["public-graphql"].entrypoints == ["websecure"]
    and .http.routers["graphql-internal"].entrypoints == ["rest-internal"]
    and .http.routers["restore-public-barrier"] == null' work/barrier.json
  cat > validate-barrier.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
namespace=recipe-db
restore_validate_public_barrier "$1"
EOF
  for mutation in \
    '.http.routers=null' \
    '.tcp.routers={"unsafe":{}}'; do
    jq "$mutation" work/barrier.json > work/invalid-barrier.json
    run bash validate-barrier.sh work/invalid-barrier.json
    [ "$status" -ne 0 ]
  done
}

@test "Kubernetes routes reconcile only owned stale resources with UID preconditions" {
  jq -n '{apiVersion:"traefik.io/v1alpha1",kind:"IngressRoute",
    metadata:{name:"keep",namespace:"recipe-db",
      labels:{"recipe-db/traefik-managed":"true"}},spec:{}}' \
    > work/kubernetes-routes.json
  jq -n '{
    items:[
      {metadata:{name:"keep",namespace:"recipe-db",uid:"keep-uid",
        labels:{"recipe-db/traefik-managed":"true"}},spec:{}},
      {metadata:{name:"stale",namespace:"recipe-db",uid:"stale-uid",
        labels:{"recipe-db/traefik-managed":"true"}},spec:{}}
    ]
    }' > work/kubernetes-routes-api.json
  cat > reconcile-routes.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
namespace=recipe-db
timeout=${CRD_TIMEOUT:-1}
kube() {
  printf '%s\n' "$*" >> "$MOCK_LOG"
  case "$*" in
    "wait --for=create crd/ingressroutes.traefik.io "*)
      [[ ${FAIL_ROUTE_CRD_CREATE:-false} != true ]] || return 1 ;;
    "wait --for=condition=Established crd/ingressroutes.traefik.io "*)
      if [[ ${CRD_CONDITIONS_PENDING:-false} == always ||
        (${CRD_CONDITIONS_PENDING:-false} == true && ! -f $work/crd-observed) ]]; then
        touch "$work/crd-observed"
        echo 'error: .status.conditions accessor error: <nil> is of the type <nil>, expected []interface{}' >&2
        return 1
      fi
      if [[ ${FAIL_ROUTE_CRD:-false} == true ]]; then
        echo 'permission denied inspecting CRD' >&2
        return 1
      fi ;;
    *"apply -f "*)
      [[ ${FAIL_ROUTE_APPLY:-false} != true ]] || return 1 ;;
    *"get ingressroutes.traefik.io"*)
      cat "$work/kubernetes-routes-api.json" ;;
    *"delete --raw /apis/traefik.io/v1alpha1/namespaces/recipe-db/ingressroutes/stale "*)
      jq -e '.preconditions.uid == "stale-uid"' "${*: -1}" > /dev/null
      [[ ${FAIL_ROUTE_DELETE:-false} != true ]] || return 1
      jq 'del(.items[] | select(.metadata.name == "stale"))' \
        "$work/kubernetes-routes-api.json" > "$work/kubernetes-routes-api.next"
      mv "$work/kubernetes-routes-api.next" "$work/kubernetes-routes-api.json" ;;
    *"wait --for=delete ingressroute.traefik.io stale"*) ;;
  esac
}
restore_apply_kubernetes_routes "$work/kubernetes-routes.json"
EOF
  run bash reconcile-routes.sh
  [ "$status" -eq 0 ]
  grep -Fxq 'wait --for=create crd/ingressroutes.traefik.io --timeout=1s' "$MOCK_LOG"
  grep -Fxq 'wait --for=condition=Established crd/ingressroutes.traefik.io --timeout=1s' "$MOCK_LOG"
  [ "$(awk '/wait --for=create crd\/ingressroutes.traefik.io/ {print NR; exit}' "$MOCK_LOG")" \
    -lt "$(awk '/wait --for=condition=Established crd\/ingressroutes.traefik.io/ {print NR; exit}' "$MOCK_LOG")" ]
  [ "$(awk '/wait --for=condition=Established crd\/ingressroutes.traefik.io/ {print NR; exit}' "$MOCK_LOG")" \
    -lt "$(awk '/--namespace recipe-db apply -f / {print NR; exit}' "$MOCK_LOG")" ]
  grep -q '^--namespace recipe-db apply -f ' "$MOCK_LOG"
  grep -q 'delete --raw /apis/traefik.io/v1alpha1/namespaces/recipe-db/ingressroutes/stale' "$MOCK_LOG"
  jq -e '.apiVersion == "meta.k8s.io/v1" and .kind == "DeleteOptions"
    and .preconditions.uid == "stale-uid"' work/restore-delete-options.json
  run ! grep -q 'ingressroutes/keep' "$MOCK_LOG"
  : > "$MOCK_LOG"
  run env FAIL_ROUTE_CRD_CREATE=true bash reconcile-routes.sh
  [ "$status" -ne 0 ]
  [[ $output == *"Traefik IngressRoute CRD did not become established"* ]]
  run ! grep -q 'wait --for=condition=Established\|apply -f ' "$MOCK_LOG"
  : > "$MOCK_LOG"
  run env FAIL_ROUTE_CRD=true bash reconcile-routes.sh
  [ "$status" -ne 0 ]
  [[ $output == *"permission denied inspecting CRD"* &&
    $output == *"Traefik IngressRoute CRD did not become established"* ]]
  [ "$(grep -c 'wait --for=condition=Established crd/ingressroutes.traefik.io' "$MOCK_LOG")" -eq 1 ]
  run ! grep -q 'apply -f ' "$MOCK_LOG"
  : > "$MOCK_LOG"
  run env CRD_TIMEOUT=3 CRD_CONDITIONS_PENDING=true bash reconcile-routes.sh
  [ "$status" -eq 0 ]
  [ "$(grep -c 'wait --for=condition=Established crd/ingressroutes.traefik.io' "$MOCK_LOG")" -eq 2 ]
  grep -q '^--namespace recipe-db apply -f ' "$MOCK_LOG"
  : > "$MOCK_LOG"
  run env CRD_TIMEOUT=2 CRD_CONDITIONS_PENDING=always bash reconcile-routes.sh
  [ "$status" -ne 0 ]
  [[ $output == *".status.conditions accessor error"* &&
    $output == *"Traefik IngressRoute CRD did not become established"* ]]
  run ! grep -q 'apply -f ' "$MOCK_LOG"
  : > "$MOCK_LOG"
  jq '.items += [{metadata:{name:"stale",namespace:"recipe-db",uid:"stale-uid",
    labels:{"recipe-db/traefik-managed":"true"}},spec:{}}]' \
    work/kubernetes-routes-api.json > work/kubernetes-routes-api.next
  mv work/kubernetes-routes-api.next work/kubernetes-routes-api.json
  run env FAIL_ROUTE_DELETE=true bash reconcile-routes.sh
  [ "$status" -ne 0 ]
  [[ $output != *"success"* ]]
}

@test "restore startup without Google never requests an absent Redis deployment" {
  printf '[{"name":"nats","replicas":1},{"name":"typesense","replicas":1},{"name":"graphql","replicas":1},{"name":"browse-maintenance","replicas":1},{"name":"recipes","replicas":1},{"name":"search","replicas":1},{"name":"browse","replicas":1}]\n' \
    > work/prior-workloads.json
  cat > start-harness.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
timeout=3
google_enabled=false
restore_validate_startup_inventory() { echo legacy > "$work/startup-mode"; }
kube() {
  printf 'kube %s\n' "$*" >> "$MOCK_LOG"
  [[ $* != *deployment/redis* ]]
}
backup_projection_route() { printf 'route %s\n' "$*" >> "$MOCK_LOG"; }
backup_refresh_projections() { printf 'refresh\n' >> "$MOCK_LOG"; }
restore_start
EOF
  run bash start-harness.sh
  [ "$status" -eq 0 ]
  grep -q 'scale deployment/typesense --replicas=1' "$MOCK_LOG"
  grep -q 'scale deployment/recipes --replicas=1' "$MOCK_LOG"
  grep -Fxq 'refresh' "$MOCK_LOG"
  run ! grep -q deployment/redis "$MOCK_LOG"
}

@test "unlabeled historical restore uses the real shared selector and retains barriers on failure" {
  sed -n '/^lifecycle_inventory() {/,/^}/p' "$BATS_TEST_DIRNAME/../production-k3d.sh" > selector.sh
  sed -n '/^backup_verify_recovered_workloads() {/,/^}/p' "$BATS_TEST_DIRNAME/../production-k3d.sh" > verifier.sh
  jq -n '["nats","typesense","recipes","images","graphql","browse-maintenance","search","browse","mcp"] |
    map({kind:"Deployment",metadata:{name:.},spec:{replicas:1,
      template:{metadata:{annotations:{"recipe-db/release":"release"}},
        spec:{containers:[{name:.,env:[{name:"MODE",value:"production"}]}]}}}})' > work/expected.json
  jq -r '.[] | "---\n" + @json' work/expected.json > work/rendered.yml
  jq '{items:map(.spec.replicas=0 | .status={replicas:0} |
    if .metadata.name == "graphql" or .metadata.name == "recipes" or .metadata.name == "images"
    then .spec.template.spec.containers[0].env[0].value="backup" else . end)}' \
    work/expected.json > work/live.json
  jq -r '.items[] | "---\n" + @json' work/live.json > work/restore-stopped.yml
  jq '[.[] | {name:.metadata.name,replicas:1,release:"release"} +
    (if .metadata.name == "mcp" then {mode:"maintenance"} else {} end)]' work/expected.json \
    > work/prior-workloads.json
  jq -c '.[] | select(.metadata.name == "recipes" or .metadata.name == "images" or .metadata.name == "graphql" or
    .metadata.name == "search" or .metadata.name == "browse" or .metadata.name == "mcp") |
    {name:.metadata.name,category:(if .metadata.name == "browse" or .metadata.name == "mcp" then "frontend" else "api" end)} +
    (if .metadata.name == "browse" or .metadata.name == "mcp" then {}
     elif .metadata.name == "recipes" then {backupRole:"authoritative-read-only"}
     elif .metadata.name == "images" then {backupRole:"cleanup-participant",devcontainer:{ports:[8082]}}
     else {backupRole:"derived-stateless"} end)' \
    work/expected.json > work/projects.jsonl
  cat > historical-start.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
source "$FIXTURE_ROOT/selector.sh"
work="$FIXTURE_ROOT/work"
artifact=release
timeout=3
google_enabled=false
command=restore
restore_started=true
restore_barrier=true
restore_application_installed=true
restore_current_phase=rebuilding
restore_state="$work"
lock_holder=fixture
retain_lock=false
kube() {
  printf '%s\n' "$*" >> "$MOCK_LOG"
  if [[ $* == 'get deployments -o json' ]]; then cat "$work/live.json"; fi
}
backup_validate_workload_images() { :; }
backup_projection_route() { printf 'route %s\n' "$1" >> "$MOCK_LOG"; }
backup_refresh_projections() { echo refresh >> "$MOCK_LOG"; }
restore_routes_apply() { echo barrier >> "$MOCK_LOG"; }
restore_apply_public_ingress_barrier() { echo barrier >> "$MOCK_LOG"; }
restore_reload_public_routes() { :; }
backup_reblock_graphql() { echo reblock >> "$MOCK_LOG"; }
recovery_stop_workers() { echo stop-workers >> "$MOCK_LOG"; }
restore_guard_stop() { :; }
restore_state_write() { :; }
cluster_operation_lock_update() { :; }
trap 'result=$?; restore_cleanup "$result"; echo "lease-retained $retain_lock" >> "$MOCK_LOG"' EXIT
restore_start
EOF
  local before
  before=$(sha256sum work/projects.jsonl work/expected.json)
  run bash historical-start.sh
  [ "$status" -eq 0 ]
  [ "$(sha256sum work/projects.jsonl work/expected.json)" = "$before" ]
  [ "$(cat work/startup-mode)" = legacy ]
  grep -Fxq 'scale deployment/recipes --replicas=1' "$MOCK_LOG"
  grep -Fxq 'set env deployment/mcp MODE=maintenance --containers=mcp' "$MOCK_LOG"
  grep -Fxq 'wait --for=condition=complete job/nats-init --timeout=3s' "$MOCK_LOG"
  [ "$(grep -n '^rollout status deployment/graphql ' "$MOCK_LOG" | cut -d: -f1)" -lt \
    "$(grep -n '^refresh$' "$MOCK_LOG" | cut -d: -f1)" ]

  jq '{items:map(.status={readyReplicas:1} |
    if .metadata.name == "graphql" or .metadata.name == "mcp"
    then .spec.template.spec.containers[0].env[0].value="maintenance" else . end)}' \
    work/expected.json > work/ready.json
  printf '[]\n' > work/maintenance-workloads.json
  cat > historical-verify.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/verifier.sh"
work="$FIXTURE_ROOT/work"
kube() { cat "$work/ready.json"; }
backup_validate_workload_images() { :; }
backup_verify_recovered_workloads "$(jq -c '[.[].name]' "$work/prior-workloads.json")" maintenance
EOF
  run bash historical-verify.sh
  [ "$status" -eq 0 ]
  jq '(.items[] | select(.metadata.name == "mcp") |
    .spec.template.spec.containers[0].env[0].value)="production"' work/ready.json > work/drift.json
  mv work/drift.json work/ready.json
  run bash historical-verify.sh
  [ "$status" -ne 0 ]

  jq -n --slurpfile saved work/prior-workloads.json '{revision:"revision",priorWorkloads:$saved[0]}' \
    > work/restore-state.json
  cat > historical-saved.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
source "$FIXTURE_ROOT/selector.sh"
work="$FIXTURE_ROOT/work"
restore_state="$work"
release_root="$work"
namespace=fixture
artifact=release
pull_release() { revision=revision; }
production_secrets() { :; }
production_fail() { printf '%s\n' "$*" >&2; exit 1; }
render() { :; }
application_project_metadata_to_jsonl() { :; }
backup_validate_workload_images() { :; }
routes() { echo '{}' > "$work/routes.yml"; }
restore_build_public_barrier_routes() { :; }
restore_validate_public_barrier() { :; }
annotate_credentials() { :; }
kube() {
  case "$*" in
    'get secret recipe-db-runtime -o json')
      jq -n '{metadata:{namespace:"fixture",labels:{"app.kubernetes.io/part-of":"recipe-db"}},
        data:{"graphql-ingress-secret":("a"*43 | @base64),"typesense-api-key":("a"*64 | @base64)}}' ;;
    'get deployments -o json') cat "$work/ready.json" ;;
    *) return 1 ;;
  esac
}
restore_prepare_saved_release
EOF
  jq '(.items[] | select(.metadata.name == "mcp") |
    .spec.template.spec.containers[0].env[0].value)="maintenance"' work/ready.json > work/fixed.json
  mv work/fixed.json work/ready.json
  run bash historical-saved.sh
  [ "$status" -eq 0 ]
  [ "$(cat work/startup-mode)" = legacy ]
  jq -e 'any(.[]; .name == "mcp" and .mode == "maintenance")' work/prior-workloads.json
  jq '.items |= map(select(.metadata.name != "mcp"))' work/ready.json > work/missing.json
  mv work/missing.json work/ready.json
  run bash historical-saved.sh
  [ "$status" -ne 0 ]
  [[ $output == *"saved restore workload inventory differs"* ]]

  jq '(.items[] | select(.metadata.name == "graphql") |
    .spec.template.spec.containers[0].env[0].value)="production"' work/live.json > work/drift.json
  mv work/drift.json work/live.json
  : > "$MOCK_LOG"
  run bash historical-start.sh
  [ "$status" -ne 0 ]
  run ! grep -q '^scale ' "$MOCK_LOG"
  grep -Fxq barrier "$MOCK_LOG"
  grep -Fxq reblock "$MOCK_LOG"
  grep -Fxq 'lease-retained true' "$MOCK_LOG"
}

@test "recovery recreates an owned completed NATS initializer after clearing stream storage" {
  printf '[{"name":"nats","replicas":1},{"name":"typesense","replicas":1},{"name":"graphql","replicas":1},{"name":"browse-maintenance","replicas":1},{"name":"search","replicas":1},{"name":"browse","replicas":1}]\n' \
    > work/prior-workloads.json
  cat > recovery-start.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
timeout=3
google_enabled=false
restore_mode=migration-recovery
restore_validate_startup_inventory() { echo legacy > "$work/startup-mode"; }
production_fail() { printf '%s\n' "$*" >&2; exit 1; }
kube() {
  printf '%s\n' "$*" >> "$MOCK_LOG"
  case "$*" in
    'get job nats-init --ignore-not-found -o json')
      jq -n --arg owner "${OWNER:-recipe-db}" \
        '{metadata:{labels:{"app.kubernetes.io/part-of":$owner}},status:{succeeded:1}}' ;;
    'get pods -l job-name=nats-init -o json') echo '{"items":[]}' ;;
    *restore-nats-init.yml) grep -q '^delete job nats-init ' "$MOCK_LOG" ;;
  esac
}
backup_projection_route() { :; }
backup_refresh_projections() { :; }
restore_start
EOF
  run bash recovery-start.sh
  [ "$status" -eq 0 ]
  local removed applied
  removed=$(awk '/^delete job nats-init / {print NR; exit}' "$MOCK_LOG")
  applied=$(awk '/^apply .*restore-nats-init.yml/ {print NR; exit}' "$MOCK_LOG")
  [ "$removed" -lt "$applied" ]
  : > "$MOCK_LOG"
  OWNER=foreign run bash recovery-start.sh
  [ "$status" -ne 0 ]
  [[ $output == *"unowned or active NATS initialization Job"* ]]
  run ! grep -Eq '^(delete|apply) ' "$MOCK_LOG"
}

@test "migration restore removes only stopped owned candidate-only deployments using UID preconditions" {
  sed -n '/^release_recovery_remove_candidate_only_deployments() {/,/^}/p' \
    "$BATS_TEST_DIRNAME/../production-k3d.sh" > candidate-cleanup.sh
  cat > work/backup-state.json << 'EOF'
{"priorWorkloads":[{"name":"graphql"}],
 "candidate":{"artifact":"candidate","workloads":[{"name":"candidate-only"},{"name":"graphql"}]}}
EOF
  jq -n '{items:[
    {metadata:{name:"graphql"}},
    {metadata:{name:"candidate-only",uid:"candidate-uid",resourceVersion:"12",
      labels:{"app.kubernetes.io/part-of":"recipe-db"}},
      spec:{replicas:0,template:{metadata:{annotations:{"recipe-db/release":"candidate"}}}},
      status:{replicas:0,readyReplicas:0}}
  ]}' > work/candidate-live.json
  cat > candidate-harness.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/candidate-cleanup.sh"
work="$FIXTURE_ROOT/work"
snapshot="$work"
namespace=fixture
timeout=3
production_fail() { printf '%s\n' "$*" >&2; exit 1; }
backup_wait_pods_gone() { printf 'pods-gone %s\n' "$1" >> "$MOCK_LOG"; }
kube() {
  printf '%s\n' "$*" >> "$MOCK_LOG"
  case "$*" in
    'get deployments -o json') cat "$work/candidate-live.json" ;;
    'delete --raw '*)
      jq -e '.preconditions == {uid:"candidate-uid",resourceVersion:"12"}' \
        "$work/recovery-cleanup-delete.json" > /dev/null ;;
  esac
}
release_recovery_remove_candidate_only_deployments "${1:-delete}"
EOF
  run bash candidate-harness.sh validate-only
  [ "$status" -eq 0 ]
  grep -Fxq 'pods-gone candidate-only' "$MOCK_LOG"
  run ! grep -q '^delete ' "$MOCK_LOG"
  : > "$MOCK_LOG"
  run bash candidate-harness.sh
  [ "$status" -eq 0 ]
  grep -Fxq 'pods-gone candidate-only' "$MOCK_LOG"
  grep -q '^delete --raw /apis/apps/v1/namespaces/fixture/deployments/candidate-only ' "$MOCK_LOG"
  cp work/candidate-live.json work/candidate-original.json
  for change in running owner release; do
    jq --arg change "$change" '
      if $change == "running" then .items[1].spec.replicas=1
      elif $change == "owner" then .items[1].metadata.labels["app.kubernetes.io/part-of"]="foreign"
      else .items[1].spec.template.metadata.annotations["recipe-db/release"]="other" end' \
      work/candidate-original.json > work/candidate-live.json
    : > "$MOCK_LOG"
    run bash candidate-harness.sh validate-only
    [ "$status" -ne 0 ]
    run ! grep -q '^delete ' "$MOCK_LOG"
  done
}

@test "grouped restore scales independent workloads before waiting and preserves dependency barriers" {
  jq -n '[
    {name:"nats",group:"foundation",replicas:2},
    {name:"typesense",group:"foundation",replicas:1},
    {name:"recipes",group:"backend",replicas:2},
    {name:"images",group:"backend",replicas:0},
    {name:"graphql",group:"gateway",replicas:2},
    {name:"mcp",group:"gateway",replicas:1,mode:"maintenance"},
    {name:"browse",group:"gateway",replicas:1},
    {name:"search",group:"projection",replicas:1},
    {name:"other-projection",group:"projection",replicas:1}
  ] | map(. + {release:"release"})' > work/test-inventory.json
  jq '[.[] | {name,replicas,release,mode}]' work/test-inventory.json > work/prior-workloads.json
  printf '%s\n' '{"name":"mcp","category":"frontend"}' \
    '{"name":"recipes","category":"api","backupRole":"authoritative-read-only"}' \
    '{"name":"images","category":"api","backupRole":"cleanup-participant"}' > work/projects.jsonl
  printf 'kind: Deployment\nmetadata: {name: fixture}\n' > work/rendered.yml
  cat > work/restore-stopped.yml << 'EOF'
kind: Deployment
metadata: {name: recipes}
spec:
  template:
    spec:
      initContainers:
        - name: storage-version-gate
          env: [{name: MODE, value: backup}]
      containers:
        - name: recipes
          env: [{name: MODE, value: backup}]
---
kind: Deployment
metadata: {name: images}
spec:
  template:
    spec:
      containers:
        - name: images
          env: [{name: MODE, value: backup}]
EOF
  cat > grouped-start.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
artifact=release
timeout=3
google_enabled=false
command=restore
restore_started=true
restore_barrier=true
restore_application_installed=true
restore_current_phase=rebuilding
restore_state="$work"
lock_holder=fixture
retain_lock=false
kube() {
  printf '%s\n' "$*" >> "$MOCK_LOG"
  case "$*" in
    'get deployments -o json')
      jq -cn --arg mode "${GRAPHQL_MODE:-backup}" --arg backend "${BACKEND_MODE:-backup}" \
        --arg helper "${HELPER_MODE:-backup}" '{items:[{
        metadata:{name:"graphql"},
        spec:{replicas:0,template:{spec:{containers:[{name:"graphql",env:[{name:"MODE",value:$mode}]}]}}},
        status:{replicas:0}
      },{
        metadata:{name:"recipes"},
        spec:{replicas:0,template:{spec:{containers:[{name:"recipes",env:[{name:"MODE",value:$backend}]}],
          initContainers:[{name:"storage-version-gate",env:[{name:"MODE",value:$helper}]}]}}},
        status:{replicas:0}
      },{
        metadata:{name:"images"},
        spec:{replicas:0,template:{spec:{containers:[{name:"images",env:[{name:"MODE",value:"backup"}]}]}}},
        status:{replicas:0}
      }]}' ;;
    *"${FAIL_COMMAND:-no-such-command}"*) return 1 ;;
  esac
}
backup_validate_workload_images() { :; }
lifecycle_inventory() {
  [[ ${FAIL_INVENTORY:-false} == false ]] || return 1
  cp "$work/test-inventory.json" "$work/startup-inventory.json"
  echo grouped > "$work/startup-mode"
}
backup_projection_route() { printf 'route %s\n' "$*" >> "$MOCK_LOG"; }
backup_refresh_projections() { printf 'refresh\n' >> "$MOCK_LOG"; }
restore_routes_apply() { echo barrier >> "$MOCK_LOG"; }
restore_apply_public_ingress_barrier() { echo barrier >> "$MOCK_LOG"; }
restore_reload_public_routes() { :; }
backup_reblock_graphql() { echo reblock >> "$MOCK_LOG"; }
recovery_stop_workers() { echo stop-workers >> "$MOCK_LOG"; }
restore_guard_stop() { :; }
restore_state_write() { :; }
cluster_operation_lock_update() { :; }
trap 'result=$?; restore_cleanup "$result"; echo "lease-retained $retain_lock" >> "$MOCK_LOG"' EXIT
restore_start
EOF
  run bash grouped-start.sh
  [ "$status" -eq 0 ]
  local foundation_scale foundation_wait backend_scale backend_wait gateway_scale gateway_wait init_wait refresh
  foundation_scale=$(grep -n '^scale deployment/typesense ' "$MOCK_LOG" | cut -d: -f1)
  foundation_wait=$(awk '/^rollout status deployment\/nats / {print NR; exit}' "$MOCK_LOG")
  backend_scale=$(grep -n '^scale deployment/images ' "$MOCK_LOG" | cut -d: -f1)
  backend_wait=$(grep -n '^rollout status deployment/recipes ' "$MOCK_LOG" | cut -d: -f1)
  gateway_scale=$(grep -n '^scale deployment/mcp ' "$MOCK_LOG" | cut -d: -f1)
  gateway_wait=$(grep -n '^rollout status deployment/graphql ' "$MOCK_LOG" | cut -d: -f1)
  init_wait=$(grep -n '^wait --for=condition=complete job/nats-init ' "$MOCK_LOG" | cut -d: -f1)
  refresh=$(grep -n '^refresh$' "$MOCK_LOG" | cut -d: -f1)
  [ "$foundation_scale" -lt "$foundation_wait" ]
  [ "$init_wait" -lt "$backend_scale" ]
  [ "$backend_scale" -lt "$backend_wait" ]
  [ "$gateway_scale" -lt "$gateway_wait" ]
  [ "$gateway_wait" -lt "$refresh" ]
  grep -Fxq 'scale deployment/nats --replicas=2' "$MOCK_LOG"
  grep -Fxq 'scale deployment/recipes --replicas=2' "$MOCK_LOG"
  grep -Fxq 'set env deployment/mcp MODE=maintenance --containers=mcp' "$MOCK_LOG"
  grep -Fxq 'scale deployment/images --replicas=0' "$MOCK_LOG"
  run ! grep -q '^rollout status deployment/images ' "$MOCK_LOG"
  run ! grep -q '^scale deployment/search ' "$MOCK_LOG"

  : > "$MOCK_LOG"
  FAIL_INVENTORY=true run bash grouped-start.sh
  [ "$status" -ne 0 ]
  run ! grep -q '^scale ' "$MOCK_LOG"

  : > "$MOCK_LOG"
  GRAPHQL_MODE=production run bash grouped-start.sh
  [ "$status" -ne 0 ]
  run ! grep -q '^scale ' "$MOCK_LOG"
  grep -Fxq 'lease-retained true' "$MOCK_LOG"

  for bad in BACKEND_MODE HELPER_MODE; do
    : > "$MOCK_LOG"
    run env "$bad=production" bash grouped-start.sh
    [ "$status" -ne 0 ]
    run ! grep -q '^scale ' "$MOCK_LOG"
    grep -Fxq barrier "$MOCK_LOG"
    grep -Fxq 'lease-retained true' "$MOCK_LOG"
  done

  : > "$MOCK_LOG"
  FAIL_COMMAND='rollout status deployment/graphql' run bash grouped-start.sh
  [ "$status" -ne 0 ]
  run ! grep -q '^refresh$' "$MOCK_LOG"
  grep -Fxq barrier "$MOCK_LOG"
  grep -Fxq reblock "$MOCK_LOG"
  grep -Fxq 'lease-retained true' "$MOCK_LOG"

  : > "$MOCK_LOG"
  FAIL_COMMAND='wait --for=condition=complete job/nats-init' run bash grouped-start.sh
  [ "$status" -ne 0 ]
  run ! grep -q '^scale deployment/recipes ' "$MOCK_LOG"
  grep -Fxq 'lease-retained true' "$MOCK_LOG"

  jq 'map(if .name == "graphql" then .group="projection" else . end)' \
    work/test-inventory.json > work/invalid-inventory.json
  mv work/invalid-inventory.json work/test-inventory.json
  : > "$MOCK_LOG"
  run bash grouped-start.sh
  [ "$status" -ne 0 ]
  run ! grep -q '^scale ' "$MOCK_LOG"
}

@test "grouped restore uses shared selector and projection refresh after the GraphQL barrier" {
  for function in lifecycle_inventory backup_projection_route backup_refresh_projections; do
    sed -n "/^$function() {/,/^}/p" "$BATS_TEST_DIRNAME/../production-k3d.sh"
  done > shared-lifecycle.sh
  jq -n '[
    {name:"nats",group:"foundation"},{name:"typesense",group:"foundation"},
    {name:"recipes",group:"backend"},{name:"images",group:"backend"},{name:"graphql",group:"gateway"},
    {name:"browse-maintenance",group:"gateway"},{name:"browse",group:"gateway"},
    {name:"search",group:"projection"},{name:"extra-projection",group:"projection"}
  ] | map({kind:"Deployment",metadata:{name:.name,labels:{"recipe-db.io/startup-group":.group}},
    spec:{replicas:1,template:{metadata:{annotations:{"recipe-db/release":"release"}},
      spec:{containers:[{name:.name,env:[{name:"MODE",value:"production"}]}]}}}})' > work/expected.json
  jq -r '.[] | "---\n" + @json' work/expected.json > work/rendered.yml
  jq '{items:map(.spec.replicas=0 | .status={replicas:0} |
    if .metadata.name == "graphql" or .metadata.name == "recipes" or .metadata.name == "images"
    then .spec.template.spec.containers[0].env[0].value="backup" else . end)}' \
    work/expected.json > work/live.json
  jq -r '.items[] | "---\n" + @json' work/live.json > work/restore-stopped.yml
  jq '[.[] | {name:.metadata.name,replicas:1,release:"release",mode:"production"}]' work/expected.json \
    > work/prior-workloads.json
  jq -c '.[] | select(.metadata.name == "recipes" or .metadata.name == "images" or .metadata.name == "graphql" or
    .metadata.name == "search" or .metadata.name == "extra-projection" or .metadata.name == "browse") |
    {name:.metadata.name,category:(if .metadata.name == "browse" then "frontend" else "api" end),
     startupGroup:.metadata.labels["recipe-db.io/startup-group"]} +
     (if .metadata.name == "browse" then {}
      elif .metadata.name == "recipes" then {backupRole:"authoritative-read-only"}
      elif .metadata.name == "images" then {backupRole:"cleanup-participant"}
      else {backupRole:"derived-stateless"} end)' \
    work/expected.json > work/projects.jsonl
  cat > grouped-shared.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
source "$FIXTURE_ROOT/shared-lifecycle.sh"
work="$FIXTURE_ROOT/work"
artifact=release
timeout=3
command=restore
google_enabled=false
kube() {
  printf '%s\n' "$*" >> "$MOCK_LOG"
  if [[ $* == 'get deployments -o json' ]]; then cat "$work/live.json"; fi
}
backup_validate_workload_images() { :; }
backup_set_backend_mode() { printf 'mode %s %s\n' "$1" "$2" >> "$MOCK_LOG"; }
cluster_operation_lock_update() { :; }
backup_state_write() { :; }
restore_start
EOF
  run bash grouped-shared.sh
  [ "$status" -eq 0 ]
  [ "$(cat work/startup-mode)" = grouped ]
  [ "$(grep -n '^rollout status deployment/graphql ' "$MOCK_LOG" | cut -d: -f1)" -lt \
    "$(grep -n '^mode search production$' "$MOCK_LOG" | cut -d: -f1)" ]
  [ "$(grep -n '^scale deployment/extra-projection ' "$MOCK_LOG" | cut -d: -f1)" -lt \
    "$(grep -n '^rollout status deployment/search ' "$MOCK_LOG" | cut -d: -f1)" ]
  run ! grep -q '^rollout restart deployment/extra-projection' "$MOCK_LOG"
}

@test "restore workload inventory preserves rendered and saved replica counts and rejects mismatched state" {
  cat > work/rendered.yml << 'EOF'
kind: Deployment
metadata: {name: nats}
spec:
  replicas: 2
  template:
    metadata:
      annotations: {recipe-db/release: release}
    spec:
      containers:
        - name: nats
          env: [{name: MODE, value: maintenance}]
---
kind: Deployment
metadata: {name: graphql}
spec:
  replicas: 3
  template:
    metadata:
      annotations: {recipe-db/release: release}
---
kind: Deployment
metadata: {name: recipes}
spec:
  replicas: 1
  template:
    metadata:
      annotations: {recipe-db/release: release}
EOF
  cat > workload-harness.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
artifact=release
restore_prepare_workloads "${1:-}"
EOF
  run bash workload-harness.sh
  [ "$status" -eq 0 ]
  jq -e 'map(.replicas) == [2,3,1]' work/prior-workloads.json
  jq -e 'map(.mode) == ["maintenance","production","production"]' work/prior-workloads.json
  jq '{priorWorkloads:map(if .name == "nats" then .replicas=4
    elif .name == "recipes" then .replicas=0 else .replicas=1 end)}' \
    work/prior-workloads.json > work/saved.json
  run bash workload-harness.sh work/saved.json
  [ "$status" -eq 0 ]
  jq -e 'map(.replicas) == [4,1,0]' work/prior-workloads.json
  jq '.priorWorkloads[0].release="other"' work/saved.json > work/bad-saved.json
  run bash workload-harness.sh work/bad-saved.json
  [ "$status" -ne 0 ]
  jq '.priorWorkloads |= .[0:1]' work/saved.json > work/bad-saved.json
  run bash workload-harness.sh work/bad-saved.json
  [ "$status" -ne 0 ]
}

@test "restore replica preflight preserves zero frontends but rejects unknown zero backend dependencies" {
  printf '%s\n' '{"name":"mcp","category":"frontend"}' \
    '{"name":"recipes","category":"api"}' '{"name":"search","category":"api"}' \
    '{"name":"browse","category":"frontend"}' > work/projects.jsonl
  printf '[{"name":"nats","replicas":1},{"name":"graphql","replicas":1},{"name":"recipes","replicas":1},{"name":"mcp","replicas":0},{"name":"search","replicas":1},{"name":"browse","replicas":0}]\n' \
    > work/prior-workloads.json
  cat > replica-support.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
restore_validate_replica_support
EOF
  run bash replica-support.sh
  [ "$status" -eq 0 ]
  for category in backend missing; do
    if [[ $category == missing ]]; then
      jq -c 'select(.name != "browse")' work/projects.jsonl > work/projects.next
    else
      jq -c 'if .name == "browse" then .category="backend" else . end' \
        work/projects.jsonl > work/projects.next
    fi
    cp work/projects.jsonl work/projects.original
    mv work/projects.next work/projects.jsonl
    run bash replica-support.sh
    [ "$status" -ne 0 ]
    [[ $output == *"deployment/browse"* ]]
    mv work/projects.original work/projects.jsonl
  done
  jq 'map(if .name == "recipes" or .name == "nats" or .name == "search" then .replicas=0 else . end)' \
    work/prior-workloads.json > work/unsupported.json
  mv work/unsupported.json work/prior-workloads.json
  run bash replica-support.sh
  [ "$status" -ne 0 ]
  [[ $output == *"zero-replica backend or infrastructure dependencies cannot be inferred safely"* ]]
  [[ $output == *"deployment/nats"* ]]
  [[ $output == *"deployment/recipes"* ]]
  [[ $output != *"deployment/mcp"* ]]
  [[ $output == *"deployment/search"* ]]
  [[ $output != *"deployment/browse"* ]]
  [[ $output == *"preserve storage and any existing barrier, Lease and recovery state"* ]]
  [[ $output == *"do not auto-start workloads or retry import"* ]]
  jq 'map(if .name == "recipes" then .replicas="invalid" else . end)' \
    work/prior-workloads.json > work/unsupported.json
  mv work/unsupported.json work/prior-workloads.json
  run bash replica-support.sh
  [ "$status" -ne 0 ]
  [[ $output == *"invalid replica counts"* ]]
}

@test "fresh restore stops before ownership or import for zero backend and infrastructure replicas" {
  local artifact=ghcr.io/dhhyi/recipe-db-releases@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  jq -n --arg artifact "$artifact" '{source:{artifact:$artifact,revision:"revision"}}' > package.json
  printf 'unchanged archive\n' > package.tar
  cat > fresh-zero.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
root=$FIXTURE_ROOT
work=$root/work
target=local
production_fail() { printf '%s\n' "$*" >&2; exit 1; }
pull_release() { revision=revision; release_root=$root; }
application_project_metadata_to_jsonl() {
  printf '%s\n' '{"name":"recipes","category":"backend","backupRole":"authoritative-read-only"}' \
    '{"name":"images","category":"api","backupRole":"cleanup-participant"}' > "$2"
}
python3() { cat "$root/package.json"; }
production_secrets() { :; }
render() {
  jq -n --arg artifact "$artifact" '
    ["recipes","images","nats"][] |
    {kind:"Deployment",metadata:{name:.},spec:{
      replicas:(if . == "images" then 1 else 0 end),
      template:{metadata:{annotations:{"recipe-db/release":$artifact}}}}}' \
    | jq -r '"---\n" + @json' > "$work/rendered.yml"
}
connect() { echo unexpected-connect >> "$MOCK_LOG"; return 1; }
cluster_operation_lock_acquire() { echo unexpected-lease >> "$MOCK_LOG"; return 1; }
restore_import() { echo unexpected-import >> "$MOCK_LOG"; return 1; }
restore_run "$root/package.json" "$root/package.tar" backup-20260101000000-1 \
  "$root/new-state" RESTORE-backup-20260101000000-1
EOF
  run bash fresh-zero.sh
  [ "$status" -ne 0 ]
  [[ $output == *"zero-replica backend or infrastructure dependencies cannot be inferred safely"* ]]
  [[ $output == *"deployment/recipes"* ]]
  [[ $output == *"deployment/nats"* ]]
  [[ $output != *"deployment/images"* ]]
  [ ! -e new-state ]
  [ ! -s "$MOCK_LOG" ]
  [ "$(cat package.tar)" = "unchanged archive" ]
}

@test "fresh and cutover restores preflight startup and stopped manifests before ownership" {
  local artifact=ghcr.io/dhhyi/recipe-db-releases@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  local candidate=ghcr.io/dhhyi/recipe-db-releases@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  jq -n --arg artifact "$artifact" '{source:{artifact:$artifact,revision:"revision"}}' > package.json
  printf 'unchanged archive\n' > package.tar
  sed -n '/^lifecycle_inventory() {/,/^}/p' "$BATS_TEST_DIRNAME/../production-k3d.sh" > selector.sh
  cat > fresh-preflight.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
source "$FIXTURE_ROOT/selector.sh"
root=$FIXTURE_ROOT
work=$root/work
target=local
google_enabled=false
production_fail() { printf '%s\n' "$*" >&2; exit 1; }
pull_release() { revision=revision; release_root=$root; release_artifact=$1; }
application_project_metadata_to_jsonl() {
  local scenario=$SCENARIO
  if [[ $scenario == source-valid-candidate-invalid ]]; then
    if [[ $release_artifact == "$CANDIDATE" ]]; then scenario=bad-group; else scenario=grouped; fi
  fi
  jq -cn --arg scenario "$scenario" '
    [{name:"recipes",category:"api",backupRole:"authoritative-read-only",startupGroup:"backend"},
     {name:"images",category:"api",backupRole:"cleanup-participant",startupGroup:"backend"},
     {name:"graphql",category:"api",backupRole:"derived-stateless",
      startupGroup:(if $scenario == "bad-group" then "projection" else "gateway" end)},
     {name:"search",category:"api",backupRole:"derived-stateless",startupGroup:"projection"},
     {name:"browse",category:"frontend",startupGroup:"gateway"}][] |
    if $scenario == "legacy" then del(.startupGroup) else . end' > "$2"
  jq -r --arg release "$release_artifact" \
    'select(.name == "graphql") | "\($release) \(.startupGroup // "legacy")"' "$2" \
    >> "$work/release-groups.log"
}
python3() { cat "$root/package.json"; }
production_secrets() { :; }
render() {
  local scenario=$SCENARIO
  if [[ $scenario == source-valid-candidate-invalid && $artifact == "$CANDIDATE" ]]; then
    scenario=bad-group
  fi
  jq -n --arg artifact "$artifact" --arg scenario "$scenario" '
    ["recipes","images","nats","typesense","graphql","search","browse"][] |
    . as $name |
    (if $name == "nats" or $name == "typesense" then "foundation"
     elif $name == "recipes" or $name == "images" then "backend"
     elif $name == "search" or ($name == "graphql" and $scenario == "bad-group") then "projection"
     else "gateway" end) as $group |
    {kind:"Deployment",metadata:({name:$name} +
      (if $scenario == "legacy" then {} else {labels:{"recipe-db.io/startup-group":$group}} end)),
     spec:{replicas:1,template:{metadata:{annotations:{"recipe-db/release":$artifact}},
       spec:{containers:[{name:$name,env:
         (if ($name == "recipes" and $scenario == "bad-stopped") or
             ($name == "search" and $scenario == "bad-derived")
          then [] else [{name:"MODE",value:"production"}] end)}]}}}}' \
    | jq -r '"---\n" + @json' > "$work/rendered.yml"
}
connect() { echo connect >> "$MOCK_LOG"; return 1; }
cluster_operation_lock_acquire() { echo lease >> "$MOCK_LOG"; return 1; }
restore_import() { echo import >> "$MOCK_LOG"; return 1; }
if [[ $SCENARIO == source-valid-candidate-invalid ]]; then
  artifact=$(jq -r .source.artifact "$root/package.json")
  pull_release "$artifact"
  application_project_metadata_to_jsonl "$release_root" "$work/projects.jsonl"
  render
  restore_prepare_workloads
  restore_build_stopped_manifest
  restore_validate_stopped_manifest
  restore_preflight_startup_inventory
  echo source-valid > "$work/release-groups.log"
fi
if [[ $RESTORE_KIND == cutover ]]; then
  restore_run "$root/package.json" "$root/package.tar" backup-20260101000000-1 \
    "$root/new-state" CUTOVER-RESTORE-backup-20260101000000-1 cutover "$CANDIDATE" "$root/new-snapshot"
else
  restore_run "$root/package.json" "$root/package.tar" backup-20260101000000-1 \
    "$root/new-state" RESTORE-backup-20260101000000-1
fi
EOF
  for kind in standalone cutover; do
    for scenario in bad-group bad-stopped bad-derived grouped legacy; do
      : > "$MOCK_LOG"
      RESTORE_KIND=$kind SCENARIO=$scenario CANDIDATE=$candidate run bash fresh-preflight.sh
      [ "$status" -ne 0 ]
      case $scenario in
        bad-group | bad-derived)
          [[ $output == *"startup inventory or modes cannot be validated before ownership or import"* ]]
          [ ! -s "$MOCK_LOG" ]
          ;;
        bad-stopped)
          [[ $output == *"stopped manifest cannot be validated before ownership or import"* ]]
          [ ! -s "$MOCK_LOG" ]
          ;;
        grouped | legacy)
          [ "$(cat "$MOCK_LOG")" = connect ]
          [ "$(cat work/startup-mode)" = "$scenario" ]
          ;;
      esac
      [ ! -e new-state ]
      [ ! -e new-snapshot ]
      [ "$(cat package.tar)" = "unchanged archive" ]
    done
  done
  : > "$MOCK_LOG"
  : > work/release-groups.log
  RESTORE_KIND=cutover SCENARIO=source-valid-candidate-invalid CANDIDATE=$candidate run bash fresh-preflight.sh
  [ "$status" -ne 0 ]
  [[ $output == *"startup inventory or modes cannot be validated before ownership or import"* ]]
  [ "$(cat work/release-groups.log)" = "$(printf 'source-valid\n%s gateway\n%s projection' "$artifact" "$candidate")" ]
  [ ! -s "$MOCK_LOG" ]
  [ ! -e new-state ]
  [ ! -e new-snapshot ]
  [ "$(cat package.tar)" = "unchanged archive" ]
}

@test "restore stopped manifest derives backup-mode participants from release metadata" {
  printf '%s\n' '{"name":"future","category":"backend","backupRole":"cleanup-participant"}' \
    '{"name":"independent","category":"api","backupRole":"derived-stateless"}' \
    '{"name":"primary","category":"api","backupRole":"authoritative-read-only"}' > work/projects.jsonl
  cat > work/rendered.yml << 'EOF'
kind: Deployment
metadata: {name: future}
spec:
  replicas: 2
  template:
    spec:
      initContainers:
        - name: storage-version-gate
          env: [{name: MODE, value: production}]
      containers:
        - name: future
          env: [{name: MODE, value: production}]
        - name: storage-version
          env: [{name: MODE, value: production}]
---
kind: Deployment
metadata: {name: independent}
spec:
  replicas: 1
  template:
    spec:
      containers:
        - name: independent
          env: [{name: MODE, value: production}]
---
kind: Deployment
metadata: {name: primary}
spec:
  replicas: 1
  template:
    spec:
      containers:
        - name: primary
          env: [{name: MODE, value: production}]
EOF
  cat > stopped-manifest.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
restore_build_stopped_manifest
EOF
  run bash stopped-manifest.sh
  [ "$status" -eq 0 ]
  yq -o=json -I=0 '.' work/restore-stopped.yml | jq -se '
    all(.[]; .spec.replicas == 0) and
    ([.[] | select(.metadata.name == "future") |
      (.spec.template.spec.containers[], .spec.template.spec.initContainers[]) |
      .env[] | select(.name == "MODE") | .value] == ["backup","backup","backup"]) and
    ([.[] | select(.metadata.name == "independent") |
      .spec.template.spec.containers[].env[] | select(.name == "MODE") | .value] == ["production"])
  '
  local before
  before=$(sha256sum work/restore-stopped.yml)
  for role in missing invalid; do
    jq -c --arg role "$role" 'if .name == "future" then
      if $role == "missing" then del(.backupRole) else .backupRole="unexpected" end
      else . end' work/projects.jsonl > work/bad-projects.jsonl
    cp work/projects.jsonl work/good-projects.jsonl
    cp work/bad-projects.jsonl work/projects.jsonl
    run bash stopped-manifest.sh
    [ "$status" -ne 0 ]
    [[ $output == *"missing or invalid backend backup roles"* ]]
    [ "$(sha256sum work/restore-stopped.yml)" = "$before" ]
    cp work/good-projects.jsonl work/projects.jsonl
  done
  for role in missing-primary missing-cleanup duplicate-primary; do
    jq -c --arg role "$role" '
      if .name == "primary" and $role == "missing-primary" then .backupRole="derived-stateless"
      elif .name == "future" and $role == "missing-cleanup" then .backupRole="derived-stateless"
      elif .name == "future" and $role == "duplicate-primary" then .backupRole="authoritative-read-only"
      else . end' work/projects.jsonl > work/bad-projects.jsonl
    cp work/projects.jsonl work/good-projects.jsonl
    cp work/bad-projects.jsonl work/projects.jsonl
    run bash stopped-manifest.sh
    [ "$status" -ne 0 ]
    [ "$(sha256sum work/restore-stopped.yml)" = "$before" ]
    cp work/good-projects.jsonl work/projects.jsonl
  done
}

@test "saved restore initializes startup inventory without requiring stopped backup-mode workloads" {
  printf 'kind: Deployment\nmetadata: {name: fixture}\n' > work/rendered.yml
  printf '%s\n' '{"name":"graphql","category":"api","backupRole":"derived-stateless"}' \
    '{"name":"recipes","category":"api","backupRole":"authoritative-read-only"}' \
    '{"name":"images","category":"api","backupRole":"cleanup-participant"}' > work/projects.jsonl
  cat > saved-selector.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
artifact=release
kube() {
  echo '{"items":[{"metadata":{"name":"graphql"},"spec":{"replicas":2,"template":{"spec":{"containers":[{"name":"graphql","env":[{"name":"MODE","value":"maintenance"}]}]}}},"status":{"replicas":2}}]}'
}
backup_validate_workload_images() { :; }
lifecycle_inventory() {
  echo grouped > "$work/startup-mode"
  echo '[{"name":"nats","group":"foundation","replicas":1},{"name":"graphql","group":"gateway","replicas":2},{"name":"search","group":"projection","replicas":1},{"name":"browse","group":"gateway","replicas":1}]' > "$work/startup-inventory.json"
}
restore_load_startup_inventory
EOF
  run bash saved-selector.sh
  [ "$status" -eq 0 ]
  [ "$(cat work/startup-mode)" = grouped ]
}

@test "zero-replica verifier frontends run temporarily and failures retain the restore barrier" {
  printf '[{"name":"recipes","replicas":1,"release":"release"},{"name":"search","replicas":1,"release":"release"},{"name":"browse","replicas":0,"release":"release","mode":"production"},{"name":"mcp","replicas":0,"release":"release","mode":"production"},{"name":"design","replicas":0,"release":"release","mode":"production"},{"name":"images-edit","replicas":0,"release":"release","mode":"production"},{"name":"recipes-edit","replicas":0,"release":"release","mode":"production"},{"name":"pwa","replicas":0,"release":"release","mode":"production"}]\n' \
    > work/prior-workloads.json
  printf '%s\n' '{"name":"browse","category":"frontend"}' \
    '{"name":"mcp","category":"frontend"}' '{"name":"design","category":"frontend"}' \
    '{"name":"images-edit","category":"frontend"}' '{"name":"recipes-edit","category":"frontend"}' \
    '{"name":"pwa","category":"frontend"}' '{"name":"recipes","category":"api"}' \
    '{"name":"search","category":"api"}' > work/projects.jsonl
  cat > projection-reads.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
timeout=3
command=restore
restore_started=true
restore_barrier=true
restore_application_installed=true
restore_current_phase=verifying-reads
restore_state="$work"
restore_verifier_dependencies_active=false
lock_holder=fixture
retain_lock=false
kube() {
  printf '%s\n' "$*" >> "$MOCK_LOG"
  case "$*" in
    'get deployments -o json')
      jq -n --slurpfile prior "$work/prior-workloads.json" '{items:[
        $prior[0][] | select(.replicas == 0) | . as $saved |
        {metadata:{name:$saved.name},
          spec:{replicas:1,template:{metadata:{annotations:{"recipe-db/release":$saved.release}},
            spec:{containers:[{name:$saved.name,env:[{name:"MODE",value:$saved.mode}]}]}}},
          status:{readyReplicas:1}}
      ]}' ;;
    'rollout status deployment/'*) [[ ${FAIL_WAIT:-false} == false ]] ;;
  esac
}
backup_validate_workload_images() { :; }
backup_verify_recovered_workloads() {
  [[ $1 == '["recipes","search"]' && $2 == maintenance ]]
  echo verified-others >> "$MOCK_LOG"
}
backup_stop() {
  [[ $1 == '["browse","mcp","design","images-edit","recipes-edit","pwa"]' ]]
  echo stopped-temporary >> "$MOCK_LOG"
  [[ ${FAIL_STOP:-false} == false ]]
}
restore_routes_apply() { echo barrier >> "$MOCK_LOG"; }
restore_apply_public_ingress_barrier() { echo barrier >> "$MOCK_LOG"; }
restore_reload_public_routes() { :; }
restore_reblock_graphql_maintenance() { echo reblock >> "$MOCK_LOG"; }
recovery_stop_workers() { echo stop-workers >> "$MOCK_LOG"; }
restore_guard_stop() { :; }
restore_state_write() { :; }
cluster_operation_lock_update() { :; }
trap 'result=$?; restore_cleanup "$result"; echo "lease-retained $retain_lock" >> "$MOCK_LOG"' EXIT
restore_verifier_dependencies_start
restore_verifier_dependencies_verify
echo read-check >> "$MOCK_LOG"
restore_verifier_dependencies_stop
EOF
  run bash projection-reads.sh
  [ "$status" -eq 0 ]
  grep -Fxq 'scale deployment/browse --replicas=1' "$MOCK_LOG"
  grep -Fxq 'scale deployment/mcp --replicas=1' "$MOCK_LOG"
  grep -Fxq 'scale deployment/design --replicas=1' "$MOCK_LOG"
  grep -Fxq 'scale deployment/images-edit --replicas=1' "$MOCK_LOG"
  grep -Fxq 'scale deployment/recipes-edit --replicas=1' "$MOCK_LOG"
  grep -Fxq 'scale deployment/pwa --replicas=1' "$MOCK_LOG"
  run ! grep -q '^scale deployment/search ' "$MOCK_LOG"
  [ "$(grep -n '^read-check$' "$MOCK_LOG" | cut -d: -f1)" -lt \
    "$(grep -n '^stopped-temporary$' "$MOCK_LOG" | cut -d: -f1)" ]
  : > "$MOCK_LOG"
  FAIL_WAIT=true run bash projection-reads.sh
  [ "$status" -ne 0 ]
  grep -Fxq stopped-temporary "$MOCK_LOG"
  grep -Fxq barrier "$MOCK_LOG"
  grep -Fxq 'lease-retained true' "$MOCK_LOG"
  : > "$MOCK_LOG"
  FAIL_STOP=true run bash projection-reads.sh
  [ "$status" -ne 0 ]
  grep -Fxq stop-workers "$MOCK_LOG"
  grep -Fxq 'lease-retained true' "$MOCK_LOG"
  : > "$MOCK_LOG"
  printf '%s\n' '{"name":"browse","category":"backend"}' > work/projects.jsonl
  run bash projection-reads.sh
  [ "$status" -ne 0 ]
  [[ $output == *"deployment/browse"* ]]
  run ! grep -q '^scale deployment/browse --replicas=1' "$MOCK_LOG"
  grep -Fxq barrier "$MOCK_LOG"
  grep -Fxq 'lease-retained true' "$MOCK_LOG"
}

@test "restore fails rather than silently skipping members when group selection fails" {
  printf 'not json\n' > work/startup-inventory.json
  cat > selection-failure.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
timeout=3
kube() { printf '%s\n' "$*" >> "$MOCK_LOG"; }
"$1" backend
EOF
  for selector in restore_scale_group restore_wait_group; do
    run bash selection-failure.sh "$selector"
    [ "$status" -ne 0 ]
    [ ! -s "$MOCK_LOG" ]
  done
}

@test "restore transitions all backup-mode backends before waiting for readiness" {
  cat > modes.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
timeout=3
kube() {
  printf '%s\n' "$*" >> "$MOCK_LOG"
  if [[ $* == 'get deployments -o json' ]]; then
    echo '{"items":[{"metadata":{"name":"recipes"},"spec":{"template":{"spec":{"containers":[{"name":"recipes","env":[{"name":"MODE","value":"backup"}]}]}}}},{"metadata":{"name":"images"},"spec":{"template":{"spec":{"containers":[{"name":"images","env":[{"name":"MODE","value":"backup"}]}]}}}},{"metadata":{"name":"mcp"},"spec":{"template":{"spec":{"containers":[{"name":"mcp","env":[{"name":"MODE","value":"backup"}]}]}}}}]}'
  fi
}
backup_set_backend_mode() { printf 'mode %s %s\n' "$1" "$2" >> "$MOCK_LOG"; }
restore_start_production_backends
EOF
  printf '[{"name":"recipes","replicas":2},{"name":"images","replicas":1},{"name":"mcp","replicas":1}]\n' > work/prior-workloads.json
  printf '%s\n' '{"name":"recipes","category":"api"}' '{"name":"images","category":"backend"}' \
    '{"name":"mcp","category":"frontend"}' > work/projects.jsonl
  run bash modes.sh
  [ "$status" -eq 0 ]
  [ "$(grep -n '^mode images ' "$MOCK_LOG" | cut -d: -f1)" -lt \
    "$(grep -n '^rollout status deployment/recipes ' "$MOCK_LOG" | cut -d: -f1)" ]
  run ! grep -q '^mode mcp ' "$MOCK_LOG"
  run ! grep -q '^rollout status deployment/mcp ' "$MOCK_LOG"
}

@test "recovery uses source-bound retained credentials and refuses changed operator secrets" {
  mkdir -m 700 state
  printf '{"backupId":"backup-1","source":{"artifact":"previous"}}\n' > state/backup-state.json
  printf 'original-account-config' > work/auth-accounts.json
  jq -n --arg auth "$(base64 -w0 work/auth-accounts.json)" \
    --arg graphql "$(printf '%043d' 0 | tr 0 a | base64 -w0)" \
    --arg typesense "$(printf '%064d' 0 | tr 0 a | base64 -w0)" \
    '{backupId:"backup-1",source:{artifact:"previous"},data:{"auth-accounts.json":$auth,
      "graphql-ingress-secret":$graphql,"typesense-api-key":$typesense}}' \
    > state.previous-runtime-secret.json
  chmod 600 state.previous-runtime-secret.json
  cat > credentials.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
snapshot="$FIXTURE_ROOT/state"
command=release-migration-recover
operator_secret_keys=(auth-accounts.json)
production_fail() { printf '%s\n' "$*" >&2; exit 1; }
kube() { printf 'unexpected current-secret read\n' >&2; exit 1; }
restore_validate_migration_secrets
EOF
  run bash credentials.sh
  [ "$status" -eq 0 ]
  [ "$(cat work/graphql-ingress-secret)" = "$(printf '%043d' 0 | tr 0 a)" ]
  printf 'candidate-account-config' > work/auth-accounts.json
  run bash credentials.sh
  [ "$status" -ne 0 ]
  [[ $output == *"credentials do not match the previous-release configuration"* ]]
  [[ $output != *candidate-account-config* && $output != *original-account-config* ]]
  jq '.backupId="another-backup"' state.previous-runtime-secret.json > changed-credentials.json
  cat changed-credentials.json > state.previous-runtime-secret.json
  run bash credentials.sh
  [ "$status" -ne 0 ]
  [[ $output == *"do not belong to this backup"* ]]
  rm state.previous-runtime-secret.json
  run bash credentials.sh
  [ "$status" -ne 0 ]
  [[ $output == *"securely retained previous-release runtime credentials"* ]]
}

@test "recovery guard loss terminates a live client before its completion check" {
  printf '{"infrastructure":{"maintenance":"fixture-image"},"volumes":{"recipes":"1Gi"}}\n' > work/config.json
  printf '[{"name":"graphql"},{"name":"recipes"}]\n' > work/prior-workloads.json
  cat > live-client.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
namespace=fixture
backup_id=backup-1-1
timeout=10
production_fail() { printf '%s\n' "$*" >&2; exit 1; }
trap 'printf "client-stopped\n" >> "$MOCK_LOG"; exit 143' TERM
kube() {
  case "$*" in
    "get rolebinding/"* | "get job "*"--ignore-not-found"*) ;;
    "get job "*"-o json") echo '{"metadata":{"uid":"guard-job-uid"},"status":{"active":1}}' ;;
    "get configmap "*)
      if [[ -f $MOCK_LOG.expired ]]; then
        echo '{"data":{"ready":"true","expired":"true"}}'
      else
        echo '{"data":{"ready":"true","expired":"false","observedPulse":"initial"}}'
      fi ;;
    "patch configmap "*) touch "$MOCK_LOG.expired" ;;
    "apply -f "*) ;;
    *) return 1 ;;
  esac
}
restore_guard_start
printf 'client-active\n' >> "$MOCK_LOG"
while :; do sleep 1; done
EOF
  run bash live-client.sh
  [ "$status" -eq 143 ]
  [ "$(cat "$MOCK_LOG")" = $'client-active\nclient-stopped' ]
  grep -q 'guard or heartbeat lost; terminating' work/restore-guard-heartbeat.log
}

@test "recovery guard never starts before both namespaces accept its prerequisites" {
  printf '{"infrastructure":{"maintenance":"fixture-image"},"volumes":{}}\n' > work/config.json
  printf '[]\n' > work/prior-workloads.json
  printf '{}\n' > work/restore-barrier-routes.json
  cat > install-guard.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work=$FIXTURE_ROOT/work
namespace=fixture backup_id=backup-1 timeout=2
restore_operation_lease_uid=lease-1
production_fail() { exit 1; }
kube() {
  local ns=$namespace file
  if [[ $1 == --namespace ]]; then ns=$2; shift 2; fi
  case "$1 $2" in
    'get rolebinding/'* | 'get job') return 0 ;;
    'apply -f')
      file=$3
      jq -e --arg ns "$ns" '
        if .kind == "List" then all(.items[]; .metadata.namespace == $ns)
        else .metadata.namespace == $ns end' "$file" >/dev/null || return 1
      printf '%s:%s\n' "$ns" "${file##*/}" >> "$MOCK_LOG"
      [[ $ns != "$REJECT_NAMESPACE" ]] || return 1
      if [[ ${file##*/} == restore-guard-job.json ]]; then return 42; fi
      ;;
    *) return 1 ;;
  esac
}
restore_guard_start
EOF
  run env REJECT_NAMESPACE=kube-system bash install-guard.sh
  [ "$status" -ne 0 ]
  [ "$(cat "$MOCK_LOG")" = 'kube-system:restore-guard-system.json' ]
  : > "$MOCK_LOG"
  run env REJECT_NAMESPACE=fixture bash install-guard.sh
  [ "$status" -ne 0 ]
  [ "$(cat "$MOCK_LOG")" = $'kube-system:restore-guard-system.json\nfixture:restore-guard-prerequisites.json' ]
  : > "$MOCK_LOG"
  run env REJECT_NAMESPACE=none bash install-guard.sh
  [ "$status" -ne 0 ]
  [ "$(cat "$MOCK_LOG")" = $'kube-system:restore-guard-system.json\nfixture:restore-guard-prerequisites.json\nfixture:restore-guard-job.json' ]
}

@test "active recovery guard recloses a drifted public Service before restarting Traefik" {
  printf '{"infrastructure":{"maintenance":"fixture-image"},"volumes":{}}\n' > work/config.json
  printf '[]\n' > work/prior-workloads.json
  printf '{}\n' > work/restore-barrier-routes.json
  cat > active-barrier.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
namespace=fixture backup_id=backup-1
restore_operation_lease_uid=lease-1
restore_guard_manifest
jq -e '.items[] | select(.kind == "Role" and .metadata.namespace == "kube-system") |
  any(.rules[]; .resources == ["services"] and
    .resourceNames == ["recipe-db-internal","traefik"] and (.verbs | index("get")) != null)' \
  "$work/restore-guard.json" > /dev/null
sed "s|/var/run/secrets/kubernetes.io/serviceaccount/token|$work/token|" \
  "$work/restore-guard.sh" > "$work/guard-test.sh"
export KUBERNETES_SERVICE_HOST=fixture KUBERNETES_SERVICE_PORT=443
export NAMESPACE=fixture GUARD=recovery-guard-backup-1 HOLDER=backup-1
export OPERATION_UID=lease-1 BARRIER_ROUTES='{}'
export WORKLOADS= HELPERS=
printf 'LoadBalancer\n' > "$MOCK_LOG.service-type"
curl() {
  local url="${*: -1}"
  if [[ $* == *"-X PATCH"* ]]; then
    case "$url" in
      */services/traefik)
        printf 'ClusterIP\n' > "$MOCK_LOG.service-type"
        printf 'service-reclosed\n' >> "$MOCK_LOG" ;;
      */deployments/traefik)
        printf 'traefik-restarted\n' >> "$MOCK_LOG" ;;
      */configmaps/recovery-guard-backup-1) ;;
      *) return 1 ;;
    esac
    printf '200'
    return 0
  fi
  case "$url" in
    */configmaps/recovery-guard-backup-1)
      printf '{"data":{"pulse":"initial"}}' ;;
    */services/traefik)
      printf '{"spec":{"type":"%s","externalIPs":[]},"status":{"loadBalancer":{"ingress":[]}}}' \
        "$(cat "$MOCK_LOG.service-type")" ;;
    *) return 1 ;;
  esac
}
sleep() { exit 0; }
source "$work/guard-test.sh"
EOF
  printf 'fixture-token' > work/token
  run bash active-barrier.sh
  [ "$status" -eq 0 ]
  [[ $output != *"Recovery command heartbeat lost"* ]]
  [ "$(cat "$MOCK_LOG")" = $'service-reclosed\ntraefik-restarted' ]
}

@test "guard rereads a rotating token and acknowledges only the client pulse" {
  printf '{"infrastructure":{"maintenance":"fixture-image"},"volumes":{}}\n' > work/config.json
  printf '[]\n' > work/prior-workloads.json
  cat > extract-guard.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
namespace=fixture
backup_id=backup-1
timeout=1
production_fail() { exit 1; }
kube() { [[ $* != "apply -f "* ]]; }
restore_guard_start
EOF
  run bash extract-guard.sh
  [ "$status" -ne 0 ]
  printf 'first-token' > work/token
  sed "s|/var/run/secrets/kubernetes.io/serviceaccount/token|$FIXTURE_ROOT/work/token|" \
    work/restore-guard.sh > work/guard-test.sh
  cat > token-harness.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
export KUBERNETES_SERVICE_HOST=fixture KUBERNETES_SERVICE_PORT=443 NAMESPACE=fixture GUARD=fixture
curl() {
  printf '%s\n' "$*" >> "$MOCK_LOG"
  printf '{"data":{"pulse":"initial","observedPulse":"different"}}\n'
}
sleep() {
  if [[ $(cat "$FIXTURE_ROOT/work/token") == first-token ]]; then
    printf 'rotated-token' > "$FIXTURE_ROOT/work/token"
  else
    exit 0
  fi
}
source "$FIXTURE_ROOT/work/guard-test.sh"
EOF
  run bash token-harness.sh
  [ "$status" -eq 0 ]
  grep -q 'Authorization: Bearer first-token' "$MOCK_LOG"
  grep -q 'Authorization: Bearer rotated-token' "$MOCK_LOG"
  grep -q '"observedPulse":"initial"' "$MOCK_LOG"
  run ! grep -q '"observedPulse":"different"' "$MOCK_LOG"
}

@test "expired guard accepts API defaults but refuses altered runtime identity" {
  printf '{"infrastructure":{"maintenance":"fixture-image"},"volumes":{}}\n' > work/config.json
  printf '[]\n' > work/prior-workloads.json
  cat > work/restore-barrier-routes.json << 'EOF'
{
  "http": {
    "routers": {
      "graphql": {"entrypoints": ["web"], "service": "graphql"},
      "restore-internal-images": {"entrypoints": ["rest-internal"]}
    },
    "middlewares": {
      "graphql-ingress": {
        "headers": {"customRequestHeaders": {"X-Internal-Ingress-Token": "fixture-token"}}
      }
    },
    "services": {
      "graphql": {
        "loadBalancer": {
          "servers": [{"url": "http://graphql.recipe-db.svc.cluster.local:4000"}]
        }
      }
    }
  }
}
EOF
  cat > validate-expired.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work=$FIXTURE_ROOT/work
namespace=fixture backup_id=backup-1
production_fail() { printf '%s\n' "$*" >&2; exit 1; }
restore_guard_manifest
jq '.items[] | select(.kind=="Job") | .metadata += {uid:"guard-uid",resourceVersion:"1"}
    | .status.active=1
    | .spec.template.spec.containers[].env[] |=
        (if .value=="" then del(.value) else . end)' "$work/restore-guard.json" > job.json
jq '.items[] | select(.kind=="ConfigMap") | .data={ready:"true",expired:"true"}
    | .metadata += {uid:"configmap-uid",resourceVersion:"1"}' \
  "$work/restore-guard.json" > configmap.json
jq '{items:[{kind:"Pod",apiVersion:"v1",metadata:(.spec.template.metadata +
    {uid:"pod-uid",namespace:.metadata.namespace,ownerReferences:[
      {apiVersion:"batch/v1",kind:"Job",name:.metadata.name,uid:.metadata.uid,controller:true}]}),
    spec:(.spec.template.spec | .containers[0].resources.requests.cpu="20m")}]}' \
    job.json > pods.json
jq "$JOB_CHANGE" job.json > actual-job.json
jq "$POD_CHANGE" pods.json > actual-pods.json
kube() {
  local resource_namespace=$namespace
  if [[ $1 == --namespace ]]; then resource_namespace=$2; shift 2; fi
  case "$1 $2" in
    "get job"*) cat actual-job.json ;;
    "get configmap"*) cat configmap.json ;;
    "get service") echo '{"spec":{"type":"ClusterIP"}}' ;;
    "get secret"*)
      if [[ $3 == recipe-db-routes ]]; then
        jq -n --rawfile routes "$work/restore-barrier-routes.json" \
          '{metadata:{labels:{"app.kubernetes.io/part-of":"recipe-db"}},
            data:{"routes.yml":($routes|@base64)}}'
      else
        resource_kind=Secret
        resource_name=$3
        jq -e --arg kind "$resource_kind" --arg name "$resource_name" \
          --arg ns "$resource_namespace" '
          .items[] | select(.kind == $kind and .metadata.name == $name
            and .metadata.namespace == $ns)
          | .metadata += {uid:(.kind | ascii_downcase + "-uid"),resourceVersion:"1"}
          | .data={routes:(.stringData.routes | @base64)} | del(.stringData)' \
          "$work/restore-guard.json" | jq "${RESOURCE_CHANGE:-.}"
      fi ;;
    "get deployments"*) echo '{"items":[]}' ;;
    "get pods"*) cat actual-pods.json ;;
    "get serviceaccount"* | "get role"* | "get rolebinding"*)
      local resource_kind resource_name
      case "$2" in
        serviceaccount) resource_kind=ServiceAccount ;;
        role) resource_kind=Role ;;
        rolebinding) resource_kind=RoleBinding ;;
      esac
      resource_name=$3
      jq -e --arg kind "$resource_kind" --arg name "$resource_name" \
        --arg ns "$resource_namespace" '
        .items[] | select(.kind == $kind and .metadata.name == $name
          and .metadata.namespace == $ns)
        | .metadata += {uid:(.kind | ascii_downcase + "-uid"),resourceVersion:"1"}
        | if .kind == "Secret" then
            .data={routes:(.stringData.routes | @base64)} | del(.stringData)
          else . end' "$work/restore-guard.json" | jq "${RESOURCE_CHANGE:-.}" ;;
    *) return 1 ;;
  esac
}
restore_guard_validate_expired
[[ $restore_expired_guard_uid == guard-uid ]]
EOF
  run env JOB_CHANGE=. POD_CHANGE=. bash validate-expired.sh
  [ "$status" -eq 0 ]
  run env JOB_CHANGE='.spec.template.spec.containers[0].image="other"' POD_CHANGE=. \
    bash validate-expired.sh
  [ "$status" -ne 0 ]
  [[ $output == *"guard identity or specification has drifted"* ]]
  run env JOB_CHANGE=. POD_CHANGE='.items[0].spec.containers[0].env[0].value="other"' \
    bash validate-expired.sh
  [ "$status" -ne 0 ]
  [[ $output == *"guard Pods have drifted"* ]]
  run env JOB_CHANGE=. POD_CHANGE=. \
    RESOURCE_CHANGE='.metadata.labels["recipe-db/restore-holder"]="foreign"' \
    bash validate-expired.sh
  [ "$status" -ne 0 ]
  [[ $output == *"companion resource serviceaccount/recovery-guard-backup-1 in fixture has drifted"* ]]
}

@test "guard manifest preserves legacy pending restore state without saved inventory" {
  printf '{"infrastructure":{"maintenance":"fixture-image"},"volumes":{}}\n' > work/config.json
  printf '[]\n' > work/prior-workloads.json
  mkdir state
  printf '{"status":"awaiting-signoff","phase":"pending-signoff"}\n' > state/restore-state.json
  local before
  before=$(sha256sum state/restore-state.json | cut -d ' ' -f 1)
  cat > legacy-guard.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work=$FIXTURE_ROOT/work
namespace=fixture backup_id=backup-1
restore_state=$FIXTURE_ROOT/state
restore_guard_manifest
jq -e 'has("restoreGuardInventory") | not' "$restore_state/restore-state.json"
EOF
  run bash legacy-guard.sh
  [ "$status" -eq 0 ]
  [ "$(sha256sum state/restore-state.json | cut -d ' ' -f 1)" = "$before" ]
}

@test "active but unresponsive guard terminates the live client" {
  printf '{"infrastructure":{"maintenance":"fixture-image"},"volumes":{}}\n' > work/config.json
  printf '[]\n' > work/prior-workloads.json
  cat > stalled-guard.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
namespace=fixture
backup_id=backup-1
timeout=3
trap 'exit 143' TERM
production_fail() { exit 1; }
kube() {
  case "$*" in
    "get rolebinding/"* | "get job "*"--ignore-not-found"* | "apply -f "* | "patch configmap "*) ;;
    "get job "*) echo '{"metadata":{"uid":"guard-job-uid"},"status":{"active":1}}' ;;
    "get configmap "*) echo '{"data":{"ready":"true","expired":"false","observedPulse":"initial"}}' ;;
    *) return 1 ;;
  esac
}
restore_guard_start
while :; do sleep 1; done
EOF
  local started=$SECONDS
  run timeout 30 bash stalled-guard.sh
  [ "$status" -eq 143 ]
  [ "$((SECONDS - started))" -ge 20 ]
  grep -q 'guard stopped acknowledging pulses' work/restore-guard-heartbeat.log
}

@test "independent guard removes completed owned NATS workers and refuses unowned Jobs" {
  printf '{"infrastructure":{"maintenance":"fixture-image"},"volumes":{}}\n' > work/config.json
  printf '[]\n' > work/prior-workloads.json
  cat > guard-harness.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
namespace=fixture backup_id=backup-1
restore_guard_manifest
sed -e "s|/var/run/secrets/kubernetes.io/serviceaccount/token|$work/token|" \
  -e "s|/tmp/workers.json|$work/workers.json|g" "$work/restore-guard.sh" > "$work/guard-test.sh"
export KUBERNETES_SERVICE_HOST=fixture KUBERNETES_SERVICE_PORT=443
export NAMESPACE=fixture GUARD=fixture HOLDER=backup-1 WORKLOADS='' HELPERS=''
curl() {
  local url="${*: -1}" data= argument
  printf '%s\n' "$*" >> "$MOCK_LOG"
  while (($#)); do
    argument=$1
    shift
    if [[ $argument == --data ]]; then data=$1; shift; fi
  done
  case "$url" in
    */jobs/nats-init)
      if ! jq --argjson operations "$data" '
        def pointer($path): $path | split("/")[1:] | map(gsub("~1";"/") | gsub("~0";"~"));
        reduce $operations[] as $operation (.;
          if $operation.op == "test" then
            if getpath(pointer($operation.path)) == $operation.value then .
            else error("ownership test failed") end
          elif $operation.op == "add" then setpath(pointer($operation.path); $operation.value)
          else error("unsupported patch") end)
      ' "$FIXTURE_ROOT/work/nats-job.json" > "$FIXTURE_ROOT/work/nats-job.updated"; then
        printf '422'
        return 22
      fi
      mv "$FIXTURE_ROOT/work/nats-job.updated" "$FIXTURE_ROOT/work/nats-job.json"
      printf '200'
      ;;
    *'pods?labelSelector=job-name%3Dnats-init')
      if [[ -f $FIXTURE_ROOT/work/nats-gone ]]; then
        printf '{"kind":"PodList","items":[]}\n'
      else
        printf '{"kind":"PodList","items":[{"metadata":{"name":"nats-init-worker"},"status":{"phase":"Succeeded","containerStatuses":[]}}]}\n'
      fi
      ;;
    *'pods?labelSelector='*) printf '{"kind":"PodList","items":[]}\n' ;;
    *) printf '{"data":{}}\n' ;;
  esac
}
sleep() {
  local count
  count=$(cat "$FIXTURE_ROOT/work/loops")
  printf '%s\n' "$((count + 1))" > "$FIXTURE_ROOT/work/loops"
  if jq -e '.spec.suspend == true and .spec.ttlSecondsAfterFinished == 0' \
    "$FIXTURE_ROOT/work/nats-job.json" > /dev/null; then
    printf 'TTL controller deleted owned Job and worker\n' >> "$MOCK_LOG"
    touch "$FIXTURE_ROOT/work/nats-gone"
  fi
  ((count < 1)) || exit 0
}
source "$work/guard-test.sh"
EOF
  printf 'fixture-token' > work/token
  for ownership in recipe-db unrelated; do
    : > "$MOCK_LOG"
    printf '0\n' > work/loops
    rm -f work/nats-gone
    jq -n --arg owner "$ownership" '{metadata:{uid:"nats-job-uid",
      labels:{"app.kubernetes.io/part-of":$owner}},spec:{}}' > work/nats-job.json
    run bash guard-harness.sh
    [ "$status" -eq 0 ]
    [[ $output == *"Recovery worker shutdown incomplete"* ]]
    if [[ $ownership == recipe-db ]]; then
      [[ $output == *"Worker termination verified"* ]]
      [ -f work/nats-gone ]
      jq -e '.metadata.uid == "nats-job-uid"' work/nats-job.json > /dev/null
    else
      [[ $output != *"Worker termination verified"* ]]
      [ ! -f work/nats-gone ]
      jq -e '.spec == {}' work/nats-job.json > /dev/null
    fi
    grep -q 'Content-Type: application/json-patch+json' "$MOCK_LOG"
    run ! grep -q 'DELETE' "$MOCK_LOG"
  done
}

@test "initial and interrupted recovery preflight requires stopped proof except explicit backup GraphQL" {
  printf '{"volumes":{"prometheus":"2Gi","grafana":"256Mi"}}\n' > work/config.json
  printf '{"items":[]}\n' > work/monitoring-pvcs.json
  printf '[{"name":"graphql","replicas":1}]\n' > work/prior-workloads.json
  : > work/backup-pvcs.jsonl
  cat > preflight-harness.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
namespace=fixture backup_id=backup-1 target=local storage_class=local-path
production_fail() { printf '%s\n' "$*" >&2; exit 1; }
kube() {
  printf '%s\n' "$*" >> "$MOCK_LOG"
  case "$*" in
    "get namespace "*) printf '{"metadata":{"labels":{"app.kubernetes.io/part-of":"recipe-db"}}}\n' ;;
    "get deployments,statefulsets,"*) cat "$work/preflight-chain.json" ;;
    "get pvc "*) cat "$work/monitoring-pvcs.json" ;;
    "get pods "*) printf '{"items":[]}\n' ;;
    *) return 1 ;;
  esac
}
restore_migration_target
touch "$work/preflight-passed"
EOF
  jq -n '{apiVersion:"apps/v1",kind:"Deployment",
    metadata:{namespace:"fixture",name:"graphql",uid:"deployment-uid",
      labels:{"app.kubernetes.io/part-of":"recipe-db","app.kubernetes.io/name":"graphql"}},
    spec:{replicas:1,selector:{matchLabels:{"app.kubernetes.io/name":"graphql"}},
      template:{metadata:{labels:{"app.kubernetes.io/part-of":"recipe-db","app.kubernetes.io/name":"graphql"},
        annotations:{"recipe-db/release":("ghcr.io/dhhyi/recipe-db-releases@sha256:"+("a"*64))}},
        spec:{initContainers:[{name:"wait-for-nats",image:("nginx@sha256:"+("c"*64)),
          command:["sh","-ec","exit 0"]}],
          containers:[{name:"graphql",image:("ghcr.io/dhhyi/recipe-db-graphql@sha256:"+("a"*64)),
          env:[{name:"MODE",value:"backup"}],
          volumeMounts:[{name:"runtime",mountPath:"/run/secrets",readOnly:true}]}],
          volumes:[{name:"runtime",secret:{secretName:"recipe-db-runtime"}}]}}}}' \
    > work/restore-expected-graphql.json
  jq '
    def owner($kind; $parent): [{
      apiVersion:"apps/v1",kind:$kind,name:$parent.metadata.name,uid:$parent.metadata.uid,
      controller:true,blockOwnerDeletion:true}];
    .status={replicas:1,readyReplicas:1}
    | .spec.template.metadata.annotations["recipe-db/secrets-checksum"]="observed-checksum"
    | . as $deployment |
    {apiVersion:"apps/v1",kind:"ReplicaSet",
      metadata:{name:"graphql-set",namespace:"fixture",uid:"replicaset-uid",
        labels:$deployment.metadata.labels,ownerReferences:owner("Deployment";$deployment)},
      spec:{replicas:1,selector:$deployment.spec.selector,template:$deployment.spec.template},
      status:{replicas:1,readyReplicas:1}}
    | .spec.template.metadata.labels["pod-template-hash"]="fixture-hash"
    | .spec.selector.matchLabels["pod-template-hash"]="fixture-hash"
    | . as $set |
    {apiVersion:"v1",kind:"Pod",
      metadata:{name:"graphql-set-pod",generateName:"graphql-set-",namespace:"fixture",uid:"pod-uid",
        labels:$set.spec.template.metadata.labels,annotations:$set.spec.template.metadata.annotations,
        ownerReferences:owner("ReplicaSet";$set)},
      spec:$set.spec.template.spec,
      status:{phase:"Running",containerStatuses:[{name:"graphql",ready:true,
        state:{running:{startedAt:"2026-11-13T18:00:00Z"}}}]}}
    | .spec.volumes[0].secret.defaultMode=420
    | .spec.initContainers[0].imagePullPolicy="IfNotPresent"
    | .spec.volumes += [{name:"kube-api-access-fixture",projected:{
        sources:[{serviceAccountToken:{path:"token"}}]}}]
    | .spec.containers[0].volumeMounts += [{
        name:"kube-api-access-fixture",mountPath:"/var/run/secrets/kubernetes.io/serviceaccount",
        readOnly:true}]
    | {items:[$deployment,$set,.]}
  ' work/restore-expected-graphql.json > work/backup-graphql-chain.json
  for mutation in \
    '.items[2].status={phase:"Failed",reason:"NodeLost"}' \
    '.items[2].status={phase:"Succeeded",containerStatuses:[]}' \
    '.items[2].status.containerStatuses=[]' \
    '.items[2].spec.containers[0].env[0].value="production"' \
    '.items[2].metadata.ownerReferences=[]' \
    '.items[2].metadata.ownerReferences[0].uid="wrong-replicaset"' \
    '.items[1].metadata.ownerReferences[0].uid="wrong-deployment"' \
    '.items[2].metadata.namespace="another-namespace"' \
    '.items[0].spec.selector.matchLabels={"app.kubernetes.io/name":"other"}' \
    '.items[2].spec.containers[0].image=("ghcr.io/dhhyi/recipe-db-graphql@sha256:"+("b"*64))' \
    '.items[0].spec.template.spec.containers[0].image=("ghcr.io/dhhyi/recipe-db-graphql@sha256:"+("b"*64))' \
    '.items[0].spec.template.spec.containers[0].env += [{name:"MODE",value:"backup"}]' \
    '.items[2].spec.containers[0].env += [{name:"EXTRA",value:"drift"}]' \
    '.items += [.items[2] | .metadata.name="lookalike" | .metadata.uid="lookalike-uid" |
      .metadata.ownerReferences=[]]' \
    '.items += [.items[1] | .metadata.name="another-set" | .metadata.uid="another-set-uid" |
      .metadata.ownerReferences[0].uid="another-deployment"]'; do
    jq "$mutation" work/backup-graphql-chain.json > work/preflight-chain.json
    run bash preflight-harness.sh
    [ "$status" -ne 0 ]
    [[ $output == *"requires stopped workloads and terminated workers"* ]]
    [ ! -e work/preflight-passed ]
    run ! grep -q 'delete' "$MOCK_LOG"
  done
  cp work/backup-graphql-chain.json work/preflight-chain.json
  run bash preflight-harness.sh
  [ "$status" -eq 0 ]
  [ -e work/preflight-passed ]
  printf '{"items":[{"metadata":{"name":"grafana","namespace":"fixture"},"status":{"phase":"Pending"}}]}\n' \
    > work/monitoring-pvcs.json
  run bash preflight-harness.sh
  [ "$status" -eq 0 ]
}

@test "interrupted cleanup keeps the guard armed while application workers remain" {
  cat > cleanup-harness.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
backup_id=backup-1
lock_holder=backup-1
restore_mode=migration-recovery
timeout=1
namespace=recipe-db
echo '{"volumes":{"recipes":"1Gi"}}' > "$work/config.json"
kube() {
  printf '%s\n' "$*" >> "$MOCK_LOG"
  case "$*" in
    "get jobs "*)
      echo '{"items":[{"metadata":{"name":"recovery-guard-backup-1"},"spec":{}},
        {"metadata":{"name":"nats-init"},"spec":{}}]}' ;;
    "get pods -l job-name=nats-init"*) echo '{"items":[]}' ;;
    "get pods -l recipe-db/restore-holder="*) echo '{"items":[]}' ;;
    "get pods -o json")
      echo '{"items":[{"spec":{"volumes":[{"persistentVolumeClaim":{"claimName":"recipes"}}]}}]}' ;;
    "get "*) echo '{"items":[]}' ;;
    *) ;;
  esac
}
restore_stop_migration_recovery
EOF
  run bash cleanup-harness.sh
  [ "$status" -ne 0 ]
  grep -q '^patch job/nats-init ' "$MOCK_LOG"
  run ! grep -q 'recovery-guard-backup-1' "$MOCK_LOG"
}

@test "recovery guard cleanup waits for terminating Pods before removing its permissions" {
  cat > stop-guard.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
backup_id=backup-1-1
timeout=${STOP_TIMEOUT:-3}
restore_guard_started=true
restore_guard_name=recovery-guard-backup-1-1
kube() {
  printf '%s\n' "$*" >> "$MOCK_LOG"
  case "$*" in
    "get pods "*)
      if [[ ! -f $MOCK_LOG.observed-terminating ]]; then
        touch "$MOCK_LOG.observed-terminating"
        echo '{"items":[{"metadata":{"name":"guard-worker","deletionTimestamp":"now"}}]}'
      else
        echo '{"items":[]}'
      fi ;;
  esac
}
restore_guard_stop
[[ $restore_guard_started == false ]]
EOF
  run bash stop-guard.sh
  [ "$status" -eq 0 ]
  [ "$(grep -c '^get pods ' "$MOCK_LOG")" -eq 2 ]
  grep -q '^delete rolebinding,role,serviceaccount,configmap ' "$MOCK_LOG"
  rm "$MOCK_LOG.observed-terminating"
  : > "$MOCK_LOG"
  STOP_TIMEOUT=0 run bash stop-guard.sh
  [ "$status" -ne 0 ]
  [[ $output == *"have not terminated within the bounded wait"* ]]
  run ! grep -q '^delete rolebinding,role,serviceaccount,configmap ' "$MOCK_LOG"
}

@test "migration cleanup preserves its guard until stateless workers actually terminate" {
  cat > stateless-cleanup.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
backup_id=backup-1
lock_holder=backup-1
namespace=recipe-db
restore_guard_uid=guard-job-uid
restore_mode=migration-recovery
timeout=${CLEANUP_TIMEOUT:-0}
kube() {
  printf '%s\n' "$*" >> "$MOCK_LOG"
  case "$*" in
    "get pods -o json")
      local state=$WORKER_STATE
      if [[ $state == converging && -f $MOCK_LOG.poll ]]; then state=terminal; fi
      touch "$MOCK_LOG.poll"
      jq -n --arg state "$state" '{
        items:[{metadata:{name:"guard",namespace:"recipe-db",uid:"guard-pod-uid",
          labels:{"app.kubernetes.io/part-of":"recipe-db",
          "recipe-db/recovery-guard":"backup-1"},
          ownerReferences:[{apiVersion:"batch/v1",kind:"Job",name:"recovery-guard-backup-1",
            uid:"guard-job-uid",controller:true}]},
          status:{phase:"Running"},spec:{containers:[{name:"guard"}],volumes:[]}},
          {metadata:{name:"graphql",deletionTimestamp:(if $state == "terminating" then "now" else null end)},
            status:{phase:(if $state == "terminal" then "Succeeded" else "Running" end),
              containerStatuses:[{name:"graphql",state:(if $state == "terminal" then
                {terminated:{exitCode:0,finishedAt:"2026-11-13T18:00:00Z"}} else {running:{}} end)}]},
            spec:{containers:[{name:"graphql"}],volumes:[]}}]}' ;;
    "get "*) echo '{"items":[]}' ;;
  esac
}
restore_guard_stop() { echo guard-stopped >> "$MOCK_LOG"; }
restore_stop_migration_recovery
restore_guard_stop
EOF
  for state in active terminating; do
    WORKER_STATE=$state run bash stateless-cleanup.sh
    [ "$status" -ne 0 ]
    run ! grep -q guard-stopped "$MOCK_LOG"
  done
  rm "$MOCK_LOG.poll"
  WORKER_STATE=converging CLEANUP_TIMEOUT=3 run bash stateless-cleanup.sh
  [ "$status" -eq 0 ]
  grep -q guard-stopped "$MOCK_LOG"
  [ "$(grep -c '^get pods -o json' "$MOCK_LOG")" -eq 4 ]
}

@test "recovery permits running monitoring only without application storage access" {
  jq -n '{items:[{kind:"Pod",metadata:{labels:{"app.kubernetes.io/part-of":"recipe-db",
    "app.kubernetes.io/name":"grafana"}},spec:{containers:[{name:"grafana"}],
    volumes:[{name:"data",persistentVolumeClaim:{claimName:"grafana"}}]},
    status:{phase:"Running"}}]}' > work/monitoring-pods.json
  cat > monitoring-workers.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
backup_id=backup-1
namespace=recipe-db
restore_workers_terminated "$1"
EOF
  run bash monitoring-workers.sh work/monitoring-pods.json
  [ "$status" -eq 0 ]
  for unsafe in \
    '.items[0].spec.volumes[0].persistentVolumeClaim.claimName="recipes"' \
    '.items[0].spec.volumes += [{hostPath:{path:"/srv/recipe-db"}}]' \
    '.items[0].kind="HorizontalPodAutoscaler"' \
    '.items[0].kind="CronJob"' \
    'del(.items[0].kind)' \
    'del(.items[0].spec.containers)' \
    '.items[0].metadata.labels["app.kubernetes.io/part-of"]="foreign"'; do
    jq "$unsafe" work/monitoring-pods.json > work/unsafe-monitoring-pods.json
    run bash monitoring-workers.sh work/unsafe-monitoring-pods.json
    [ "$status" -ne 0 ]
  done
}

@test "worker termination requires named completed evidence for every specified container" {
  cat > terminated-workers.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
backup_id=backup-1
namespace=recipe-db
restore_guard_uid=guard-job-uid
restore_workers_terminated "$1"
EOF
  jq -n '{
    items:[{metadata:{name:"worker"},spec:{
      containers:[{name:"worker"},{name:"sidecar"}],
      initContainers:[{name:"init"}],ephemeralContainers:[{name:"debug"}],volumes:[]},
      status:{phase:"Failed",
        containerStatuses:[{name:"worker"},{name:"sidecar"}],
        initContainerStatuses:[{name:"init"}],ephemeralContainerStatuses:[{name:"debug"}]}}]}
    | (.items[].status | .containerStatuses[], .initContainerStatuses[],
        .ephemeralContainerStatuses[]) +=
      {state:{terminated:{exitCode:1,finishedAt:"2026-11-13T18:00:00.123Z"}}}' \
    > work/terminated-workers.json
  run bash terminated-workers.sh work/terminated-workers.json
  [ "$status" -eq 0 ]
  for invalid in \
    'del(.items[0].status.containerStatuses)' \
    'del(.items[0].status.initContainerStatuses)' \
    'del(.items[0].status.ephemeralContainerStatuses)' \
    '.items[0].status.containerStatuses[0].name="unknown"' \
    '.items[0].status.containerStatuses[0].state.terminated={}' \
    '.items[0].status.containerStatuses[0].state.terminated.finishedAt=""' \
    '.items[0].status.containerStatuses[0].state.terminated.finishedAt="2026-02-31T18:00:00Z"' \
    'del(.items[0].spec.containers)' \
    '.items[0].spec.containers=[] | .items[0].status.containerStatuses=[]' \
    '.items[0].status={phase:"Failed",reason:"NodeLost"}'; do
    jq "$invalid" work/terminated-workers.json > work/invalid-workers.json
    run bash terminated-workers.sh work/invalid-workers.json
    [ "$status" -ne 0 ]
  done
  jq -n '{items:[{metadata:{name:"guard",namespace:"recipe-db",uid:"guard-pod-uid",
    labels:{"app.kubernetes.io/part-of":"recipe-db","recipe-db/recovery-guard":"backup-1"},
    ownerReferences:[{apiVersion:"batch/v1",kind:"Job",name:"recovery-guard-backup-1",
      uid:"guard-job-uid",controller:true}]},
    spec:{containers:[{name:"guard"}],volumes:[]},status:{phase:"Running"}}]}' \
    > work/guard-worker.json
  run bash terminated-workers.sh work/guard-worker.json
  [ "$status" -eq 0 ]
  for invalid in \
    '.items[0].metadata.ownerReferences[0].uid="other-job"' \
    '.items[0].spec.volumes=[{persistentVolumeClaim:{claimName:"recipes"}}]'; do
    jq "$invalid" work/guard-worker.json > work/invalid-workers.json
    run bash terminated-workers.sh work/invalid-workers.json
    [ "$status" -ne 0 ]
  done
}

@test "restore read verification waits for convergence and rejects persistent failures" {
  cat > read-gate.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
timeout=${READ_GATE_TIMEOUT:-3}
attempts=0
restore_verify_reads() {
  printf 'read\n' >> "$MOCK_LOG"
  attempts=$((attempts + 1))
  [[ $attempts -gt 1 ]]
}
sleep() { :; }
restore_wait_reads
EOF
  run bash read-gate.sh
  [ "$status" -eq 0 ]
  [ "$(cat "$MOCK_LOG")" = $'read\nread' ]
  : > "$MOCK_LOG"
  export READ_GATE_TIMEOUT=0
  run bash read-gate.sh
  [ "$status" -ne 0 ]
  [[ $output == *"did not pass release read-only verification"* ]]
  [ "$(cat "$MOCK_LOG")" = read ]
}

@test "restore read verification uses the release read-only verifier and configured fixture" {
  cat > readonly-verification.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
timeout=3
restore_barrier=true
restore_fixture_manifest="$work/fixtures.json"
smoke_verifier_run() {
  printf '%s\n' "$*" >> "$MOCK_LOG"
  [[ $1 == "$work/pulled/release.json" && $2 == read-only &&
    $3 == "$restore_fixture_manifest" && $smoke_verifier_web_ingress == "${EXPECT_WEB:-true}" ]]
}
mkdir -p "$work/pulled"
printf '{"https":%s}\n' "${HTTPS_CONFIG:-null}" > "$work/config.json"
printf '{"schemaVersion":3,"smokeTest":"ghcr.io/dhhyi/recipe-db-smoke-test@sha256:%064d"}\n' 0 \
  > "$work/pulled/release.json"
printf '{"fixture":"unchanged"}\n' > "$restore_fixture_manifest"
restore_verify_reads
[[ $smoke_verifier_private_ingress == true &&
  $smoke_verifier_retain_success == true &&
  $smoke_verifier_resources_file == "$work/restore-readonly-verifier-resources" ]]
EOF
  run bash readonly-verification.sh
  [ "$status" -eq 0 ]
  [ "$(cat "$MOCK_LOG")" = "$FIXTURE_ROOT/work/pulled/release.json read-only $FIXTURE_ROOT/work/fixtures.json" ]
  run ! grep -Eq 'curl|query|mutation|deployment/(recipes|images|graphql|browse)' "$MOCK_LOG"
  EXPECT_WEB=false HTTPS_CONFIG='{}' run bash readonly-verification.sh
  [ "$status" -eq 0 ]
}

@test "restore verifier retries failures and blocks unavailable historical releases" {
  cat > read-gate.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
restore_state=$work
timeout=${READ_GATE_TIMEOUT:-3}
restore_barrier=true
restore_mode=${READ_GATE_MODE:-standalone}
attempts=0
smoke_verifier_run() {
  [[ $2 == read-only ]]
  if ! jq -e 'has("smokeTest")' "$1" > /dev/null; then return 2; fi
  attempts=$((attempts + 1))
  printf '%s\n' "$attempts" >> "$MOCK_LOG"
  [[ ${READ_GATE_FAIL_ONCE:-false} != true || $attempts -gt 1 ]]
}
sleep() { :; }
mkdir -p "$work/pulled"
if [[ ${READ_GATE_OLD:-false} == true ]]; then
  printf '{"schemaVersion":2}\n' > "$work/pulled/release.json"
else
  printf '{"schemaVersion":3,"smokeTest":"ghcr.io/dhhyi/recipe-db-smoke-test@sha256:%064d"}\n' 0 \
    > "$work/pulled/release.json"
fi
printf '{"status":"in-progress","phase":"verifying-reads"}\n' \
  > "$work/restore-state.json"
restore_wait_reads
printf 'restore_read_check_result=%s\n' "$restore_read_check_result"
EOF
  run env READ_GATE_FAIL_ONCE=true bash read-gate.sh
  [ "$status" -eq 0 ]
  [ "$(cat "$MOCK_LOG")" = $'1\n2' ]
  jq -e '.readChecks.status == "passed" and
    [.readChecks.attempts[].status] == ["passed"] and .status == "in-progress"' \
    "$FIXTURE_ROOT/work/restore-state.json"

  : > "$MOCK_LOG"
  run env READ_GATE_TIMEOUT=0 READ_GATE_FAIL_ONCE=true bash read-gate.sh
  [ "$status" -ne 0 ]
  [[ $output == *"did not pass release read-only verification"* ]]
  [ "$(cat "$MOCK_LOG")" = 1 ]
  jq -e '.readChecks.status == "failed" and .status == "in-progress"' \
    "$FIXTURE_ROOT/work/restore-state.json"

  : > "$MOCK_LOG"
  run env READ_GATE_TIMEOUT=0 READ_GATE_OLD=true bash read-gate.sh
  [ "$status" -ne 0 ]
  [[ $output == *"no read-only verifier"* ]]
  [ ! -s "$MOCK_LOG" ]
  jq -e '.readChecks.status == "unavailable" and
    .readChecks.attempts[-1].status == "unavailable" and .status == "in-progress"' \
    "$FIXTURE_ROOT/work/restore-state.json"
  : > "$MOCK_LOG"
  run env READ_GATE_TIMEOUT=0 READ_GATE_OLD=true \
    READ_GATE_MODE=migration-recovery bash read-gate.sh
  [ "$status" -ne 0 ]
  [[ $output == *"no read-only verifier"* ]]
  [ ! -s "$MOCK_LOG" ]
}

@test "restore cleanup preserves an unavailable historical read-check result" {
  cat > cleanup-unavailable.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
restore_state=$work
command=restore
restore_started=true
restore_mode=standalone
restore_barrier=true
restore_application_installed=true
restore_current_phase=verifying-reads
restore_verifier_dependencies_active=false
backup_id=backup-test
lock_holder=restore-test
timeout=1
restore_routes_apply() { :; }
restore_apply_public_ingress_barrier() {
  restore_routes_apply "$work/restore-barrier-routes.json" \
    && restore_reload_public_routes "$work/restore-barrier-routes.json"
}
restore_reload_public_routes() {
  printf '%s\n' "$1" >> "$FIXTURE_ROOT/reloaded-routes"
  [[ ${FAIL_RELOAD:-false} == false ]]
}
restore_reblock_graphql_maintenance() { :; }
restore_verify_graphql_mode() { :; }
restore_guard_stop() { :; }
restore_state_write() { :; }
cluster_operation_lock_update() { :; }
restore_cleanup 1
EOF
  mkdir -p "$FIXTURE_ROOT/work"
  printf '{"import":{"status":"complete"},"writesMayHaveOpened":false,
    "readChecks":{"status":"unavailable","attempts":[{"status":"unavailable"}]}}\n' \
    > "$FIXTURE_ROOT/work/restore-state.json"
  run bash cleanup-unavailable.sh
  [ "$status" -eq 0 ]
  [ "$(cat "$FIXTURE_ROOT/reloaded-routes")" = "$FIXTURE_ROOT/work/restore-barrier-routes.json" ]
  jq -e '.readChecks.status == "unavailable"
    and .readChecks.attempts[-1].status == "unavailable"' \
    "$FIXTURE_ROOT/work/restore-state.json"
  FAIL_RELOAD=true run bash cleanup-unavailable.sh
  [ "$status" -eq 0 ]
  [[ $output == *"could not reassert public restore barrier; isolate ingress immediately"* ]]
}

@test "read-only route exposure reloads active ingress after updating its Secret" {
  cat > route-exposure-harness.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
kube() { echo patch >> "$MOCK_LOG"; }
restore_routes_apply() { echo apply >> "$MOCK_LOG"; }
restore_open_public_ingress() { echo open >> "$MOCK_LOG"; }
restore_reload_public_routes() {
  [[ $1 == "$work/restore-final-routes.json" ]]
  echo reload >> "$MOCK_LOG"
  [[ ${FAIL_RELOAD:-false} == false ]]
}
restore_state_update() { echo state >> "$MOCK_LOG"; }
restore_expose_readonly_routes
EOF
  run bash route-exposure-harness.sh
  [ "$status" -eq 0 ]
  [ "$(cat "$MOCK_LOG")" = $'patch\napply\nreload\nstate\nopen' ]
  : > "$MOCK_LOG"
  FAIL_RELOAD=true run bash route-exposure-harness.sh
  [ "$status" -ne 0 ]
}

@test "restore read verification uses application interfaces for recipes, images, search and browse" {
  skip "application read assertions now belong to the release-selected read-only verifier"
  cat > restore-image-harness.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
timeout=5
restore_graphql_port=4000
restore_browse_port=4100
restore_require_image_reads=${REQUIRE_IMAGE_READS:-false}
jq '.origin = "https://recipe.test"' "$work/config.json" > "$work/config.next"
mv "$work/config.next" "$work/config.json"
restore_graphql() {
  local variables=${2:-'{}'} id
  if [[ ${RESTORE_EMPTY:-false} == true ]]; then printf '%s\n' "$1" >> "$MOCK_LOG"; fi
  case "$1" in
    'query { maintenance recipes { id name } }')
      if [[ ${RESTORE_EMPTY:-false} == true ]]; then
        printf '{"data":{"maintenance":true,"recipes":[]}}\n' > "$work/restore-response.json"
      elif [[ ${RESTORE_LARGE:-false} == true ]]; then
        jq -n '{data:{maintenance:true,recipes:[range(0;12) | {id:("recipe-" + (if . < 10 then "0" else "" end) + tostring),name:"First"}]}}' \
          > "$work/restore-response.json"
      elif [[ ${RESTORE_IMAGE_FREE:-false} == true ]]; then
        printf '{"data":{"maintenance":true,"recipes":[{"id":"first","name":"First"},{"id":"second","name":"Second"}]}}\n' \
          > "$work/restore-response.json"
      else
        printf '{"data":{"maintenance":true,"recipes":[{"id":"recipe-no-image","name":"First"},{"id":"recipe-with-image","name":"Image"}]}}\n' \
          > "$work/restore-response.json"
      fi
      ;;
    'query($id: ID!) { recipe(id:$id) { id image { url thumbUrl } } }')
      id=$(jq -r .id <<< "$variables")
      printf '%s\n' "$id" >> "$work/image-samples"
      if [[ $id == recipe-with-image || $id == recipe-11 ]]; then
        jq -n --arg id "$id" --arg url "${IMAGE_URL:-/public/image.bin}" \
          --arg thumb "${THUMB_URL:-/public/thumb.bin}" \
          '{data:{recipe:{id:$id,image:{url:$url,thumbUrl:$thumb}}}}' \
          > "$work/restore-response.json"
      else
        jq -n --arg id "$id" '{data:{recipe:{id:$id,image:null}}}' > "$work/restore-response.json"
      fi ;;
    *'recipe(id:$id)'*)
      id=$(jq -r .id <<< "$variables")
      [[ $id == "${EXPECTED_RECIPE_ID:?}" ]] || return 1
      if [[ ${RESTORE_IMAGE_DISAPPEARS:-false} == true ]]; then
        jq -n --arg id "$id" '{data:{recipe:{id:$id,name:"Image",image:null,rating:{count:1}}}}' \
          > "$work/restore-response.json"
      elif [[ ${RESTORE_IMAGE_FREE:-false} == true || ${RESTORE_LARGE:-false} == true ]]; then
        jq -n --arg id "$id" '{data:{recipe:{id:$id,name:"First",image:null,rating:{count:1}}}}' \
          > "$work/restore-response.json"
      else
        jq -n --arg id "$id" --arg url "${IMAGE_URL:-/public/image.bin}" \
          --arg thumb "${THUMB_URL:-/public/thumb.bin}" '{data:{recipe:{id:$id,name:"Image",
          image:{url:$url,thumbUrl:$thumb},rating:{count:1}}}}' \
          > "$work/restore-response.json"
      fi
      ;;
    *searchRecipes*)
      if [[ ${RESTORE_EMPTY_SEARCH_FAIL:-false} == true ]]; then
        printf '{"errors":[{"message":"search unavailable"}]}\n' > "$work/restore-response.json"
        return 1
      elif [[ ${RESTORE_EMPTY:-false} == true ]]; then
        printf '{"data":{"searchRecipes":{"recipes":[],"found":0}}}\n' > "$work/restore-response.json"
      else
        jq -n --arg id "$EXPECTED_RECIPE_ID" \
          '{data:{searchRecipes:{recipes:[{id:$id}],found:1}}}' > "$work/restore-response.json"
      fi
      ;;
    *) return 1 ;;
  esac
}
curl() {
  local url="${*: -1}" output= arg previous=
  for arg in "$@"; do
    [[ $previous != --output ]] || output=$arg
    previous=$arg
  done
  case "$url" in
    http://127.0.0.1:4000/public/*)
      printf '%s\n' "$url" >> "$MOCK_LOG"
      if [[ ${IMAGE_FAILURE:-} != "empty:${url##*/}" ]]; then
        printf 'opaque image bytes' > "$output"
      else
        : > "$output"
      fi
      if [[ ${IMAGE_FAILURE:-} == "redirect:${url##*/}" ]]; then printf 302; else printf 200; fi ;;
    "http://127.0.0.1:4100/recipe/${EXPECTED_RECIPE_ID:-}") printf 'restored recipe page\n' ;;
    http://127.0.0.1:4100/)
      [[ ${RESTORE_EMPTY_BROWSE_FAIL:-false} != true ]] || return 1
      printf '%s\n' "$url" >> "$MOCK_LOG"
      printf 'restored browse home\n' ;;
    *) return 1 ;;
  esac
}
mkdir -p "$work"
restore_verify_reads
EOF
  run env EXPECTED_RECIPE_ID=recipe-with-image bash restore-image-harness.sh
  [ "$status" -eq 0 ]
  run env REQUIRE_IMAGE_READS=true EXPECTED_RECIPE_ID=recipe-with-image bash restore-image-harness.sh
  [ "$status" -eq 0 ]
  run env RESTORE_IMAGE_DISAPPEARS=true EXPECTED_RECIPE_ID=recipe-with-image \
    bash restore-image-harness.sh
  [ "$status" -eq 0 ]
  run env REQUIRE_IMAGE_READS=true RESTORE_IMAGE_DISAPPEARS=true \
    EXPECTED_RECIPE_ID=recipe-with-image bash restore-image-harness.sh
  [ "$status" -ne 0 ]
  : > "$MOCK_LOG"
  run env EXPECTED_RECIPE_ID=recipe-with-image \
    IMAGE_URL='https://RECIPE.test:443/public/image.bin?signature=abc' \
    THUMB_URL='public/thumb.bin?rev=2' bash restore-image-harness.sh
  [ "$status" -eq 0 ]
  grep -Fxq 'http://127.0.0.1:4000/public/image.bin?signature=abc' "$MOCK_LOG"
  grep -Fxq 'http://127.0.0.1:4000/public/thumb.bin?rev=2' "$MOCK_LOG"
  : > "$MOCK_LOG"
  run env EXPECTED_RECIPE_ID=recipe-with-image \
    IMAGE_URL='//recipe.test/public/image.bin?size=full#fragment' \
    THUMB_URL='https://recipe.test/public/thumb.bin' bash restore-image-harness.sh
  [ "$status" -eq 0 ]
  grep -Fxq 'http://127.0.0.1:4000/public/image.bin?size=full' "$MOCK_LOG"
  for url in 'https://cdn.example.test/public/image.bin' \
    '//evil.example/public/image.bin' 'https://recipe.test@evil.example/public/image.bin' \
    'https://recipe.test:444/public/image.bin' 'https://recipe.test:0/public/image.bin' \
    'file:///public/image.bin'; do
    : > "$MOCK_LOG"
    run env EXPECTED_RECIPE_ID=recipe-with-image IMAGE_URL="$url" bash restore-image-harness.sh
    [ "$status" -ne 0 ]
    [[ $output == *"outside the configured origin"* ]]
    [ ! -s "$MOCK_LOG" ]
  done
  : > "$MOCK_LOG"
  run env EXPECTED_RECIPE_ID=recipe-with-image \
    THUMB_URL='https://evil.example/public/thumb.bin' bash restore-image-harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"outside the configured origin"* ]]
  [ "$(wc -l < "$MOCK_LOG")" -eq 1 ]
  for failure in redirect:image.bin redirect:thumb.bin empty:image.bin empty:thumb.bin; do
    run env IMAGE_FAILURE="$failure" EXPECTED_RECIPE_ID=recipe-with-image bash restore-image-harness.sh
    [ "$status" -ne 0 ]
  done
  run env RESTORE_IMAGE_FREE=true EXPECTED_RECIPE_ID=first bash restore-image-harness.sh
  [ "$status" -eq 0 ]
  run env REQUIRE_IMAGE_READS=true RESTORE_IMAGE_FREE=true EXPECTED_RECIPE_ID=first \
    bash restore-image-harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"image-bearing recipe was not found"* ]]
  : > "$MOCK_LOG"
  run env RESTORE_EMPTY=true bash restore-image-harness.sh
  [ "$status" -eq 0 ]
  grep -Fq 'searchRecipes' "$MOCK_LOG"
  grep -Fxq 'http://127.0.0.1:4100/' "$MOCK_LOG"
  run env RESTORE_EMPTY=true RESTORE_EMPTY_SEARCH_FAIL=true bash restore-image-harness.sh
  [ "$status" -ne 0 ]
  run env RESTORE_EMPTY=true RESTORE_EMPTY_BROWSE_FAIL=true bash restore-image-harness.sh
  [ "$status" -ne 0 ]
  rm -f work/image-samples
  run env RESTORE_LARGE=true EXPECTED_RECIPE_ID=recipe-00 bash restore-image-harness.sh
  [ "$status" -eq 0 ]
  [ "$(wc -l < work/image-samples)" -eq 10 ]
  run ! grep -Fxq recipe-11 work/image-samples
}

@test "shared restore read verification is non-mutating" {
  skip "non-mutating coverage is provided by the release-selected read-only verifier"
  cat > readonly-verification.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
timeout=3
restore_graphql_port=4000
restore_browse_port=4100
restore_graphql() {
  printf '%s\n' "$1" >> "$MOCK_LOG"
  case "$1" in
    'query { maintenance recipes { id name } }')
      printf '{"data":{"maintenance":true,"recipes":[]}}\n' > "$work/restore-response.json" ;;
    *searchRecipes*)
      printf '{"data":{"searchRecipes":{"recipes":[],"found":0}}}\n' \
        > "$work/restore-response.json" ;;
    *) return 1 ;;
  esac
}
curl() {
  printf '%s\n' "${*: -1}" >> "$MOCK_LOG"
  printf 'restored browse home\n'
}
restore_wait_reads
EOF
  run bash readonly-verification.sh
  [ "$status" -eq 0 ]
  [ "$(grep -c '^query { maintenance recipes { id name } }$' "$MOCK_LOG")" -eq 1 ]
  [ "$(grep -c 'searchRecipes' "$MOCK_LOG")" -eq 1 ]
  run ! grep -Eq 'mutation|createRecipe|updateRecipe|deleteRecipe' "$MOCK_LOG"
  [[ ! -e $FIXTURE_ROOT/restore-state/restore-state.json ]]
}

@test "migration recovery validates every destination before clearing only configured PVC data roots" {
  cat > recovery-clear.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
lock_holder=release-holder
copy_image=maintenance-image
jq '.volumes={recipes:"1Gi",images:"1Gi",typesense:"1Gi"}' "$work/config.json" > config.next
mv config.next "$work/config.json"
restore_volume_pod() { printf 'mount %s\n' "$1" >> "$MOCK_LOG"; }
restore_assert_recovery_mounts() { printf 'all-mounted\n' >> "$MOCK_LOG"; }
restore_phase() { printf 'phase %s\n' "$1" >> "$MOCK_LOG"; }
kube() { printf 'kube %s\n' "$*" >> "$MOCK_LOG"; }
restore_remove_recovery_helpers() { printf 'unmount\n' >> "$MOCK_LOG"; }
restore_assert_empty_volumes() { printf 'all-empty\n' >> "$MOCK_LOG"; }
restore_clear_migration_target
EOF
  run bash recovery-clear.sh
  [ "$status" -eq 0 ]
  local first_clear last_mount
  first_clear=$(awk '/kube exec .*rm -rf/ {print NR; exit}' "$MOCK_LOG")
  last_mount=$(awk '/mount typesense/ {print NR; exit}' "$MOCK_LOG")
  [ -n "$first_clear" ] && [ -n "$last_mount" ]
  [ "$last_mount" -lt "$first_clear" ]
  grep -q '^phase clearing-application-data$' "$MOCK_LOG"
  grep -q 'find /data -mindepth 1 -maxdepth 1 -exec rm -rf' "$MOCK_LOG"
  grep -q '^all-empty$' "$MOCK_LOG"
  run ! grep -Eq 'rm -rf /$|rm -rf /data$|delete pvc|delete pv' "$MOCK_LOG"
}

@test "migration recovery never clears an earlier volume when a later destination cannot be mounted" {
  cat > recovery-clear-fail.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
lock_holder=release-holder
jq '.volumes={recipes:"1Gi",images:"1Gi",typesense:"1Gi"}' "$work/config.json" > config.next
mv config.next "$work/config.json"
restore_volume_pod() {
  printf 'mount %s\n' "$1" >> "$MOCK_LOG"
  [[ $1 != typesense ]]
}
restore_assert_recovery_mounts() { printf 'all-mounted\n' >> "$MOCK_LOG"; }
kube() { printf 'kube %s\n' "$*" >> "$MOCK_LOG"; }
production_fail() { printf '%s\n' "$*" >&2; exit 1; }
restore_clear_migration_target
EOF
  run bash recovery-clear-fail.sh
  [ "$status" -ne 0 ]
  [[ $output == *"could not validate and mount every recovery destination"* ]]
  run ! grep -q 'rm -rf' "$MOCK_LOG"
  run ! grep -q '^all-mounted$' "$MOCK_LOG"
}

@test "migration recovery rejects a terminating non-helper Pod mounted on a destination PVC" {
  jq '.volumes={"recipes":"1Gi"}' work/config.json > work/config.next
  mv work/config.next work/config.json
  cat > recovery-mount-guard.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work="$FIXTURE_ROOT/work"
lock_holder=release-holder
production_fail() { printf '%s\n' "$*" >&2; exit 1; }
restore_verify_volume_identity() { :; }
kube() {
  case "$*" in
    "get pods -o json")
      jq -n --arg holder "$lock_holder" '{
        items:[
          {metadata:{name:"restore-volume-recipes",
            labels:{"recipe-db/restore-holder":$holder}},
            spec:{volumes:[{persistentVolumeClaim:{claimName:"recipes"}}]}},
          {metadata:{name:"terminating-writer",deletionTimestamp:"2026-01-01T00:00:00Z"},
            spec:{volumes:[{persistentVolumeClaim:{claimName:"recipes"}}]}}
        ]
      }' ;;
    *) return 1 ;;
  esac
}
restore_assert_recovery_mounts
EOF
  run bash recovery-mount-guard.sh
  [ "$status" -ne 0 ]
  [[ $output == *"recovery helpers are not the sole owners of every application storage mount"* ]]
  run ! grep -q 'exec .*rm -rf' "$MOCK_LOG"
}

graphql_probe_fixture() {
  cat > graphql-probe-server.py << 'PY'
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        request = self.rfile.read(int(self.headers["Content-Length"])).decode()
        with Path("work/probe-requests").open("a") as log:
            log.write(request.replace("\n", "") + "\n")
        responses = json.loads(Path("work/probe-responses.json").read_text())
        status, body = responses[0]
        if len(responses) > 1:
            Path("work/probe-responses.json").write_text(json.dumps(responses[1:]))
        body = body.encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass

server = HTTPServer(("127.0.0.1", 0), Handler)
Path("work/probe-port").write_text(str(server.server_port))
server.serve_forever()
PY
  python3 graphql-probe-server.py > work/probe-server.log 2>&1 &
  graphql_probe_pid=$!
  local deadline=$((SECONDS + 5))
  until [[ -s work/probe-port ]]; do
    kill -0 "$graphql_probe_pid" && ((SECONDS < deadline)) || return 1
    sleep 0.1
  done
  cat > graphql-probe.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$FIXTURE_ROOT/.scripts/production-restore.sh"
work=$FIXTURE_ROOT/work
timeout=3
restore_graphql_port=$(cat "$work/probe-port")
export NO_PROXY=127.0.0.1
restore_graphql "$1"
EOF
}

@test "restore maintenance probe tolerates transient ingress errors without retaining their bodies" {
  graphql_probe_fixture
  printf '%s\n' '[[503,"Service Unavailable"],[502,"Bad Gateway"],[200,"{\"data\":{\"maintenance\":false}}"]]' \
    > work/probe-responses.json
  run bash graphql-probe.sh 'query { maintenance }'
  [ "$status" -eq 0 ]
  [ "$(wc -l < work/probe-requests)" -eq 3 ]
  jq -e '.data.maintenance == false' work/restore-response.json
}

@test "restore maintenance probe exhausts a bounded retry count and reports the final HTTP response" {
  graphql_probe_fixture
  printf '%s\n' '[[503,"Service Unavailable"]]' > work/probe-responses.json
  run bash graphql-probe.sh 'query { maintenance }'
  [ "$status" -ne 0 ]
  [ "$(wc -l < work/probe-requests)" -eq 6 ]
  [[ $output == *"HTTP 503"*Service\ Unavailable* ]]
  [ "$(cat work/restore-response.json)" = "Service Unavailable" ]
}

@test "restore probe fails immediately on permanent HTTP errors and invalid GraphQL responses" {
  graphql_probe_fixture
  local http body
  for http in 301 400 401 403 404; do
    : > work/probe-requests
    jq -cn --argjson status "$http" \
      '[[$status,"{\"data\":{\"maintenance\":false}}"]]' > work/probe-responses.json
    run bash graphql-probe.sh 'query { maintenance }'
    [ "$status" -ne 0 ]
    [ "$(wc -l < work/probe-requests)" -eq 1 ]
    [[ $output == *"HTTP $http"* ]]
  done
  for body in 'not JSON' '{"errors":[{"message":"real failure"}],"data":{"maintenance":false}}' \
    '{"data":null}'; do
    : > work/probe-requests
    jq -cn --arg body "$body" '[[200,$body]]' > work/probe-responses.json
    run bash graphql-probe.sh 'query { maintenance }'
    [ "$status" -ne 0 ]
    [ "$(wc -l < work/probe-requests)" -eq 1 ]
    [[ $output == *"HTTP 200"*"$body"* ]]
  done
}

@test "restore probe never retries mutations or unrecognized queries" {
  graphql_probe_fixture
  printf '%s\n' '[[503,"Service Unavailable"]]' > work/probe-responses.json
  local query
  for query in 'mutation { createRecipe { id } }' 'query { maintenance recipes { id } }'; do
    : > work/probe-requests
    run bash graphql-probe.sh "$query"
    [ "$status" -ne 0 ]
    [ "$(wc -l < work/probe-requests)" -eq 1 ]
    [[ $output == *"HTTP 503"* ]]
  done
}

teardown() {
  if [[ -n ${graphql_probe_pid:-} ]]; then
    kill "$graphql_probe_pid"
    wait "$graphql_probe_pid" 2> /dev/null || true
  fi
}

setup() {
  setup_fixture lib/production-restore.sh
  export FIXTURE_ROOT
  export MISE_TRUSTED_CONFIG_PATHS="$FIXTURE_ROOT"
  use_mise_tools
  setup_mock_bin
  cp "$BATS_TEST_DIRNAME/../validate-backup-snapshot.py" .scripts/
  mkdir -p work/validated data
  printf '{"volumes":{"recipes":"1Gi"}}\n' > work/config.json
  printf '{"name":"recipes","backupRole":"authoritative-read-only"}\n' > work/projects.jsonl
  printf '{"name":"recipes","uid":"stable-claim"}\n' > work/restore-pvc-identities.jsonl
  python3 - "$FIXTURE_ROOT/work" << 'PY'
import hashlib, io, json, os, pathlib, sys, tarfile
root = pathlib.Path(sys.argv[1])
content = b"\x00opaque volume fixture\n"
with tarfile.open(root / "validated/recipes.tar", "w") as archive:
    item = tarfile.TarInfo("opaque.bin")
    item.size = len(content)
    item.mode = 0o640
    item.uid, item.gid = os.geteuid(), os.getegid()
    item.uname, item.gname = "root", "root"
    archive.addfile(item, io.BytesIO(content))
(root / "restore-manifest.json").write_text(json.dumps({"inventory":[{
    "service":"recipes", "archive":"recipes.tar",
    "files":[{"path":"opaque.bin","sizeBytes":len(content),
              "sha256":hashlib.sha256(content).hexdigest()}]}]}))
PY
  cat > .scripts/restore-import-harness.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
root=$FIXTURE_ROOT
work=$root/work
namespace=recipe-db
timeout=3
source "$root/.scripts/production-restore.sh"
restore_phase() { printf 'phase %s\n' "$*" >> "$MOCK_LOG"; }
backup_wait_pod_gone() { return 0; }
kube() {
  printf 'kube %s\n' "$*" >> "$MOCK_LOG"
  case "$*" in
    "get pvc recipes -o json")
      echo '{"metadata":{"uid":"stable-claim"},"status":{"phase":"Bound"}}' ;;
    "get pods -o json")
      jq -n --arg extra "${MOCK_EXTRA_MOUNT:-false}" '{items:[
        {metadata:{name:"restore-volume-recipes",labels:{"app.kubernetes.io/name":"restore-volume"}},
          spec:{volumes:[{persistentVolumeClaim:{claimName:"recipes"}}]}}] +
        (if $extra == "true" then [
          {metadata:{name:"unexpected-writer"},spec:{volumes:[
            {persistentVolumeClaim:{claimName:"recipes"}}]}}] else [] end)}' ;;
    "exec restore-volume-recipes -- sh -ec "*)
      if [[ ${MOCK_FIND_FAIL:-false} == true ]]; then
        mkdir -p "$root/find-error"
        printf '#!/bin/sh\nexit 1\n' > "$root/find-error/find"
        chmod +x "$root/find-error/find"
        PATH="$root/find-error:$PATH" sh -ec "${@: -1}"
        exit $?
      fi
      [[ -z $(find "$root/data" -mindepth 1 -maxdepth 1 -print -quit) ]] ;;
    "exec -i restore-volume-recipes -- tar -xpkf - --numeric-owner -C /data")
      [[ ${MOCK_TRANSFER_FAIL:-false} != true ]] || return 1
      # The real helper runs as root. Check its exact numeric-owner command above,
      # then avoid changing ownership on the non-root regression-test host.
      tar -xpkf - --no-same-owner -C "$root/data" ;;
    "exec restore-volume-recipes -- sync") ;;
    "exec restore-volume-recipes -- tar -C /data -cf - .")
      tar -C "$root/data" -cf - . ;;
    "delete pod restore-volume-recipes "*) touch "$root/helper-deleted" ;;
    *) return 1 ;;
  esac
}
restore_import
EOF
}

@test "restore import preserves numeric ownership rather than mapping archived usernames in the helper image" {
  run bash .scripts/restore-import-harness.sh
  [ "$status" -eq 0 ]
  grep -q 'tar -xpkf - --numeric-owner -C /data' "$MOCK_LOG"
  [ "$(stat -c '%a' data/opaque.bin)" = 640 ]
  [ "$(stat -c '%u:%g' data/opaque.bin)" = "$(id -u):$(id -g)" ]
  [ -e helper-deleted ]
}

@test "restore import does not require recorded empty directories" {
  python3 - << 'PY'
import os, tarfile
with tarfile.open("work/validated/recipes.tar", "a") as archive:
    directory = tarfile.TarInfo("empty")
    directory.type = tarfile.DIRTYPE
    directory.mode = 0o755
    directory.uid, directory.gid = os.geteuid(), os.getegid()
    archive.addfile(directory)
PY
  jq '.inventory[0].directories = ["empty", "missing"]' work/restore-manifest.json > work/manifest.next
  mv work/manifest.next work/restore-manifest.json
  run bash .scripts/restore-import-harness.sh
  [ "$status" -eq 0 ]
  [ -d data/empty ]
  [ -e helper-deleted ]
}

@test "restore import still rejects a mismatched regular-file inventory" {
  jq '.inventory[0].files[0].sha256 = ("0" * 64)' work/restore-manifest.json > work/manifest.next
  mv work/manifest.next work/restore-manifest.json
  run bash .scripts/restore-import-harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"restored volume verification failed"* ]]
  [ ! -e helper-deleted ]
}

@test "restore import permits implicit parent directories" {
  python3 - << 'PY'
import hashlib, io, json, os, pathlib, tarfile
root = pathlib.Path("work")
content = b"nested data"
with tarfile.open(root / "validated/recipes.tar", "w") as archive:
    item = tarfile.TarInfo("nested/opaque.bin")
    item.size = len(content)
    item.mode = 0o640
    item.uid, item.gid = os.geteuid(), os.getegid()
    item.uname = item.gname = "root"
    archive.addfile(item, io.BytesIO(content))
manifest = json.loads((root / "restore-manifest.json").read_text())
manifest["inventory"][0]["directories"] = []
manifest["inventory"][0]["files"] = [{
    "path": "nested/opaque.bin", "sizeBytes": len(content),
    "sha256": hashlib.sha256(content).hexdigest(),
}]
(root / "restore-manifest.json").write_text(json.dumps(manifest))
PY
  run bash .scripts/restore-import-harness.sh
  [ "$status" -eq 0 ]
  [ -f data/nested/opaque.bin ]
  [ -e helper-deleted ]
}

@test "restore import rejects another Pod mounted on the selected PVC before extracting any bytes" {
  export MOCK_EXTRA_MOUNT=true
  run bash .scripts/restore-import-harness.sh
  [ "$status" -ne 0 ]
  [ ! -e data/opaque.bin ]
  [ ! -e helper-deleted ]
  run ! grep -q 'exec -i' "$MOCK_LOG"
}

@test "restore import stops at transfer failure without verifying partial data or removing its helper" {
  export MOCK_TRANSFER_FAIL=true
  run bash .scripts/restore-import-harness.sh
  [ "$status" -ne 0 ]
  [ ! -e helper-deleted ]
  run ! grep -Eq 'tar -C /data -cf|delete pod' "$MOCK_LOG"
}

@test "restore import fails closed when the destination volume scan fails" {
  export MOCK_FIND_FAIL=true
  run bash .scripts/restore-import-harness.sh
  [ "$status" -ne 0 ]
  [ ! -e data/opaque.bin ]
  run ! grep -q 'exec -i' "$MOCK_LOG"
}

@test "restore import treats empty directories and dangling symlinks as populated data" {
  mkdir data/empty-directory
  run bash .scripts/restore-import-harness.sh
  [ "$status" -ne 0 ]
  [ -d data/empty-directory ]
  run ! grep -q 'exec -i' "$MOCK_LOG"
  rmdir data/empty-directory
  ln -s ../absent-target data/dangling-link
  : > "$MOCK_LOG"
  run bash .scripts/restore-import-harness.sh
  [ "$status" -ne 0 ]
  [ -L data/dangling-link ]
  [ ! -e data/opaque.bin ]
  run ! grep -q 'exec -i' "$MOCK_LOG"
}
