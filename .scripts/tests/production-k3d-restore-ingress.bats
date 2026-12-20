#!/usr/bin/env bats
# Test-local environment overrides are intentional; MOCK_LOG comes from test_helper.
# shellcheck disable=SC2030,SC2031,SC2153

load production-k3d-setup
load production-k3d-restore-setup

@test "restore closes public ingress and restarts Traefik before import, then reopens read-only" {
  restore_fixture
  set_value '.timeoutSeconds=8'
  run_restore
  [ "$status" -eq 0 ]
  local closed infrastructure restart routes imported checks reopened reopened_config
  closed=$(awk '/^public-service-type ClusterIP$/ {print NR; exit}' "$MOCK_LOG")
  infrastructure=$(awk '/apply -f .*infrastructure.yml/ {print NR; exit}' "$MOCK_LOG")
  restart=$(awk '/rollout restart deployment\/traefik/ {print NR; exit}' "$MOCK_LOG")
  routes=$(awk '/create secret generic recipe-db-routes/ {print NR; exit}' "$MOCK_LOG")
  imported=$(awk '/exec -i restore-volume-.*tar -xpkf/ {print NR; exit}' "$MOCK_LOG")
  checks=$(awk '/smoke-verifier .* read-only .*private=true/ {print NR; exit}' "$MOCK_LOG")
  reopened=$(awk '/^public-service-patch LoadBalancer$/ {print NR; exit}' "$MOCK_LOG")
  reopened_config=$(awk '/^public-service-type LoadBalancer$/ {print NR; exit}' "$MOCK_LOG")
  [ -n "$closed" ] && [ -n "$infrastructure" ] && [ -n "$restart" ] && [ -n "$routes" ] \
    && [ -n "$imported" ] && [ -n "$checks" ] && [ -n "$reopened" ] && [ -n "$reopened_config" ]
  [ "$closed" -lt "$infrastructure" ] && [ "$infrastructure" -lt "$restart" ] \
    && [ "$restart" -lt "$routes" ] && [ "$routes" -lt "$imported" ]
  [ "$checks" -lt "$reopened" ]
  [ "$checks" -lt "$reopened_config" ]
  run ! grep -q '^public-service-patch ClusterIP$' "$MOCK_LOG"
  jq -e '.service.spec.type == "ClusterIP"' "$MOCK_LOG.infrastructure-helm-values"
  [ "$(cat "$MOCK_LOG.service-type")" = LoadBalancer ]
  jq -e '.status == "awaiting-signoff"' "$RESTORE_STATE/restore-state.json"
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

@test "restore does not import before Helm closes the public Service" {
  restore_fixture
  set_value '.timeoutSeconds=2'
  export MOCK_SERVICE_TYPE=LoadBalancer
  run_restore
  [ "$status" -ne 0 ]
  [[ $output == *"public Traefik ingress did not close"* ]]
  jq -e '.status == "recovery-required"' "$RESTORE_STATE/restore-state.json"
  run ! grep -Eq 'patch service traefik|exec -i restore-volume-' "$MOCK_LOG"
}

@test "restore does not import while the deployed Helm release can reopen ingress" {
  restore_fixture
  set_value '.timeoutSeconds=2'
  export MOCK_HELM_STALE=true
  run_restore
  [ "$status" -ne 0 ]
  [[ $output == *"public Traefik ingress did not close"* ]]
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
