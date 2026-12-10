#!/usr/bin/env bats
# Test-local environment overrides are intentional; Bats supplies status and output.
# shellcheck disable=SC2030,SC2031,SC2153,SC2154

load production-k3d-setup

telemetry_release() {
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

telemetry_render() {
  run bash .scripts/production-k3d.sh render "$VALUES" "$ARTIFACT"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | yq -o=json -I=0 '.' | jq -s '.' > manifests.json
}

@test "Kubernetes collection has bounded resources, private ingress and read-only selected object permissions" {
  telemetry_release
  telemetry_render
  jq -e '
    [.[] | select(.kind == "Deployment" and .metadata.name == "kube-state-metrics")] as $ksm
    | ($ksm | length == 1)
    and ($ksm[0].spec.template.spec.serviceAccountName == "kube-state-metrics")
    and ($ksm[0].spec.template.spec.containers[0].resources.requests.cpu != null)
    and ($ksm[0].spec.template.spec.containers[0].resources.limits.memory != null)
    and any(.[]; .kind == "Service" and .metadata.name == "kube-state-metrics"
      and .spec.type == "ClusterIP")
    and any(.[]; .kind == "NetworkPolicy" and .metadata.name == "kube-state-metrics"
      and .spec.podSelector.matchLabels["app.kubernetes.io/name"] == "kube-state-metrics"
      and .spec.policyTypes == ["Ingress"])
    and all(.[] | select((.kind == "Role" or .kind == "ClusterRole")
      and .metadata.name == "kube-state-metrics") | .rules[];
      all(.verbs[]; . == "list" or . == "watch")
      and all(.resources[]; . == "services" or . == "endpointslices" or . == "pods"
        or . == "deployments" or . == "nodes"))
    and any(.[]; .kind == "ClusterRole" and .metadata.name == "kube-state-metrics")
  ' manifests.json
}
