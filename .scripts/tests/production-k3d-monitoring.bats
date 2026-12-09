#!/usr/bin/env bats
# Test-local environment overrides are intentional; Bats supplies status and output.
# shellcheck disable=SC2030,SC2031,SC2153,SC2154

load production-k3d-setup

monitoring_release() {
  set_value '.timeoutSeconds=10 | .volumes.prometheus="2Gi" | .volumes.grafana="256Mi" |
    .infrastructure.prometheus="prom/prometheus:v3.15.1" |
    .infrastructure.grafana="grafana/grafana:13.1.0"'
  mkdir monitoring
  cp "$BATS_TEST_DIRNAME/../../monitoring/"* monitoring/
  cp "$BATS_TEST_DIRNAME/../templates/"{kubernetes-template.yml,kubernetes.lib.yml,traefik-template.yml,browse-maintenance-template.lib.yml,service-template.lib.yml} .scripts/templates/
  export REAL_YTT
  REAL_YTT=$(mise which ytt)
  mv bin/ytt bin/ytt-double
  cat > bin/ytt << 'EOF'
#!/usr/bin/env bash
if [[ $* == *kubernetes-template.yml* ]]; then
  exec "$REAL_YTT" "$@"
fi
exec "$(dirname "$0")/ytt-double" "$@"
EOF
  chmod +x bin/ytt
}

@test "monitoring redeployment preserves the administrator credential and recreates the public share" {
  monitoring_release
  run bash .scripts/production-k3d.sh deploy "$VALUES" "$ARTIFACT"
  [ "$status" -eq 0 ]
  run bash .scripts/production-k3d.sh deploy "$VALUES" "$ARTIFACT"
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$MOCK_LOG.grafana-key-checksums")" -eq 2 ]
  [ "$(sort -u "$MOCK_LOG.grafana-key-checksums" | wc -l)" -eq 1 ]
  [ "$(grep -c 'apply -f .*grafana-public-share.yml' "$MOCK_LOG")" -eq 2 ]
  grep -q 'delete job grafana-public-share' "$MOCK_LOG"
  [ "$(grep -c 'wait --for=condition=complete job/grafana-public-share' "$MOCK_LOG")" -eq 2 ]
  awk '/rollout status deployment\/grafana/ {ready=NR}
    /apply -f .*grafana-public-share.yml/ {if (!ready || ready >= NR) exit 1; ready=0; shares++}
    END {if (shares != 2) exit 1}' "$MOCK_LOG"
}

@test "monitoring provisioning failure is not reported as a successful deployment" {
  monitoring_release
  export MOCK_GRAFANA_SHARE_FAIL=true
  run bash .scripts/production-k3d.sh deploy "$VALUES" "$ARTIFACT"
  [ "$status" -ne 0 ]
  [[ $output == *"monitoring public-share provisioning failed"* ]]
}

@test "monitoring deployment rejects unowned or invalid persisted administrator credentials" {
  monitoring_release
  for fault in owner credential; do
    jq -n --arg fault "$fault" '{
      metadata:{namespace:"recipe-db",labels:{"app.kubernetes.io/part-of":
        (if $fault == "owner" then "foreign" else "recipe-db" end)}},
      data:{"grafana-admin-password":"not-base64"}}' > "$MOCK_LOG.runtime-secret"
    run bash .scripts/production-k3d.sh deploy "$VALUES" "$ARTIFACT"
    [ "$status" -ne 0 ]
    if [[ $fault == owner ]]; then
      [[ $output == *"unowned"* ]]
    else
      [[ $output == *"administrator credential is invalid"* ]]
    fi
    [[ $output != *"not-base64"* ]]
  done
  run ! grep -q 'create secret generic recipe-db-runtime' "$MOCK_LOG"
}

@test "monitoring release refuses missing provisioning inputs before connecting" {
  monitoring_release
  rm monitoring/prometheus.yml
  run bash .scripts/production-k3d.sh render "$VALUES" "$ARTIFACT"
  [ "$status" -ne 0 ]
  [[ $output == *"monitoring release input is missing or empty: prometheus.yml"* ]]
  run ! grep -Eq '^(kubectl|k3d|docker)' "$MOCK_LOG"
}
