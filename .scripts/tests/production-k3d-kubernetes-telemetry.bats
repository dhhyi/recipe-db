#!/usr/bin/env bats
# Test-local environment overrides are intentional; Bats supplies status and output.
# shellcheck disable=SC2030,SC2031,SC2153,SC2154

load production-k3d-setup

telemetry_release() {
  REAL_DOCKER=$(type -a -p docker | grep -v "^$FIXTURE_ROOT/" | head -1)
  set_value '.timeoutSeconds=10 | .volumes.prometheus="2Gi" | .volumes.grafana="256Mi" |
    .infrastructure.prometheus="prom/prometheus:v3.15.1" |
    .infrastructure.grafana="grafana/grafana:13.1.0" |
    .infrastructure.kubeStateMetrics="registry.k8s.io/kube-state-metrics/kube-state-metrics:v2.21.0"'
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
  output=
}

telemetry_rules() {
  jq -er '.[] | select(.metadata.name == "prometheus-config")
    | .data["kubernetes.rules.yml"]' manifests.json | yq -o=json '.' > rules.json
}

@test "Kubernetes collection has bounded resources, private ingress and read-only selected object permissions" {
  telemetry_release
  telemetry_render
  jq -e '
    [.[] | select(.kind == "Deployment" and .metadata.name == "kube-state-metrics")] as $ksm
    | ($ksm | length == 1)
    and ($ksm[0].spec.template.spec.serviceAccountName == "kube-state-metrics")
    and ($ksm[0].spec.template.spec.containers[0].resources.requests.cpu != null)
    and ($ksm[0].spec.template.spec.containers[0].resources.requests.memory != null)
    and ($ksm[0].spec.template.spec.containers[0].resources.limits.cpu != null)
    and ($ksm[0].spec.template.spec.containers[0].resources.limits.memory != null)
    and ($ksm[0].spec.template.spec.containers[1].args | index("--port=8082") != null)
    and ($ksm[0].spec.template.spec.containers[1].args | index("--telemetry-port=8083") != null)
    and all($ksm[0].spec.template.spec.containers[];
      any(.env[]; .name == "KUBE_FEATURE_WatchListClient" and .value == "false"))
    and all($ksm[0].spec.template.spec.containers[].ports[]; .name | length <= 15)
    and any(.[]; .kind == "Service" and .metadata.name == "kube-state-metrics"
      and .spec.type == "ClusterIP" and all(.spec.ports[]; .name | length <= 15))
    and any(.[]; .kind == "NetworkPolicy" and .metadata.name == "kube-state-metrics-ingress"
      and .spec.policyTypes == ["Ingress"]
      and .spec.ingress == [{
        from:[{podSelector:{matchLabels:{"app.kubernetes.io/name":"prometheus"}}}],
        ports:[{protocol:"TCP",port:8080},{protocol:"TCP",port:8081},
          {protocol:"TCP",port:8082},{protocol:"TCP",port:8083}]}])
    and all(.[] | select((.kind == "Role" or .kind == "ClusterRole")
      and (.metadata.name | startswith("kube-state-metrics"))) | .rules[];
      all(.verbs[]; . == "list" or . == "watch")
      and all(.resources[]; . == "services" or . == "endpointslices" or . == "pods"
        or . == "deployments" or . == "nodes")
      and (if .resources == ["endpointslices"] then .apiGroups == ["discovery.k8s.io"]
        elif .resources == ["deployments"] then .apiGroups == ["apps"]
        else .apiGroups == [""] end))
    and any(.[]; .kind == "ClusterRole" and .metadata.name == "kube-state-metrics-node-reader")
    and ([.[] | select(.kind == "Role" and .metadata.name == "kube-state-metrics-reader")
      | .metadata.namespace] | sort) == ["kube-system","recipe-db"]
    and all(.[] | select((.kind == "RoleBinding" or .kind == "ClusterRoleBinding")
      and (.metadata.name | startswith("kube-state-metrics")));
      .subjects == [{kind:"ServiceAccount",name:"kube-state-metrics",namespace:"recipe-db"}]
      and .roleRef.apiGroup == "rbac.authorization.k8s.io"
      and .roleRef.name == .metadata.name
      and .roleRef.kind == (if .kind == "RoleBinding" then "Role" else "ClusterRole" end))
  ' manifests.json
}

@test "public readiness timeline defaults to 24 hours with state text, gaps and inspection timestamps" {
  telemetry_release
  telemetry_render
  jq -er '.[] | select(.metadata.name == "grafana-dashboard-overview")
    | .data["overview.json"]' manifests.json > overview.json
  jq -e '
    .time.from == "now-24h" and .time.to == "now"
    and ([.panels[] | select(.type == "state-timeline")] | length == 1)
    and (.panels[] | select(.type == "state-timeline") |
      .gridPos.w == 24 and .gridPos.h >= 17
      and .options.showValue == "always"
      and .options.tooltip.mode != "none"
      and .options.spanNulls == false
      and ([.fieldConfig.defaults.mappings[] | .options[]?.text] | sort)
        == ["DOWN","UNKNOWN","UP"]
      and .targets[0].legendFormat == "{{display_name}}"
      and (.targets[0].expr | contains("by (display_name)") or contains("by(display_name)")))
    and all(.panels[]; (.targets // []) | all(.[];
      (.expr | contains("address=") | not)))
    and any(.panels[]; .type == "text" and
      (.options.content | contains("HTTP") and contains("Maintenance")
        and contains("30 seconds") and contains("monitoring stack")))
  ' overview.json
}

@test "expected service rows come from the configured inventory and optional authentication" {
  telemetry_release
  for enabled in true false; do
    if [[ $enabled == false ]]; then
      set_value 'del(.runtime.googleOAuthClientId, .volumes.redis, .infrastructure.oauth2Proxy,
        .infrastructure.redis, .secrets."google-oauth-client-secret", .secrets."oauth2-cookie-secret")'
    fi
    telemetry_render
    telemetry_rules
    jq -e --argjson enabled "$enabled" --slurpfile manifests manifests.json '
      [.groups[].rules[] | select(.record == "recipe_db:expected_service") | .labels.service_name] as $names
      | ([$manifests[0][] | select(.kind == "Deployment") | .metadata.name]
        + ["recipe-db-internal"] | sort) as $configured
      | all(["images","recipes","nats","typesense","browse-maintenance",
          "recipe-db-internal","prometheus","grafana","kube-state-metrics"][]; . as $name | $names | index($name))
      and (($names | index("redis") != null) == $enabled)
      and (($names | index("oauth2-proxy") != null) == $enabled)
      and all($names[]; . != "kube-dns" and . != "kubernetes")
      and ($names | unique | length) == ($names | length)
      and ($names | sort) == $configured
      and all(.groups[].rules[] | select(.record == "recipe_db:expected_service"); .expr == "vector(1)")
    ' rules.json
  done
}

@test "recording rules preserve UP DOWN UP, partial readiness, missing service and UNKNOWN" {
  telemetry_release
  telemetry_render
  telemetry_rules
  jq '.groups[].rules |= map(select(.record == "recipe_db:expected_service"
    or .record == "recipe_db:ready_endpoints" or .record == "recipe_db:service_readiness"))' \
    rules.json > state.rules.json
  jq -n '{
    rule_files:["/test/state.rules.json"], evaluation_interval:"30s",
    tests:[{
      interval:"30s",
      input_series:[
        {series:"recipe_db:kubernetes_collection_reliable{namespace=\"recipe-db\"}",values:"1 1 1 1 0 0"},
        {series:"kube_endpointslice_labels{job=\"kube-state-metrics\",namespace=\"recipe-db\",endpointslice=\"recipes-1\",label_kubernetes_io_service_name=\"recipes\"}",values:"1+0x5"},
        {series:"kube_service_info{job=\"kube-state-metrics\",namespace=\"recipe-db\",service=\"recipes\"}",values:"1 1 1 stale 1 1"},
        {series:"kube_endpointslice_endpoints{job=\"kube-state-metrics\",namespace=\"recipe-db\",endpointslice=\"recipes-1\",address=\"192.0.2.1\",ready=\"true\"}",values:"1 0 0 1 1 1"},
        {series:"kube_endpointslice_endpoints{job=\"kube-state-metrics\",namespace=\"recipe-db\",endpointslice=\"recipes-1\",address=\"192.0.2.3\",ready=\"\"}",values:"0 0 1 0 0 0"},
        {series:"kube_endpointslice_endpoints{job=\"kube-state-metrics\",namespace=\"recipe-db\",endpointslice=\"recipes-1\",address=\"192.0.2.2\",ready=\"false\"}",values:"1 1 1 stale 1 1"}
      ],
      promql_expr_test: ([{t:"0s",v:1},{t:"30s",v:0},{t:"1m",v:1},
          {t:"90s",v:0},{t:"2m",v:2},{t:"150s",v:2}] | map({
        expr:"recipe_db:service_readiness{service_name=\"recipes\"}",eval_time:.t,
        exp_samples:[{labels:"recipe_db:service_readiness{display_name=\"recipes\",namespace=\"recipe-db\",service_name=\"recipes\"}",value:.v}]
      }))
    }]
  }' > state.test.json
  run "$REAL_DOCKER" run --rm --network none --entrypoint /bin/promtool \
    --mount "type=bind,src=$PWD,dst=/test,readonly" \
    prom/prometheus:v3.15.1 test rules /test/state.test.json
  [ "$status" -eq 0 ]
}

@test "unavailable self metrics, stale collection and API errors never fabricate UP or zero" {
  telemetry_release
  telemetry_render
  telemetry_rules
  cp rules.json collection.rules.json
  jq -n '
    def series($name;$values): {series:$name,values:$values};
    ([
      series("up{job=\"kube-state-metrics\",scope=\"recipe-db\"}";"1+0x30"),
      series("up{job=\"kube-state-metrics-self\",scope=\"recipe-db\"}";"1+0x30"),
      series("process_start_time_seconds{job=\"kube-state-metrics-self\",scope=\"recipe-db\"}";"0+0x30"),
      series("up{job=\"kube-state-metrics\",scope=\"kube-system\"}";"1+0x30"),
      series("up{job=\"kube-state-metrics-self\",scope=\"kube-system\"}";"1+0x30"),
      series("process_start_time_seconds{job=\"kube-state-metrics-self\",scope=\"kube-system\"}";"0+0x30"),
      series("kube_endpointslice_labels{job=\"kube-state-metrics\",namespace=\"recipe-db\",endpointslice=\"recipes-1\",label_kubernetes_io_service_name=\"recipes\"}";"1+0x30"),
      series("kube_service_info{job=\"kube-state-metrics\",namespace=\"recipe-db\",service=\"recipes\"}";"1+0x30"),
      series("kube_endpointslice_endpoints{job=\"kube-state-metrics\",namespace=\"recipe-db\",endpointslice=\"recipes-1\",ready=\"true\"}";"1+0x30")
    ] + (["Deployment","EndpointSlice","Node","Pod","Service"] | map(. as $resource | [
      series("kube_state_metrics_list_total{job=\"kube-state-metrics-self\",scope=\"recipe-db\",result=\"success\",resource=\"*v1.\($resource)\"}";"2+0x30"),
      series("kube_state_metrics_watch_total{job=\"kube-state-metrics-self\",scope=\"recipe-db\",result=\"success\",resource=\"*v1.\($resource)\"}";"2+0x30")
    ]) | add)
    + (["Deployment","EndpointSlice","Pod","Service"] | map(. as $resource | [
      series("kube_state_metrics_list_total{job=\"kube-state-metrics-self\",scope=\"kube-system\",result=\"success\",resource=\"*v1.\($resource)\"}";"2+0x30"),
      series("kube_state_metrics_watch_total{job=\"kube-state-metrics-self\",scope=\"kube-system\",result=\"success\",resource=\"*v1.\($resource)\"}";"2+1x30")
    ]) | add)) as $base
    | {
      rule_files:["/test/collection.rules.json"],evaluation_interval:"30s",
      tests:([
        {name:"healthy",input:$base,t:"2m",v:1},
        {name:"missing-self",input:($base | map(select(.series | contains("kube-state-metrics-self") | not))),t:"2m",v:2},
        {name:"failed-scrape",input:($base | map(if .series == "up{job=\"kube-state-metrics\",scope=\"recipe-db\"}" then .values="1 1 1 0+0x27" else . end)),t:"2m",v:2},
        {name:"stale-scrape",input:($base | map(if .series == "up{job=\"kube-state-metrics\",scope=\"recipe-db\"}" then .values="1 1 stale" else . end)),t:"2m",v:2},
        {name:"list-error",input:($base + [series("kube_state_metrics_list_total{job=\"kube-state-metrics-self\",scope=\"recipe-db\",result=\"error\",resource=\"*v1.Service\"}";"0 0 1+0x28")]),t:"2m",v:2},
        {name:"watch-error",input:($base + [series("kube_state_metrics_watch_total{job=\"kube-state-metrics-self\",scope=\"recipe-db\",result=\"error\",resource=\"*v1.EndpointSlice\"}";"0 0 1+0x28")]),t:"2m",v:2},
        {name:"first-list-error",input:($base + [series("kube_state_metrics_list_total{job=\"kube-state-metrics-self\",scope=\"recipe-db\",result=\"error\",resource=\"*v1.Service\"}";"_ _ 1+0x28")]),t:"2m",v:2},
        {name:"first-watch-error",input:($base + [series("kube_state_metrics_watch_total{job=\"kube-state-metrics-self\",scope=\"recipe-db\",result=\"error\",resource=\"*v1.EndpointSlice\"}";"_ _ 1+0x28")]),t:"2m",v:2},
        {name:"old-first-list-error",input:($base + [series("kube_state_metrics_list_total{job=\"kube-state-metrics-self\",scope=\"recipe-db\",result=\"error\",resource=\"*v1.Service\"}";"_ _ 1+0x28")]),t:"8m",v:1},
        {name:"old-first-watch-error",input:($base + [series("kube_state_metrics_watch_total{job=\"kube-state-metrics-self\",scope=\"recipe-db\",result=\"error\",resource=\"*v1.EndpointSlice\"}";"_ _ 1+0x28")]),t:"8m",v:1},
        {name:"error-counter-after-restart",input:(($base | map(if .series == "process_start_time_seconds{job=\"kube-state-metrics-self\",scope=\"recipe-db\"}" then .values="0+0x13 420+0x16" else . end)) + [series("kube_state_metrics_list_total{job=\"kube-state-metrics-self\",scope=\"recipe-db\",result=\"error\",resource=\"*v1.Service\"}";"1+0x30")]),t:"8m",v:2},
        {name:"unobserved-resource",input:($base | map(select(.series | contains("resource=\"*v1.Service\"") | not))),t:"2m",v:2},
        {name:"expired-watch-freshness",input:$base,t:"13m",v:2}
      ] | map({
        name:.name,interval:"30s",input_series:.input,
        promql_expr_test:[{
          expr:"recipe_db:service_readiness{service_name=\"recipes\"}",eval_time:.t,
          exp_samples:[{labels:"recipe_db:service_readiness{display_name=\"recipes\",namespace=\"recipe-db\",service_name=\"recipes\"}",value:.v}]
        }]
      }))
    }' > collection.test.json
  run "$REAL_DOCKER" run --rm --network none --entrypoint /bin/promtool \
    --mount "type=bind,src=$PWD,dst=/test,readonly" \
    prom/prometheus:v3.15.1 test rules /test/collection.test.json
  [ "$status" -eq 0 ]
}
