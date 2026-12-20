#!/usr/bin/env bats
# Test-local environment overrides are intentional; MOCK_LOG comes from test_helper.
# shellcheck disable=SC2030,SC2031,SC2153

load production-k3d-setup
load production-k3d-restore-setup

@test "restore does not import before Helm closes the public Service" {
  restore_fixture
  set_value '.timeoutSeconds=2'
  export MOCK_SERVICE_TYPE=LoadBalancer
  run_restore
  [ "$status" -ne 0 ]
  [[ $output == *"public Traefik ingress did not close"* ]]
  jq -e '.status == "recovery-required"' "$RESTORE_STATE/restore-state.json"
  grep -q '^public-service-patch ClusterIP$' "$MOCK_LOG"
  run ! grep -q 'exec -i restore-volume-' "$MOCK_LOG"
}

@test "restore does not import while the deployed Helm release can reopen ingress" {
  restore_fixture
  set_value '.timeoutSeconds=2'
  export MOCK_HELM_STALE=true
  run_restore
  [ "$status" -ne 0 ]
  [[ $output == *"public Traefik ingress did not close"* ]]
  jq -e '.status == "recovery-required"' "$RESTORE_STATE/restore-state.json"
  grep -q '^public-service-patch ClusterIP$' "$MOCK_LOG"
  grep -q 'rollout restart deployment/traefik' "$MOCK_LOG"
  run ! grep -q 'exec -i restore-volume-' "$MOCK_LOG"
}

@test "restore reasserts the barrier if Helm reopens ingress during convergence" {
  restore_fixture
  set_value '.timeoutSeconds=8'
  export MOCK_HELM_DRIFT_ONCE=true
  run_restore
  [ "$status" -eq 0 ]
  [ -f "$MOCK_LOG.helm-drifted" ]
  local reclosed restarted imported
  reclosed=$(awk '/^public-service-patch ClusterIP$/ && ++n == 2 {print NR; exit}' "$MOCK_LOG")
  restarted=$(awk -v start="$reclosed" 'NR > start && /rollout restart deployment\/traefik/ {print NR; exit}' "$MOCK_LOG")
  imported=$(awk '/exec -i restore-volume-.*tar -xpkf/ {print NR; exit}' "$MOCK_LOG")
  [ -n "$reclosed" ] && [ -n "$restarted" ] && [ -n "$imported" ]
  [ "$reclosed" -lt "$restarted" ] && [ "$restarted" -lt "$imported" ]
  jq -e '.status == "awaiting-signoff"' "$RESTORE_STATE/restore-state.json"
}

@test "restore restarts Traefik if reasserting the drifted barrier fails" {
  restore_fixture
  set_value '.timeoutSeconds=8'
  export MOCK_HELM_DRIFT_ONCE=true MOCK_DRIFT_PATCH_FAIL_ONCE=true
  run_restore
  [ "$status" -ne 0 ]
  local failed restarted cleanup
  failed=$(awk '/^public-service-patch-failed ClusterIP$/ {print NR; exit}' "$MOCK_LOG")
  restarted=$(awk -v start="$failed" 'NR > start && /rollout restart deployment\/traefik/ {print NR; exit}' "$MOCK_LOG")
  cleanup=$(awk -v start="$failed" 'NR > start && /^public-service-patch ClusterIP$/ {print NR; exit}' "$MOCK_LOG")
  [ -n "$failed" ] && [ -n "$restarted" ] && [ -n "$cleanup" ]
  [ "$failed" -lt "$restarted" ] && [ "$restarted" -lt "$cleanup" ]
  run ! grep -q 'exec -i restore-volume-' "$MOCK_LOG"
}

@test "restore rejects a completed Helm release from an earlier ingress transition" {
  restore_fixture
  set_value '.timeoutSeconds=2'
  export MOCK_HELM_CONFIG_STALE=true
  run_restore
  [ "$status" -ne 0 ]
  [[ $output == *"public Traefik ingress did not close"* ]]
  [ "$(cat "$MOCK_LOG.service-type")" = ClusterIP ]
  jq -e '.status == "recovery-required"' "$RESTORE_STATE/restore-state.json"
  run ! grep -q 'exec -i restore-volume-' "$MOCK_LOG"
}
