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

@test "Prometheus scrapes Traefik exactly once through its private service" {
  yq -o=json '.' "$BATS_TEST_DIRNAME/../../monitoring/prometheus.yml" | jq -e '
    [.scrape_configs[] | select(.job_name == "traefik")] as $jobs
    | ($jobs | length == 1)
    and $jobs[0].static_configs == [{targets:["traefik-metrics.kube-system.svc.cluster.local:9100"]}]
    and ([.scrape_configs[].static_configs[]?.targets[]?
      | select(. == "traefik-metrics.kube-system.svc.cluster.local:9100")] | length == 1)
  '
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

@test "changing Prometheus configuration changes its deployed pod checksum" {
  monitoring_release
  mv bin/kubectl bin/kubectl-double
  cat > bin/kubectl << 'EOF'
#!/usr/bin/env bash
if [[ $* == *"apply -f "*application.yml ]]; then
  yq -r 'select(.kind == "Deployment" and .metadata.name == "prometheus") |
    .spec.template.metadata.annotations."recipe-db/secrets-checksum"' "${@: -1}" >> "$MOCK_LOG.prometheus-checksums"
fi
exec "$(dirname "$0")/kubectl-double" "$@"
EOF
  chmod +x bin/kubectl
  run bash .scripts/production-k3d.sh deploy "$VALUES" "$ARTIFACT"
  [ "$status" -eq 0 ]
  printf '\n# changed scrape configuration\n' >> monitoring/prometheus.yml
  run bash .scripts/production-k3d.sh deploy "$VALUES" "$ARTIFACT"
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$MOCK_LOG.prometheus-checksums")" -eq 2 ]
  [ "$(grep -Ec '^[0-9a-f]{64}$' "$MOCK_LOG.prometheus-checksums")" -eq 2 ]
  [ "$(sort -u "$MOCK_LOG.prometheus-checksums" | wc -l)" -eq 2 ]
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

@test "Traefik dashboard is provisioned privately from the release and older releases still render" {
  monitoring_release
  run bash .scripts/production-k3d.sh render "$VALUES" "$ARTIFACT"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | yq -o=json -I=0 '.' | jq -s --rawfile dashboard monitoring/traefik.json -e '
    any(.[]; .kind == "ConfigMap" and .metadata.name == "grafana-dashboard-traefik"
      and .data["traefik.json"] == $dashboard
      and (.data["traefik.json"] | fromjson | .editable == true))
    and any(.[]; .kind == "Deployment" and .metadata.name == "grafana"
      and any(.spec.template.spec.containers[0].volumeMounts[];
        .name == "grafana-dashboard-traefik" and .mountPath == "/var/lib/grafana/dashboards/traefik")
      and any(.spec.template.spec.volumes[];
        .name == "grafana-dashboard-traefik" and .configMap.name == "grafana-dashboard-traefik"))
    and all(.[] | select(.kind == "Job" and .metadata.name == "grafana-public-share");
      (.spec.template.spec.containers[0].args | tostring | contains("recipe-db-traefik") | not))
  '
  rm monitoring/traefik.json
  jq 'del(.panels[] | select(.id == 6))' monitoring/overview.json > old-overview.json
  mv old-overview.json monitoring/overview.json
  run bash .scripts/production-k3d.sh render "$VALUES" "$ARTIFACT"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | yq -o=json -I=0 '.' | jq -s -e '
    all(.[]; .metadata.name != "grafana-dashboard-traefik")
    and all(.[] | select(.kind == "Deployment" and .metadata.name == "grafana");
      all(.spec.template.spec.volumes[]; .name != "grafana-dashboard-traefik"))
  '
}

@test "public overview refreshes and aggregates scrape status without exposing instance labels" {
  jq -e '.refresh == "1m" and any(.panels[]; .title == "Recent scrape success" and
    .targets[0].expr == "min by (job) (up{job=~\"prometheus|grafana\"})")' "$BATS_TEST_DIRNAME/../../monitoring/overview.json"
}

@test "new releases reject an exported overview with substituted entrypoints" {
  monitoring_release
  cp monitoring/overview.json original-overview.json
  for substitution in sub gsub; do
    jq --arg substitution "$substitution" '(.panels[] | select(.id == 6) | .targets[0].expr) |=
      if $substitution == "sub" then sub("__PUBLIC_ENTRYPOINTS__"; "web")
      else gsub("__PUBLIC_ENTRYPOINTS__"; "web") end' original-overview.json > monitoring/overview.json
    run bash .scripts/production-k3d.sh render "$VALUES" "$ARTIFACT"
    [ "$status" -ne 0 ]
    [[ $output == *"monitoring overview must retain both public entrypoint markers"* ]]
  done
  run ! grep -Eq '^(kubectl|k3d|docker)' "$MOCK_LOG"
}

@test "target-specific traffic and dashboard edit policies are rendered" {
  set -o pipefail
  monitoring_release
  run bash .scripts/production-k3d.sh render "$VALUES" "$ARTIFACT"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | yq -o=json -I=0 '.' | jq -s -e '
    any(.[]; .kind == "ConfigMap" and .metadata.name == "grafana-dashboard-overview"
      and (.data["overview.json"] | fromjson | .panels[] | select(.id == 6) |
        .targets[0].expr | split("entrypoint=~\"web\"") | length == 3))'
  printf '%s\n' "$output" | yq -o=json -I=0 '.' \
    | jq -sr '[.[] | select(.kind == "ConfigMap" and .metadata.name == "grafana-dashboards") |
      .data["dashboards.yml"]] | if length == 1 then .[0] else error("missing provider") end' \
    | yq -o=json '.' | jq -e '.providers | length == 1 and .[0].allowUiUpdates == true'
  set_value '.target="pi" | .cluster="recipe-db-pi" | .context="explicit-pi" |
    .origin="https://recipes.example.org" | .storageClass="recipe-db-retained" |
    .https={hostname:"recipes.example.org"} |
    .piStorage={node:"recipe-db-pi",expectedRootUuid:"02f61d5e-92cb-4f9c-a781-099d97795020",dataRoot:"/srv/recipe-db"} |
    .secrets."acme-account-email"=(.secrets."auth-accounts.json" | sub("auth-accounts.json$"; "acme-account-email")) |
    del(.runtime.googleOAuthClientId, .volumes.redis, .infrastructure.oauth2Proxy,
      .infrastructure.redis, .secrets."google-oauth-client-secret", .secrets."oauth2-cookie-secret")'
  run bash .scripts/production-k3d.sh render "$VALUES" "$ARTIFACT"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | yq -o=json -I=0 '.' | jq -s -e '
    any(.[]; .kind == "ConfigMap" and .metadata.name == "grafana-dashboard-overview"
      and (.data["overview.json"] | fromjson | .panels[] | select(.id == 6) |
        .targets[0].expr | split("entrypoint=~\"websecure|public-http\"") | length == 3))'
  printf '%s\n' "$output" | yq -o=json -I=0 '.' \
    | jq -sr '[.[] | select(.kind == "ConfigMap" and .metadata.name == "grafana-dashboards") |
      .data["dashboards.yml"]] | if length == 1 then .[0] else error("missing provider") end' \
    | yq -o=json '.' | jq -e '.providers | length == 1 and .[0].allowUiUpdates == false'
}
