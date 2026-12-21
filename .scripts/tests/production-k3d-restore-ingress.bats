#!/usr/bin/env bats
# Test-local environment overrides are intentional; MOCK_LOG comes from test_helper.
# shellcheck disable=SC2030,SC2031,SC2153

load production-k3d-setup
load production-k3d-restore-setup

@test "restore closes public ingress and restarts Traefik before import, then reopens read-only" {
  restore_fixture
  set_value '.timeoutSeconds=8'
  export MOCK_ROUTE_SECRET_REQUIRED=true MOCK_ROUTES_REQUIRE_BACKENDS=true MOCK_WEB_ROUTES=true
  run_restore
  [ "$status" -eq 0 ]
  yq -o=json -I=0 '.' "$MOCK_LOG.kubernetes-routes" \
    | jq -se '[.[].metadata.name] | index("route-graphql") != null and index("route-graphql-bearer") != null'
  curl http://127.0.0.1/api/http/routers \
    | jq -e '[.[].name] |
      index("recipe-db-route-graphql-mock@kubernetescrd") != null and
      index("recipe-db-route-graphql-bearer-mock@kubernetescrd") != null'
  local closed infrastructure restart converged second_restart secret routes verified_routes verified_closed imported checks route_probe reopened reopened_config reopened_helm reopened_rollout
  closed=$(awk '/^public-service-patch ClusterIP$/ {print NR; exit}' "$MOCK_LOG")
  infrastructure=$(awk '/apply -f .*infrastructure.yml/ {print NR; exit}' "$MOCK_LOG")
  restart=$(awk '/rollout restart deployment\/traefik/ {print NR; exit}' "$MOCK_LOG")
  converged=$(awk '/get secrets -l owner=helm,name=traefik,status=deployed/ {print NR; exit}' "$MOCK_LOG")
  second_restart=$(awk '/rollout restart deployment\/traefik/ && ++n == 2 {print NR; exit}' "$MOCK_LOG")
  secret=$(awk '/^route-secret-applied$/ {print NR; exit}' "$MOCK_LOG")
  routes=$(awk '/create secret generic recipe-db-routes/ && ++n == 2 {print NR; exit}' "$MOCK_LOG")
  verified_routes=$(awk -v start="$infrastructure" 'NR > start && /get secret recipe-db-routes -o json/ {print NR; exit}' "$MOCK_LOG")
  verified_closed=$(awk -v start="$verified_routes" 'NR > start && /get service traefik -o json/ {print NR; exit}' "$MOCK_LOG")
  imported=$(awk '/exec -i restore-volume-.*tar -xpkf/ {print NR; exit}' "$MOCK_LOG")
  checks=$(awk '/smoke-verifier .* read-only .*private=true/ {print NR; exit}' "$MOCK_LOG")
  route_probe=$(awk '/curl .*api\/http\/routers/ {print NR; exit}' "$MOCK_LOG")
  reopened=$(awk '/^public-service-patch LoadBalancer$/ {print NR; exit}' "$MOCK_LOG")
  reopened_config=$(awk '/^public-service-type LoadBalancer$/ {print NR; exit}' "$MOCK_LOG")
  reopened_helm=$(awk -v start="$reopened_config" 'NR > start && /get secrets -l owner=helm,name=traefik,status=deployed/ {print NR; exit}' "$MOCK_LOG")
  reopened_rollout=$(awk -v start="$reopened_helm" 'NR > start && /rollout status deployment\/traefik/ {print NR; exit}' "$MOCK_LOG")
  [ -n "$closed" ] && [ -n "$infrastructure" ] && [ -n "$restart" ] \
    && [ -n "$converged" ] && [ -n "$second_restart" ] && [ -n "$secret" ] && [ -n "$routes" ] \
    && [ -n "$verified_routes" ] && [ -n "$verified_closed" ] \
    && [ -n "$imported" ] && [ -n "$checks" ] && [ -n "$route_probe" ] \
    && [ -n "$reopened" ] && [ -n "$reopened_config" ] && [ -n "$reopened_helm" ] && [ -n "$reopened_rollout" ]
  [ "$closed" -lt "$restart" ] && [ "$converged" -lt "$secret" ] && [ "$secret" -lt "$second_restart" ] \
    && [ "$second_restart" -lt "$routes" ] && [ "$routes" -lt "$infrastructure" ] \
    && [ "$infrastructure" -lt "$verified_routes" ] && [ "$verified_routes" -lt "$verified_closed" ] \
    && [ "$verified_closed" -lt "$imported" ]
  [ "$restart" -lt "$converged" ] && [ "$converged" -lt "$second_restart" ] \
    && [ "$second_restart" -lt "$imported" ]
  [ "$checks" -lt "$reopened" ]
  [ "$checks" -lt "$route_probe" ] && [ "$route_probe" -lt "$reopened" ]
  [ "$checks" -lt "$reopened_config" ]
  [ "$reopened_config" -lt "$reopened_helm" ] && [ "$reopened_helm" -lt "$reopened_rollout" ]
  jq -e '.service.spec.type == "ClusterIP" and
    (.service.spec | has("allocateLoadBalancerNodePorts") | not)' "$MOCK_LOG.infrastructure-helm-values"
  [ "$(cat "$MOCK_LOG.service-type")" = LoadBalancer ]
  jq -e '.status == "awaiting-signoff"' "$RESTORE_STATE/restore-state.json"
  export MOCK_RESTORE_CRD_SERVICE_BACKEND_DRIFT=true
  run bash .scripts/production-k3d.sh restore-status "$VALUES" "$RESTORE_STATE"
  [ "$status" -eq 0 ]
  jq -e '(.observed.publicRoutes.activeRoutesMatchConfiguration | not) and .writesMayHaveOpened' <<< "$output"
}

@test "restore does not report success when the reopened Traefik rollout fails" {
  restore_fixture
  export MOCK_REOPEN_TRAEFIK_ROLLOUT_FAIL=true
  run_restore
  [ "$status" -ne 0 ]
  [[ $output == *"public Traefik ingress rollout did not complete"* ]]
  [ -e "$MOCK_LOG.lease" ]
  jq -e '.status == "recovery-required"' "$RESTORE_STATE/restore-state.json"
  restore_public_ingress_closed
}

@test "restore hardens historical default LoadBalancer and removes allocated NodePorts" {
  restore_fixture
  set_value '.timeoutSeconds=8'
  export MOCK_NODEPORT=true MOCK_SERVICE_TRANSIENT=true
  run_restore
  [ "$status" -eq 0 ]
  [ -e "$MOCK_LOG.ingress-nodeports-removed" ]
  [ "$(cat "$MOCK_LOG.service-check-count")" -ge 3 ]
  jq -e '.service.spec.type == "LoadBalancer" and
    .service.spec.allocateLoadBalancerNodePorts == false and .deployment != null' "$MOCK_LOG.helm-values"
  local patch imports
  patch=$(awk '/patch service traefik --type=strategic --patch-file .*restore-ingress-patch.json/ {print NR; exit}' "$MOCK_LOG")
  imports=$(awk '/exec -i restore-volume-.*tar -xpkf/ {print NR; exit}' "$MOCK_LOG")
  [ "$imports" -lt "$patch" ]
  jq -e '.status == "awaiting-signoff"' "$RESTORE_STATE/restore-state.json"
}

@test "restore fails closed if allocated NodePorts cannot be removed" {
  restore_fixture
  export MOCK_NODEPORT=true MOCK_INGRESS_PATCH_FAIL=true
  run_restore
  [ "$status" -ne 0 ]
  [[ $output == *"could not remove allocated ingress NodePorts"* ]]
  [ -e "$MOCK_LOG.lease" ]
  jq -e '.status == "recovery-required"' "$RESTORE_STATE/restore-state.json"
  restore_public_ingress_closed
}

@test "restore never patches a LoadBalancer with unsafe exposure" {
  restore_fixture
  set_value '.timeoutSeconds=8'
  export MOCK_NODEPORT=true MOCK_EXTERNAL_IP=true
  run_restore
  [ "$status" -ne 0 ]
  [[ $output == *"public Traefik ingress did not close"* ]]
  [ -s "$RESTORE_STATE/restore-state.json" ]
  jq -e '.status == "recovery-required"' "$RESTORE_STATE/restore-state.json"
  run ! grep -Eq 'patch service traefik|exec -i restore-volume-' "$MOCK_LOG"
}

@test "restore rechecks ingress before reopening and retains the barrier on drift" {
  restore_fixture
  set_value '.timeoutSeconds=8'
  export MOCK_SERVICE_DRIFT=true
  run_restore
  [ "$status" -ne 0 ]
  [[ $output == *"read-only public routes could not be safely exposed"* ]]
  [ -e "$MOCK_LOG.lease" ]
  jq -e '.status == "recovery-required"' "$RESTORE_STATE/restore-state.json"
  restore_public_ingress_closed
}
