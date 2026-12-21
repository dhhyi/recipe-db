#!/usr/bin/env bats
# Test-local environment overrides are intentional; MOCK_LOG comes from test_helper.
# shellcheck disable=SC2030,SC2031,SC2153

load production-k3d-setup
load production-k3d-restore-setup

@test "restore rejects a stale ClusterIP release with load-balancer-only settings" {
  restore_fixture
  set_value '.timeoutSeconds=2'
  export MOCK_HELM_EXTRA_STALE=true
  run_restore
  [ "$status" -ne 0 ]
  [[ $output == *"public Traefik ingress did not close"* ]]
  [ "$(cat "$MOCK_LOG.service-type")" = ClusterIP ]
  run ! grep -q 'exec -i restore-volume-' "$MOCK_LOG"
}

@test "restore closes ingress even if Helm configuration cannot be applied" {
  restore_fixture
  export MOCK_INGRESS_CONFIG_APPLY_FAIL=true
  run_restore
  [ "$status" -ne 0 ]
  [[ $output == *"Traefik public ingress type could not be changed"* ]]
  [[ $output == *"cannot prevent Helm from reopening public ingress; isolate it immediately"* ]]
  [ "$(cat "$MOCK_LOG.service-type")" = ClusterIP ]
  grep -q 'rollout restart deployment/traefik' "$MOCK_LOG"
  run ! grep -q 'create secret generic recipe-db-routes' "$MOCK_LOG"
  run ! grep -q 'exec -i restore-volume-' "$MOCK_LOG"
}

@test "restore closes ingress when Helm configuration cannot be read" {
  restore_fixture
  export MOCK_HELM_READ_FAIL=true
  run_restore
  [ "$status" -ne 0 ]
  [[ $output == *"cannot read the installed Traefik HelmChartConfig"* ]]
  [ "$(cat "$MOCK_LOG.service-type")" = ClusterIP ]
  grep -q 'rollout restart deployment/traefik' "$MOCK_LOG"
  run ! grep -q 'exec -i restore-volume-' "$MOCK_LOG"
}

@test "restore retains recovery state when the Service type patch fails" {
  restore_fixture
  export MOCK_SERVICE_TYPE_PATCH_FAIL=true
  run_restore
  [ "$status" -ne 0 ]
  [[ $output == *"Traefik public Service type could not be changed"* ]]
  grep -q 'rollout restart deployment/traefik' "$MOCK_LOG"
  jq -e '.status == "recovery-required"' "$RESTORE_STATE/restore-state.json"
  run ! grep -q 'exec -i restore-volume-' "$MOCK_LOG"
}

@test "restore does not create routes when Helm and Service closure both fail" {
  restore_fixture
  export MOCK_INGRESS_CONFIG_APPLY_FAIL=true MOCK_SERVICE_TYPE_PATCH_FAIL=true
  run_restore
  [ "$status" -ne 0 ]
  [[ $output == *"could not close public ingress; isolate it immediately"* ]]
  grep -q 'rollout restart deployment/traefik' "$MOCK_LOG"
  run ! grep -q 'create secret generic recipe-db-routes' "$MOCK_LOG"
}
