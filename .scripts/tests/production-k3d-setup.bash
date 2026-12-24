# Test-local environment overrides are intentional; MOCK_LOG comes from test_helper.
# shellcheck disable=SC2030,SC2031,SC2153

load test_helper

restore_public_ingress_closed() {
  [[ -f $MOCK_LOG.service-type ]] \
    && [[ $(cat "$MOCK_LOG.service-type") == ClusterIP ]]
}

setup() {
  unset MOCK_WEB_ROUTES
  setup_fixture production-k3d.sh
  export FIXTURE_ROOT
  export MISE_TRUSTED_CONFIG_PATHS="$FIXTURE_ROOT"
  mkdir -p .scripts/lib .scripts/templates message-bus browse-maintenance oauth2-proxy design
  cp "$BATS_TEST_DIRNAME/../templates/storage-version-gate.sh.ytt" .scripts/templates/
  cp "$BATS_TEST_DIRNAME/../templates/storage-version-sidecar.sh.ytt" .scripts/templates/
  cp "$BATS_TEST_DIRNAME/../lib/production-config.sh" .scripts/lib/
  cp "$BATS_TEST_DIRNAME/../lib/cluster-operation-lock.sh" .scripts/lib/
  cp "$BATS_TEST_DIRNAME/../lib/production-storage.sh" .scripts/lib/
  cp "$BATS_TEST_DIRNAME/../lib/production-restore.sh" .scripts/lib/
  cp "$BATS_TEST_DIRNAME/../lib/production-restore-backup.sh" .scripts/lib/
  cp "$BATS_TEST_DIRNAME/../lib/production-recovery.sh" .scripts/lib/
  cp "$BATS_TEST_DIRNAME/../lib/release-data-cache.sh" .scripts/lib/
  cp "$BATS_TEST_DIRNAME/../validate-production-image-index.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../validate-backup-snapshot.py" .scripts/
  cp "$BATS_TEST_DIRNAME/../write-backup-archive.py" .scripts/
  cat > .scripts/lib/smoke-kubernetes.sh << 'EOF'
smoke_verifier_run() {
  printf 'smoke-verifier %s %s %s private=%s\n' "$1" "$2" "$3" \
    "${smoke_verifier_private_ingress:-false}" >> "$MOCK_LOG"
  jq -e 'has("smokeTest")' "$1" > /dev/null || return 2
  if [[ ${smoke_verifier_private_ingress:-false} != true ]]; then
    [[ ${MOCK_RESTORE_POST_ROUTE_FAIL:-false} != true ]] || return 1
    if [[ ${MOCK_RESTORE_POST_ROUTE_TRANSIENT:-false} == true &&
      ! -e $MOCK_LOG.post-route-transient ]]; then
      touch "$MOCK_LOG.post-route-transient"
      return 1
    fi
  fi
  [[ ${MOCK_RESTORE_READ_FAIL:-false} != true &&
    ${MOCK_RESTORE_HTTP_FAIL:-false} != true ]] || return 1
  if [[ ${MOCK_RESTORE_PAUSE_READS:-false} == true ]]; then
    touch "$MOCK_LOG.reads-paused"
    sleep 2
  fi
  printf 'job\tsmoke-000000000000000000000001\n' \
    >> "$smoke_verifier_resources_file"
}
smoke_verifier_cleanup_retained() {
  printf 'smoke-verifier-cleanup\n' >> "$MOCK_LOG"
  : > "$smoke_verifier_resources_file"
}
EOF
  use_mise_tools
  setup_mock_bin
  printf 'service:\n  spec:\n    type: LoadBalancer\n' > "$MOCK_LOG.helm-values"
  cp "$BATS_TEST_DIRNAME/production-k3d-transition-double.bash" bin/transition-double.bash
  export MOCK_TRANSITION_DOUBLE="$FIXTURE_ROOT/bin/transition-double.bash"
  export XDG_CACHE_HOME="$BATS_TEST_TMPDIR/cache"
  export VALUES="$FIXTURE_ROOT/values.yaml"
  export ARTIFACT="ghcr.io/dhhyi/recipe-db-releases@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  export MOCK_FOREIGN=false MOCK_BAD_NODES=false MOCK_LOCK=false MOCK_ROLLOUT=false MOCK_SHAPE=false MOCK_SECRET_ERROR=false
  export MOCK_ABSENT=false MOCK_MEMORY=17179869184 MOCK_PUBLIC=false
  export MOCK_FOREIGN_NAMESPACE=false MOCK_FOREIGN_HELM=false MOCK_HELM_PENDING=false MOCK_HELM_DELAYED=false
  export MOCK_LOCK_OWNER_CHANGE=false
  export MOCK_INCOMPLETE_INDEX=false
  export MOCK_STALE_ROUTES=false
  export MOCK_LAN=false MOCK_NODEPORT=false MOCK_EXTERNAL_IP=false MOCK_SERVICE_TYPE=auto MOCK_ALLOCATE_NODEPORT=false
  export MOCK_HTTPS=false MOCK_FOREIGN_ACME=false MOCK_TARGET_DRIFT=false MOCK_PROTOCOL_DRIFT=false
  export MOCK_FOREIGN_ACME_CONTACT=false
  export MOCK_BACKUP=false MOCK_RELEASE_LIFECYCLE=false MOCK_CLEANUP_FAIL=false MOCK_RECOVERY_FAIL=false MOCK_COPY_FAIL=false
  export MOCK_MIGRATIONS=false
  export MOCK_MULTI_MIGRATIONS=false
  export MOCK_MISSING_MIGRATION=false
  export MOCK_COMPLETED_MIGRATION=false
  export MOCK_FAILED_MIGRATION=false
  export MOCK_MIGRATION_RESULT_JOB=
  export MOCK_MIGRATION_CLAIM_HELD=false
  export MOCK_UNSAFE_MIGRATION=false
  export MOCK_STORAGE_VERSIONS='{"recipes":1,"images":1,"ratings":1,"inspirations":1,"tags":1}'
  export MOCK_VERSION_PROBE_FAIL=false
  export MOCK_RELEASE_RECIPES_ROLLOUT_FAIL=false
  export MOCK_RESTORE=false
  export MOCK_RESTORE_IMAGE_JSON=
  export MOCK_RESTORE_IMAGE_PULL_FAIL=false
  jq -n --arg root "$FIXTURE_ROOT" '{
    target:"local",cluster:"recipe-db-rehearsal",context:"k3d-recipe-db-rehearsal",
    namespace:"recipe-db",origin:"http://127.0.0.1:8080",httpPort:8080,apiPort:6445,
    timeoutSeconds:600,storageClass:"local-path",
    volumes:{recipes:"1Gi",images:"1Gi",ratings:"1Gi",inspirations:"1Gi",
      "image-inline":"256Mi","link-extract":"256Mi",nats:"1Gi",typesense:"1Gi",search:"1Gi",redis:"1Gi",tags:"256Mi"},
    resources:{requests:{cpu:"25m",memory:"32Mi"},limits:{memory:"512Mi"}},
    infrastructure:{traefik:"traefik:v3.7.16@sha256:1336e85aaed293bd63d005086e0dd013b04078b26aaeb1c18b26a2f928af7e65",nats:"nats:2.11.0",typesense:"typesense/typesense:30.0",
      maintenance:"nginx:1.28",oauth2Proxy:"quay.io/oauth2-proxy/oauth2-proxy:v7.9.0",redis:"redis:8.0"},
    runtime:{googleOAuthClientId:"explicit.apps.googleusercontent.com",trustedIssuer:"https://accounts.google.com"},
    secrets:{"auth-accounts.json":($root+"/auth-accounts.json"),
      "google-oauth-client-secret":($root+"/google-oauth-client-secret"),
      "oauth2-cookie-secret":($root+"/oauth2-cookie-secret")}
  }' > "$VALUES"
  case "$BATS_TEST_FILENAME" in
    *production-k3d-backup* | *production-k3d-transition-recovery* | \
      *production-k3d-restore-status*)
      jq '.timeoutSeconds=10' "$VALUES" > values.next
      mv values.next "$VALUES"
      ;;
  esac
  printf '{"anonymous":{"role":"anonymous"},"tokens":[],"googleAccounts":{}}\n' > auth-accounts.json
  printf 'acme@example.org\n' > acme-account-email
  printf 'private-oauth-client-value-for-tests' > google-oauth-client-secret
  printf 'MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=' > oauth2-cookie-secret
  cat > .scripts/lib/project-metadata.sh << 'EOF'
  project_metadata_to_jsonl() {
    if [[ ${MOCK_HISTORICAL_STORAGE_VERSION:-false} == true ]]; then
      cat << 'JSONL' > "$2"
{"name":"recipes","backupRole":"authoritative-read-only","storageVersion":{"value":3}}
{"name":"images","backupRole":"authoritative-read-only","storageVersion":2}
{"name":"ratings","backupRole":"cleanup-participant","storageVersion":1}
{"name":"inspirations","backupRole":"cleanup-participant","storageVersion":1}
{"name":"tags","backupRole":"cleanup-participant","storageVersion":2}
JSONL
    elif [[ $MOCK_MULTI_MIGRATIONS == true ]]; then
      cat << 'JSONL' > "$2"
{"name":"recipes","backupRole":"authoritative-read-only","storageVersion":3}
{"name":"images","backupRole":"authoritative-read-only","storageVersion":2}
{"name":"ratings","backupRole":"cleanup-participant","storageVersion":1}
{"name":"inspirations","backupRole":"cleanup-participant","storageVersion":1}
{"name":"tags","backupRole":"cleanup-participant","storageVersion":2}
JSONL
    elif [[ $MOCK_MIGRATIONS == true ]]; then
      cat << 'JSONL' > "$2"
  {"name":"recipes","backupRole":"authoritative-read-only","storageVersion":1}
  {"name":"images","backupRole":"authoritative-read-only","storageVersion":2}
  {"name":"ratings","backupRole":"cleanup-participant","storageVersion":1}
  {"name":"inspirations","backupRole":"cleanup-participant","storageVersion":1}
  {"name":"tags","backupRole":"cleanup-participant","storageVersion":1}
JSONL
    else
      cat << 'JSONL' > "$2"
  {"name":"recipes","backupRole":"authoritative-read-only","storageVersion":1}
  {"name":"images","backupRole":"cleanup-participant","storageVersion":1}
  {"name":"ratings","backupRole":"cleanup-participant","storageVersion":1}
  {"name":"inspirations","backupRole":"cleanup-participant","storageVersion":1}
  {"name":"tags","backupRole":"cleanup-participant","storageVersion":1}
JSONL
    fi
  }
application_project_metadata_to_jsonl() {
  if [[ $MOCK_BACKUP = true || $MOCK_RELEASE_LIFECYCLE = true || $MOCK_RESTORE = true ]]; then
    printf '%s\n' \
      '{"name":"recipes","category":"backend","backupRole":"authoritative-read-only","storageVersion":1,"devcontainer":{"ports":[8081],"environment":{}},"traefik":{"labels":{"http":{"services":{"recipe-db-recipes":{"loadBalancer":{}}},"routers":{"recipes-public":{"entrypoints":"web"}}}}}}' \
      '{"name":"images","category":"backend","backupRole":"cleanup-participant","backupCompact":true,"storageVersion":1,"devcontainer":{"ports":[8082],"environment":{}},"traefik":{"labels":{"http":{"services":{"recipe-db-images":{"loadBalancer":{}}},"routers":{"images-public":{"entrypoints":"web"}}}}}}' \
      '{"name":"tags","category":"backend","backupRole":"cleanup-participant","storageVersion":1,"devcontainer":{"ports":[8090],"environment":{}}}' \
      '{"name":"search","category":"backend","backupRole":"derived-stateless","devcontainer":{"ports":[3000],"environment":{}}}' \
      '{"name":"browse","category":"frontend","devcontainer":{"ports":[3000],"environment":{}}}' \
      > "$2"
    if [[ ${MOCK_WEB_ROUTES:-false} == true && ${MOCK_STARTUP_GROUPS:-false} != true ]]; then
      printf '%s\n' \
        '{"name":"graphql","category":"api","backupRole":"derived-stateless","devcontainer":{"ports":[4000],"environment":{}},"traefik":{"labels":{"http":{"services":{"recipe-db-graphql":{"loadBalancer":{}}},"routers":{"graphql":{"entrypoints":"web"},"graphql-bearer":{"entrypoints":"web"}}}}}}' \
        >> "$2"
    fi
    if [[ ${MOCK_STARTUP_GROUPS:-false} == true ]]; then
      jq -c 'if .name == "search" then .category = "api" else . end |
        .startupGroup = (if .name == "search" then "projection"
        elif .name == "browse" then "gateway" else "backend" end)' "$2" > "$2.next"
      printf '%s\n' '{"name":"graphql","category":"api","startupGroup":"gateway","backupRole":"derived-stateless","devcontainer":{"ports":[4000],"environment":{}}}' >> "$2.next"
      if [[ ${MOCK_RECOVERY_GATEWAY:-false} == true ]]; then
        printf '%s\n' '{"name":"mcp","category":"frontend","startupGroup":"gateway","devcontainer":{"ports":[5001],"environment":{}}}' >> "$2.next"
      fi
      mv "$2.next" "$2"
    fi
    if [[ ${MOCK_BAD_RESTORE_GROUPS:-false} == true ]]; then
      jq -c 'if .name == "recipes" then .startupGroup="backend" else . end' "$2" > "$2.next"
      mv "$2.next" "$2"
    fi
    return
  fi
  printf '%s\n' \
    '{"name":"recipes","category":"backend","backupRole":"authoritative-read-only","devcontainer":{"ports":[8081],"environment":{}},"traefik":{"labels":{"http":{"services":{"recipe-db-recipes":{"loadBalancer":{}}}}}}}' \
    > "$2"
  if [[ ${MOCK_WEB_ROUTES:-false} == true ]]; then
    printf '%s\n' \
      '{"name":"images","category":"backend","backupRole":"cleanup-participant","backupCompact":true,"devcontainer":{"ports":[8082],"environment":{}},"traefik":{"labels":{"http":{"services":{"recipe-db-images":{"loadBalancer":{}}},"routers":{"images":{"entrypoints":"rest-internal"},"images-public":{"entrypoints":"web"}}}}}}' \
      '{"name":"graphql","category":"api","devcontainer":{"ports":[4000],"environment":{}},"traefik":{"labels":{"http":{"services":{"recipe-db-graphql":{"loadBalancer":{}}},"routers":{"graphql":{"entrypoints":"web"},"graphql-cookie":{"entrypoints":"web"},"graphql-bearer":{"entrypoints":"web"}}}}}}' \
      '{"name":"mcp","category":"frontend","devcontainer":{"ports":[5000],"environment":{}},"traefik":{"labels":{"http":{"services":{"recipe-db-mcp":{"loadBalancer":{"server":{"port":5001,"scheme":"h2c"}}}},"routers":{"mcp":{"entrypoints":"web"}}}}}}' \
      >> "$2"
  else
    printf '%s\n' \
      '{"name":"images","category":"backend","backupRole":"cleanup-participant","backupCompact":true,"devcontainer":{"ports":[8082],"environment":{}},"traefik":{"labels":{"http":{"services":{"recipe-db-images":{"loadBalancer":{}}}}}}}' \
      >> "$2"
    jq -c 'if .name == "recipes" then
      .traefik.labels.http.routers = {"recipes-public":{"entrypoints":"web"}}
    elif .name == "images" then
      .traefik.labels.http.routers = {"images-public":{"entrypoints":"web"}}
    else . end' "$2" > "$2.next"
    mv "$2.next" "$2"
  fi
  if [[ ${MOCK_WEB_ROUTES:-false} == true ]]; then
    printf '%s\n' \
      '{"name":"browse","category":"frontend","devcontainer":{"ports":[3000],"environment":{}},"traefik":{"labels":{"http":{"services":{"recipe-db-browse":{"loadBalancer":{}}},"routers":{"browse":{"entrypoints":"web"}}}}}}' \
      '{"name":"design","category":"frontend","devcontainer":{"ports":[80],"environment":{}},"traefik":{"labels":{"http":{"services":{"recipe-db-design":{"loadBalancer":{}}},"routers":{"design":{"entrypoints":"web"}}}}}}' \
      '{"name":"recipes-edit","category":"frontend","devcontainer":{"ports":[3000],"environment":{}},"traefik":{"labels":{"http":{"services":{"recipe-db-recipes-edit":{"loadBalancer":{}}},"routers":{"recipes-edit":{"entrypoints":"web"}}}}}}' \
      '{"name":"images-edit","category":"frontend","devcontainer":{"ports":[3000],"environment":{}},"traefik":{"labels":{"http":{"services":{"recipe-db-images-edit":{"loadBalancer":{}}},"routers":{"images-edit":{"entrypoints":"web"}}}}}}' \
      '{"name":"pwa","category":"frontend","devcontainer":{"ports":[80],"environment":{}},"traefik":{"labels":{"http":{"services":{"recipe-db-pwa":{"loadBalancer":{}}},"routers":{"pwa":{"entrypoints":"web"},"pwa-internal":{"entrypoints":"rest-internal"}}}}}}' \
      >> "$2"
  fi
}
EOF
  cat > .scripts/validate-production-release.sh << 'EOF'
#!/bin/sh
  jq -e --arg revision "$2" '(.schemaVersion == 1 or .schemaVersion == 2 or .schemaVersion == 3) and .revision == $revision' "$1" > /dev/null
EOF
  printf 'test\n' > message-bus/nats.conf
  printf 'test\n' > browse-maintenance/nginx.conf
  printf 'test\n' > browse-maintenance/unavailable.html
  printf 'test\n' > oauth2-proxy/oauth2-proxy.cfg
  printf 'test\n' > design/nginx.conf
  cat > bin/k3d << 'EOF'
#!/usr/bin/env bash
printf 'k3d %s\n' "$*" >> "$MOCK_LOG"
case "$*" in
  version) echo "k3d version v5.8.3" ;;
  "cluster list -o json")
    if [[ $MOCK_ABSENT = true && ! -f ${MOCK_LOG%/*}/created ]]; then
      echo '[]'
    else
      echo '[{"name":"recipe-db-rehearsal","serversCount":1,"agentsCount":0}]'
    fi ;;
  "cluster create "*) touch "${MOCK_LOG%/*}/created" ;;
  "kubeconfig get "*) echo private-managed-kubeconfig ;;
  "cluster delete "*) ;;
  *) exit 1 ;;
esac
EOF
  cat > bin/docker << 'EOF'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "$MOCK_LOG"
if [[ $1 = info ]]; then echo "$MOCK_MEMORY"; exit; fi
if [[ $MOCK_ABSENT = true && ! -f ${MOCK_LOG%/*}/created ]]; then exit 1; fi
jq -n --arg foreign "$MOCK_FOREIGN" --arg public "$MOCK_PUBLIC" \
  --arg rehearsalId "${MOCK_REHEARSAL_ID:-}" '[
  {Config:{Image:"rancher/k3s:v1.35.10-k3s1",Labels:{
    "recipe-db.managed":(if $foreign == "true" then "foreign" else "rehearsal" end),
    "recipe-db.rehearsal-id":$rehearsalId,
    "k3d.cluster":"recipe-db-rehearsal","k3d.role":"server"}},
    State:{Running:true},HostConfig:{PortBindings:{}},Mounts:[]},
  {Config:{Labels:{"k3d.cluster":"recipe-db-rehearsal","k3d.role":"loadbalancer"}},
    State:{Running:true},HostConfig:{PortBindings:{
      "80/tcp":[{HostIp:(if $public == "true" then "0.0.0.0" else "127.0.0.1" end),HostPort:"8080"}],
      "6443/tcp":[{HostIp:"127.0.0.1",HostPort:"6445"}]}},Mounts:[]}
]'
EOF
  cat > bin/kubectl << 'EOF'
#!/usr/bin/env bash
source "$MOCK_TRANSITION_DOUBLE"
default_migration_job() {
  local uid=$1 input=$2
  jq --arg uid "$uid" '
    (.metadata.name) as $name
    | .metadata.uid = $uid
    | .spec.selector = {matchLabels:{
        "batch.kubernetes.io/controller-uid":$uid,
        "batch.kubernetes.io/job-name":$name
      }}
    | .spec.template.metadata.labels += {
        "batch.kubernetes.io/controller-uid":$uid,
        "batch.kubernetes.io/job-name":$name
      }
    | .spec.parallelism = 1
    | .spec.completions = 1
    | .spec.completionMode = "NonIndexed"
    | .spec.manualSelector = false
    | .spec.podReplacementPolicy = "TerminatingOrFailed"
    | .spec.template.spec.dnsPolicy = "ClusterFirst"
    | .spec.template.spec.schedulerName = "default-scheduler"
    | .spec.template.spec.terminationGracePeriodSeconds = 30
    | .spec.template.spec.enableServiceLinks = true
    | .spec.template.spec.serviceAccountName = "default"
    | .spec.template.spec.containers |= map(
        .imagePullPolicy = "IfNotPresent"
        | .terminationMessagePath = "/dev/termination-log"
        | .terminationMessagePolicy = "File"
      )
  ' "$input"
}

printf 'kubectl %s\n' "$*" >> "$MOCK_LOG"
case "$*" in
  *"get secret recipe-db-runtime --ignore-not-found -o json")
    [[ ! -f $MOCK_LOG.runtime-secret ]] || cat "$MOCK_LOG.runtime-secret"
    exit ;;
  *"get job grafana-public-share --ignore-not-found -o json")
    [[ ! -f $MOCK_LOG.grafana-share-job ]] || cat "$MOCK_LOG.grafana-share-job"
    exit ;;
  *"delete job grafana-public-share "*)
    rm -f "$MOCK_LOG.grafana-share-job"
    exit ;;
  *"apply -f "*grafana-public-share.yml)
    [[ ${MOCK_GRAFANA_SHARE_APPLY_FAIL:-false} != true ]] || exit 1
    yq -o=json '.' "${*: -1}" > "$MOCK_LOG.grafana-share-job"
    exit ;;
  *"wait --for=condition=complete job/grafana-public-share "*)
    [[ ${MOCK_GRAFANA_SHARE_FAIL:-false} != true ]]
    exit ;;
esac
  case "$*" in
    *" get job backup-cleanup --ignore-not-found -o json"*)
      if [[ -f $MOCK_LOG.cleanup-job ]]; then
        jq -n --arg foreign "${MOCK_FOREIGN_CLEANUP:-false}" '
          {metadata:{labels:{"app.kubernetes.io/part-of":
            (if $foreign == "true" then "foreign" else "recipe-db" end)}}}'
      fi
      exit ;;
    *" delete job backup-cleanup "*)
      [[ ${MOCK_CLEANUP_DELETE_FAIL:-false} != true ]] || exit 1
      rm -f "$MOCK_LOG.cleanup-job"
      exit ;;
    *" get pods -l job-name=backup-cleanup -o json"*)
      if [[ -f $MOCK_LOG.cleanup-job || ${MOCK_CLEANUP_PODS_REMAIN:-false} == true ]]; then
        echo '{"items":[{"metadata":{"name":"cleanup-worker"}}]}'
      else
        echo '{"items":[]}'
      fi
      exit ;;
  esac
  if [[ $MOCK_RESTORE == true ]]; then
    case "$*" in
      *"get secret recipe-db-runtime -o json")
        jq -n --arg auth "$(base64 -w0 auth-accounts.json)" \
          --arg google "$(base64 -w0 google-oauth-client-secret)" \
          --arg cookie "$(tr '/+' '_-' < oauth2-cookie-secret | tr -d '=' | base64 -w0)" \
          --arg graphql "$(printf '%043d' 0 | tr 0 a | base64 -w0)" \
          --arg typesense "$(printf '%064d' 0 | tr 0 a | base64 -w0)" \
          --arg grafana "${MOCK_MONITORING_PASSWORD:-}" \
          '{
          metadata:{namespace:"recipe-db",labels:{"app.kubernetes.io/part-of":"recipe-db"}},
          data:{"auth-accounts.json":$auth,"graphql-ingress-secret":$graphql,
            "typesense-api-key":$typesense,"google-oauth-client-secret":$google,
            "oauth2-cookie-secret":$cookie} +
            (if $grafana == "" then {} else {"grafana-admin-password":$grafana} end)}'
        exit ;;
      *"get rolebinding/recovery-guard-"*)
        exit ;;
      *"get job recovery-guard-"*"--ignore-not-found"*)
        if [[ -f $MOCK_LOG.expired-guard-job ]]; then
          cat "$MOCK_LOG.expired-guard-job"
        elif [[ ${MOCK_SURVIVING_RECOVERY_GUARD:-false} == true ]]; then
          echo '{"status":{"active":1}}'
        fi
        exit ;;
      *"get job recovery-guard-"*"-o json")
        echo '{"metadata":{"uid":"guard-job-uid"},"status":{"active":1}}'; exit ;;
      *"apply -f "*restore-guard-job.json)
        cp "$(dirname "${*: -1}")/restore-guard.json" "$MOCK_LOG.restore-guard"
        exit ;;
      *"get serviceaccount recovery-guard-"*"-o json" | \
      *"get role recovery-guard-"*"-o json" | \
      *"get rolebinding recovery-guard-"*"-o json" | \
      *"get secret recovery-guard-"*"-o json")
        resource_namespace=$(sed -n 's/.*--namespace \([^ ]*\) get .*/\1/p' <<< "$*")
        case "$*" in
          *"get serviceaccount "*) resource_kind=ServiceAccount
            resource_name=$(sed -n 's/.*get serviceaccount \([^ ]*\).*/\1/p' <<< "$*") ;;
          *"get role "*) resource_kind=Role
            resource_name=$(sed -n 's/.*get role \([^ ]*\).*/\1/p' <<< "$*") ;;
          *"get rolebinding "*) resource_kind=RoleBinding
            resource_name=$(sed -n 's/.*get rolebinding \([^ ]*\).*/\1/p' <<< "$*") ;;
          *) resource_kind=Secret
            resource_name=$(sed -n 's/.*get secret \([^ ]*\).*/\1/p' <<< "$*") ;;
        esac
        jq -e --arg kind "$resource_kind" --arg name "$resource_name" \
          --arg ns "$resource_namespace" '
          .items[] | select(.kind == $kind and .metadata.name == $name
            and .metadata.namespace == $ns)
          | .metadata += {uid:("expired-" + (.kind | ascii_downcase) + "-uid"),
            resourceVersion:"1"}
          | if .kind == "Secret" then
              .data={routes:(.stringData.routes | @base64)} | del(.stringData)
            else . end' "$MOCK_LOG.restore-guard"
        exit ;;
      *"get configmap recovery-guard-"*"-o json")
        if [[ -f $MOCK_LOG.expired-guard-configmap ]]; then
          jq '.metadata += {uid:"expired-configmap-uid",resourceVersion:"1"}' \
            "$MOCK_LOG.expired-guard-configmap"
        elif [[ ${MOCK_EXPIRED_RECOVERY_GUARD:-false} == true && -f $MOCK_LOG.guard-expired ]]; then
          jq '.items[] | select(.kind == "ConfigMap")
            | .metadata += {uid:"expired-configmap-uid",resourceVersion:"1"}
            | .data.ready="true" | .data.expired="true"' "$MOCK_LOG.restore-guard"
        else
          jq -n --arg pulse "$(cat "$MOCK_LOG.guard-pulse" 2>/dev/null || printf initial)" \
            '{data:{ready:"true",expired:"false",observedPulse:$pulse}}'
        fi
        exit ;;
      *"patch configmap recovery-guard-"*)
        patch=$(printf '%s\n' "${*: -1}")
        if jq -e '.data.pulse | type == "string"' <<< "$patch" > /dev/null; then
          jq -er .data.pulse <<< "$patch" > "$MOCK_LOG.guard-pulse"
        elif jq -e '.data.completionReady == "true"' <<< "$patch" > /dev/null; then
          touch "$MOCK_LOG.guard-completion-ready"
        else
          exit 1
        fi
        exit ;;
      *"delete --raw /apis/batch/v1/namespaces/recipe-db/jobs/recovery-guard-"*)
        jq -e '.preconditions.uid == "pending-guard-job-uid"' "${*: -1}" > /dev/null
        rm -f "$MOCK_LOG.expired-guard-job" "$MOCK_LOG.expired-guard-pod" \
          "$MOCK_LOG.expired-guard-configmap"
        exit ;;
      *"delete --raw /api/v1/namespaces/recipe-db/configmaps/recovery-guard-"*)
        jq -e '.preconditions.uid == "expired-configmap-uid"' "${*: -1}" > /dev/null
        exit ;;
      *"delete --raw /apis/rbac.authorization.k8s.io/v1/namespaces/recipe-db/roles/recovery-guard-"*)
        jq -e '.preconditions.uid == "expired-role-uid"' "${*: -1}" > /dev/null
        exit ;;
      *"delete --raw /apis/rbac.authorization.k8s.io/v1/namespaces/recipe-db/rolebindings/recovery-guard-"*)
        jq -e '.preconditions.uid == "expired-rolebinding-uid"' "${*: -1}" > /dev/null
        exit ;;
      *"delete --raw /api/v1/namespaces/recipe-db/secrets/recovery-guard-"*)
        jq -e '.preconditions.uid == "expired-secret-uid"' "${*: -1}" > /dev/null
        exit ;;
      *"delete --raw /api/v1/namespaces/recipe-db/serviceaccounts/recovery-guard-"*)
        jq -e '.preconditions.uid == "expired-serviceaccount-uid"' "${*: -1}" > /dev/null
        exit ;;
      *"delete --raw /apis/traefik.io/v1alpha1/namespaces/recipe-db/ingressroutes/"*) exit ;;
      *"wait --for=delete "*) exit ;;
      *"get pods -l recipe-db/recovery-guard="*"-o json")
        if [[ -f $MOCK_LOG.expired-guard-pod ]]; then
          jq '{items:[.]}' "$MOCK_LOG.expired-guard-pod"
        else echo '{"items":[]}'; fi
        exit ;;
      *"get pods -l job-name=nats-init -o json")
        echo '{"items":[]}'; exit ;;
      *"get deployments,statefulsets,replicasets,replicationcontrollers,daemonsets,jobs,cronjobs,horizontalpodautoscalers,pods -o json")
        if [[ ${MOCK_ABANDON_WORKER:-false} == true ]]; then
          echo '{"items":[{"kind":"Pod","metadata":{"name":"restore-volume-recipes"}}]}'
        elif [[ ${MOCK_ABANDON_WRITER:-false} == true ]]; then
          echo '{"items":[{"kind":"Deployment","spec":{"replicas":1},"status":{"replicas":1}}]}'
        elif [[ ${MOCK_ABANDON_JOB:-false} == true ]]; then
          echo '{"items":[{"kind":"Job","spec":{"suspend":false},"status":{"active":0}}]}'
        elif [[ -f $MOCK_LOG.restore-deployments ]]; then
          cat "$MOCK_LOG.restore-deployments"
        else echo '{"items":[{"kind":"Deployment","spec":{"replicas":0},"status":{"replicas":0}},{"kind":"Job","spec":{"suspend":true},"status":{"active":0}}]}'; fi
        exit ;;
      *"get deployments,statefulsets,replicasets,replicationcontrollers,daemonsets,jobs,cronjobs,horizontalpodautoscalers -o json")
        if [[ -f $MOCK_LOG.restore-deployments ]]; then cat "$MOCK_LOG.restore-deployments"
        else echo '{"items":[]}'; fi
        exit ;;
      *"get secret recipe-db-routes"*)
        if [[ $* == *"--ignore-not-found"* && ! -f $MOCK_LOG.routes-applied ]]; then
          exit 0
        fi
        if [[ ${MOCK_ABANDON_BAD_BARRIER:-false} == true ]]; then
          jq '.http.routers=null |
            {metadata:{labels:{"app.kubernetes.io/part-of":"recipe-db"}},
              data:{"routes.yml":(tojson|@base64)}}' "$MOCK_LOG.restore-routes"
        else
          jq -n --rawfile routes "$MOCK_LOG.restore-routes" \
            '{metadata:{labels:{"app.kubernetes.io/part-of":"recipe-db"}},
              data:{"routes.yml":($routes|@base64)}}'
        fi
        exit ;;
      *"get configmap recipe-db-restore"*)
        if [[ -f $MOCK_LOG.cluster-restore-state ]]; then
          cat "$MOCK_LOG.cluster-restore-state"
        fi
        exit ;;
      *"apply -f "*restore-state-configmap.json)
        cp "${*: -1}" "$MOCK_LOG.cluster-restore-state"
        exit ;;
      *"get deployments,statefulsets,replicasets,replicationcontrollers,daemonsets,jobs,cronjobs,horizontalpodautoscalers,pods,services,ingresses,configmaps,secrets -o json")
        if [[ -f $MOCK_LOG.expired-guard-job && -f $MOCK_LOG.expired-guard-pod ]]; then
          jq -s '{items:.}' "$MOCK_LOG.expired-guard-job" "$MOCK_LOG.expired-guard-pod" \
            "$MOCK_LOG.restore-pods"
        elif [[ ${MOCK_RESTORE_EXISTING:-false} == true ]]; then
          echo '{"items":[{"kind":"Deployment","metadata":{"name":"recipes"}}]}'
        elif [[ -f $MOCK_LOG.restore-pods ]]; then
          jq -s '{items:.}' "$MOCK_LOG.restore-pods"
        else echo '{"items":[]}'; fi
        exit ;;
      *"get namespace recipe-db --ignore-not-found -o json")
        echo '{"metadata":{"uid":"namespace-uid","labels":{"app.kubernetes.io/part-of":"recipe-db"}}}'; exit ;;
      *"get namespace recipe-db -o json")
        echo '{"metadata":{"name":"recipe-db","uid":"namespace-uid","labels":{"app.kubernetes.io/part-of":"recipe-db"}}}'; exit ;;
      *"get namespace kube-system -o json")
        echo '{"metadata":{"name":"kube-system","uid":"system-uid"}}'; exit ;;
      *"get deployment traefik -o json")
        if [[ ${MOCK_HELM_PENDING:-false} == true ]]; then echo '{}'; exit; fi
        if [[ ${MOCK_HELM_DELAYED:-false} == true && ! -f ${MOCK_LOG%/*}/helm-observed ]]; then
          touch "${MOCK_LOG%/*}/helm-observed"
          echo '{}'
          exit
        fi
        jq -n --arg checksum "$(cat "$MOCK_LOG.route-checksum")" \
          --arg image "$(jq -r '.infrastructure.traefik' "$VALUES")" \
          --argjson https "$(jq 'has("https")' "$VALUES")" '{
          spec:{template:{metadata:{annotations:{"recipe-db/routes-checksum":$checksum}},
            spec:{containers:[{name:"traefik",image:$image,
              args:["--providers.file.filename=/etc/recipe-db/routes.yml"],
              ports:[{containerPort:3000}],volumeMounts:[{mountPath:"/etc/recipe-db"}]}],
              volumes:[{name:"recipe-db-routes",secret:{secretName:"recipe-db-routes"}}]}}}}
          | if $https then
              .spec.template.spec.containers[0].args +=
                ["--certificatesresolvers.letsencrypt.acme.email=$(ACME_ACCOUNT_EMAIL)"]
              | .spec.template.spec.containers[0].env = [{name:"ACME_ACCOUNT_EMAIL",
                  valueFrom:{secretKeyRef:{name:"recipe-db-acme-contact",key:"email"}}}]
            else . end'
        exit ;;
      *"get pvc -o json")
        if [[ -f ${STATE:-}/backup-state.json ]] && jq -e \
          '.selectedPVCs | type == "array" and length > 0' "$STATE/backup-state.json" > /dev/null; then
          jq -n --slurpfile state "$STATE/backup-state.json" --slurpfile values "$VALUES" '
            {items:[$values[0].volumes | to_entries[] | . as $entry |
              ($entry.key) as $name |
              ([$state[0].selectedPVCs[]? | select(.pvc == $name)][0] // {}) as $selected |
              ($selected.storage.requestedStorage // $entry.value) as $requested |
              {metadata:{name:$name,namespace:"recipe-db",
                  uid:($selected.storage.uid // ("claim-"+$name)),
                  labels:{"app.kubernetes.io/part-of":"recipe-db"}},
                spec:{storageClassName:($selected.storage.storageClassName // "local-path"),
                  accessModes:($selected.storage.accessModes // ["ReadWriteOnce"]),
                  volumeMode:($selected.storage.volumeMode // "Filesystem"),
                  volumeName:($selected.storage.volumeName // ("pv-"+$name)),
                  resources:{requests:{storage:$requested}}},
                status:{phase:"Bound",
                  capacity:{storage:($selected.storage.capacity // $requested)}}}]}'
        else echo '{"items":[]}'; fi
        exit ;;
      *"get pvc "*"-o json")
        name="${*: -3:1}"
        if [[ $* == *"--ignore-not-found"* && ! -e $MOCK_LOG.claims ]]; then exit; fi
        if [[ ${MOCK_CUTOVER_CAPTURE:-false} == true && -e $MOCK_LOG.imported ]]; then
          jq -n --arg name "$name" '{
            metadata:{name:$name,namespace:"recipe-db",uid:$name,
              labels:{"app.kubernetes.io/part-of":"recipe-db"}},
            spec:{storageClassName:"local-path",accessModes:["ReadWriteOnce"],
              volumeMode:"Filesystem",volumeName:("pv-"+$name),
              resources:{requests:{storage:"1Gi"}}},
            status:{phase:"Bound",capacity:{storage:"1Gi"}}}'
        elif [[ -f ${STATE:-}/backup-state.json ]]; then
          jq -n --arg name "$name" --arg drift "${MOCK_RESTORE_PVC_DRIFT:-false}" \
            --slurpfile state "$STATE/backup-state.json" --slurpfile values "$VALUES" '
            ([$state[0].selectedPVCs[]? | select(.pvc == $name)][0] // {}) as $selected |
            ($selected.storage.requestedStorage // $values[0].volumes[$name] // "1Gi") as $requested |
            {metadata:{name:$name,namespace:"recipe-db",
                uid:(if $drift == "true" then "changed" else
                  ($selected.storage.uid // ("claim-"+$name)) end),
                labels:{"app.kubernetes.io/part-of":"recipe-db"}},
              spec:{storageClassName:($selected.storage.storageClassName // "local-path"),
                accessModes:($selected.storage.accessModes // ["ReadWriteOnce"]),
                volumeMode:($selected.storage.volumeMode // "Filesystem"),
                volumeName:($selected.storage.volumeName // ("pv-"+$name)),
                resources:{requests:{storage:$requested}}},
              status:{phase:"Bound",
                capacity:{storage:($selected.storage.capacity // $requested)}}}'
        else
        jq -n --arg name "$name" --arg drift "${MOCK_RESTORE_PVC_DRIFT:-false}" \
          --slurpfile values "$VALUES" '
          ($values[0].volumes[$name] // "1Gi") as $requested |
          {metadata:{name:$name,namespace:"recipe-db",uid:(if $drift == "true" then "changed" else $name end),
            labels:{"app.kubernetes.io/part-of":"recipe-db"}},
            spec:{storageClassName:($values[0].storageClass // "local-path"),
              accessModes:["ReadWriteOnce"],volumeMode:"Filesystem",
              volumeName:("pv-" + $name),
              resources:{requests:{storage:$requested}}},
            status:{phase:"Bound",capacity:{storage:$requested}}}'
        fi
        exit ;;
      *"get pv -o json")
        if [[ ${MOCK_RESTORE_RELEASED:-false} == true ]]; then
          echo '{"items":[{"spec":{"claimRef":{"namespace":"recipe-db"}},"status":{"phase":"Released"}}]}'
        elif [[ ${MOCK_PI:-false} == true ]]; then
          jq -n --slurpfile values "$VALUES" --arg drift "${MOCK_RESTORE_PVC_DRIFT:-false}" '
            {items:[$values[0].volumes | to_entries[] as $volume | {
              apiVersion:"v1",kind:"PersistentVolume",
              metadata:{name:("pv-" + $volume.key),uid:("pvuid-" + $volume.key)},
              spec:{storageClassName:$values[0].storageClass,
                accessModes:["ReadWriteOnce"],volumeMode:"Filesystem",
                capacity:{storage:$volume.value},
                claimRef:{namespace:"recipe-db",name:$volume.key,
                  uid:(if $drift == "true" then "changed" else $volume.key end)},
                persistentVolumeReclaimPolicy:"Retain",
                local:{path:($values[0].piStorage.dataRoot + "/storage/pvc-" +
                  $values[0].piStorage.expectedRootUuid + "_recipe-db_" + $volume.key)},
                nodeAffinity:{required:{nodeSelectorTerms:[{matchExpressions:[
                  {key:"kubernetes.io/hostname",operator:"In",
                    values:[$values[0].piStorage.node]}
                ]}]}}},
              status:{phase:"Bound"}}]}'
        else
          jq -n --slurpfile values "$VALUES" --arg drift "${MOCK_RESTORE_PVC_DRIFT:-false}" '
            {items:[$values[0].volumes | keys[] as $name | {
              metadata:{name:("pv-" + $name),uid:("pvuid-" + $name)},
              spec:{claimRef:{namespace:"recipe-db",name:$name,
                uid:(if $drift == "true" then "changed" else $name end)},
                persistentVolumeReclaimPolicy:"Delete"},
              status:{phase:"Bound"}}]}'
        fi
        exit ;;
      *"create -f "*restore-new-claim.yml) touch "$MOCK_LOG.claims"; exit ;;
      *"create -f "*recovery-image-probe.json)
        jq -c . "${*: -1}" >> "$MOCK_LOG.restore-pods"; exit ;;
      *"create -f "*restore-volume-pod.json)
        jq -e --arg command "trap 'exit 0' TERM QUIT; while :; do sleep 1; done" \
          '.spec.containers[0].command == ["sh","-ec",$command]' \
          "${*: -1}" > /dev/null || exit 1
        jq -c . "${*: -1}" >> "$MOCK_LOG.restore-pods"; exit ;;
      *"get pods -l "*"-o json")
        selector="${*: -3:1}"
        case "$selector" in
          recipe-db/restore-holder=*)
            jq -s --arg holder "${selector#*=}" \
              '{items:[.[] | select(.metadata.labels["recipe-db/restore-holder"] == $holder)]}' \
              "$MOCK_LOG.restore-pods" ;;
          recipe-db/recovery-image-probe=*)
            jq -s --arg holder "${selector#*=}" \
              '{items:[.[] | select(.metadata.labels["recipe-db/recovery-image-probe"] == $holder)]}' \
              "$MOCK_LOG.restore-pods" ;;
          *) echo '{"items":[]}' ;;
        esac
        exit ;;
      *"get pods -o json")
        guard_pod='[]'
        deployment_pods='[]'
        if [[ -f $MOCK_LOG.expired-guard-pod ]]; then
          guard_pod=$(jq -c '[.]' "$MOCK_LOG.expired-guard-pod")
        fi
        if [[ ${MOCK_CUTOVER_CAPTURE:-false} == true && -f $MOCK_LOG.restore-deployments ]]; then
          deployment_pods=$(transition_pods "$*" | jq -c '.items')
        fi
        jq -s --argjson guardPod "$guard_pod" --argjson deploymentPods "$deployment_pods" \
          --arg linger "$(cat "$MOCK_LOG.lingering-worker" 2>/dev/null || true)" '
          {metadata:{resourceVersion:"1"},
           items:(. + $guardPod + $deploymentPods + (if $linger == "" then [] else [{
            metadata:{name:"graphql-lingering",
              deletionTimestamp:(if $linger == "terminating" then "now" else null end)},
            status:{phase:"Running"},spec:{volumes:[]}}] end))}' "$MOCK_LOG.restore-pods"; exit ;;
      *"exec deployment/nats -- wget -qO-"*)
        if [[ -f $MOCK_LOG.probe-created ]]; then
          sequence=$(cat "$MOCK_LOG.stream-sequence")
        else
          sequence=0
        fi
        config_requested=false
        [[ $* == *"config=true"* ]] && config_requested=true
        jq -n --argjson sequence "$sequence" --argjson config_requested "$config_requested" '{
          account_details:[{stream_detail:[{
            name:"RECIPE_EVENTS",state:{last_seq:$sequence},consumer_detail:[
              {name:"search-index-v1"} +
                (if $config_requested then {config:{ack_policy:"explicit",filter_subject:"recipes.events.v1"}} else {} end) +
                {ack_floor:{stream_seq:$sequence},num_ack_pending:0,num_pending:0},
              {name:"browse-cache-v1"} +
                (if $config_requested then {config:{ack_policy:"explicit",filter_subject:"recipes.events.v1"}} else {} end) +
                {ack_floor:{stream_seq:$sequence},num_ack_pending:0,num_pending:0}
            ]
          }]}]
        }'
        exit ;;
      *"exec restore-volume-"*"-- sh -ec chown"*)
        for argument in "$@"; do
          if [[ $argument == restore-volume-* ]]; then
            name="${argument#restore-volume-}"
            break
          fi
        done
        [[ -n ${name:-} ]] || exit 98
        uid="${@: -3:1}"
        gid="${@: -2:1}"
        mode="${*: -1}"
        chown "$uid:$gid" "$FIXTURE_ROOT/imported/$name"
        chmod "$mode" "$FIXTURE_ROOT/imported/$name"
        exit ;;
      *"exec "*restore-volume-*"-- sh -ec"*)
        if [[ ${MOCK_RESTORE_FIND_FAIL:-false} == true ]]; then
          mkdir -p "$FIXTURE_ROOT/find-error"
          printf '#!/bin/sh\nexit 1\n' > "$FIXTURE_ROOT/find-error/find"
          chmod +x "$FIXTURE_ROOT/find-error/find"
          PATH="$FIXTURE_ROOT/find-error:$PATH" sh -ec "${@: -1}"
          exit $?
        fi
        if [[ ${MOCK_RESTORE_NONEMPTY:-} != "" && $* == *"restore-volume-$MOCK_RESTORE_NONEMPTY "* ]]; then exit 1; fi
        exit ;;
      *"exec -i restore-volume-"*"-- tar -xpkf - --numeric-owner -C /data")
        if [[ ${MOCK_RESTORE_IMPORT_FAIL:-false} == true ]]; then
          if [[ ${MOCK_RESTORE_CLEANUP_UNSAFE:-false} == true ]]; then
            printf 'active\n' > "$MOCK_LOG.lingering-worker"
          fi
          exit 1
        fi
        name="${*: -8:1}"
        name="${name#restore-volume-}"
        mkdir -p "$FIXTURE_ROOT/imported/$name"
        if [[ $EUID -eq 0 ]]; then
          tar --numeric-owner -xpkf - -C "$FIXTURE_ROOT/imported/$name"
        else
          tar --numeric-owner --no-same-owner -xpkf - -C "$FIXTURE_ROOT/imported/$name"
        fi
        touch "$MOCK_LOG.imported"
        exit ;;
      *"exec restore-volume-"*"-- tar -C /data -cf - .")
        name="${*: -8:1}"
        name="${name#restore-volume-}"
        if [[ ${MOCK_RESTORE_METADATA_DRIFT:-} == owner ]]; then
          tar --owner="$((EUID + 1))" --group="$(($(id -g) + 1))" --numeric-owner \
            -C "$FIXTURE_ROOT/imported/$name" -cf - .
        else
          if [[ ${MOCK_RESTORE_METADATA_DRIFT:-} == mode ]]; then
            chmod 600 "$FIXTURE_ROOT/imported/$name/nested/data.bin"
          fi
          tar -C "$FIXTURE_ROOT/imported/$name" -cf - .
        fi
        exit ;;
      *"exec restore-volume-"*"-- sync") exit ;;
      *"delete pod restore-image-probe-"*)
        jq -s --arg name "${*: -3:1}" '.[] | select(.metadata.name != $name)' "$MOCK_LOG.restore-pods" \
          > "$MOCK_LOG.restore-pods.next"
        mv "$MOCK_LOG.restore-pods.next" "$MOCK_LOG.restore-pods"; exit ;;
      *"delete pod restore-volume-"*)
        jq -s --arg name "${*: -3:1}" '.[] | select(.metadata.name != $name)' "$MOCK_LOG.restore-pods" \
          > "$MOCK_LOG.restore-pods.next"
        mv "$MOCK_LOG.restore-pods.next" "$MOCK_LOG.restore-pods"; exit ;;
      *"get pod restore-image-probe-"*"-o json")
        name="${*: -3:1}"
        if [[ ${MOCK_RESTORE_IMAGE_PULL_FAIL:-false} == true ]]; then
          jq -n --arg name "$name" '{
            metadata:{name:$name},status:{phase:"Pending",containerStatuses:[{
              name:"pull-probe",imageID:"",
              state:{waiting:{reason:"ImagePullBackOff"}}
            }]}}'
        else
          jq -n --arg name "$name" '{
            metadata:{name:$name},status:{phase:"Failed",containerStatuses:[{
              name:"pull-probe",imageID:"containerd://sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
              state:{terminated:{reason:"ContainerCannotRun",exitCode:1}}
            }]}}'
        fi
        exit ;;
      *"get pod restore-volume-"*) exit ;;
      *"port-forward "*)
        if [[ $* == *"service/browse"* ]]; then
          port=18082
          forward_kind=browse
        else
          port=18081
          forward_kind=traefik
          if [[ -s "$MOCK_LOG.forward-pids-traefik" ]]; then
            previous_pid=$(sed -n '1p' "$MOCK_LOG.forward-pids-traefik")
            if kill -0 "$previous_pid" 2> /dev/null; then
              touch "$MOCK_LOG.traefik-forward-overlap"
            fi
          fi
        fi
        forward_target="${*: -1}"
        forward_target="${forward_target##*:}"
        printf '%s\n' "$forward_target" > "$MOCK_LOG.latest-forward-target-$forward_kind"
        printf '%s\n' "$BASHPID" >> "$MOCK_LOG.forward-pids-$forward_kind"
        printf '%s\n' "$BASHPID" > "$MOCK_LOG.latest-forward-pid"
        echo "Forwarding from 127.0.0.1:$port -> $forward_target"
        exec sleep 600 3>&- ;;
      *"replace -f "*recipe-db-deploy-update.json | *"replace -f "*recovery-lease-next.json)
        [[ $(jq -r '.metadata.annotations["recipe-db/phase"]' "${*: -1}") != reopening ]] \
          || touch "$MOCK_LOG.reopening"
        cp "${*: -1}" "$MOCK_LOG.lease"; exit ;;
      *"get lease recipe-db-deploy"*)
        [[ ${MOCK_RESTORE_LEASE_QUERY_FAIL:-false} != true ]] || exit 1
        if [[ ${MOCK_RESTORE_LOCK_DRIFT:-false} == true && -e $MOCK_LOG.imported ]]; then
          jq '.spec.holderIdentity="foreign-operation"' "$MOCK_LOG.lease"
          exit
        fi ;;
      *"create secret generic recipe-db-routes"*)
        for arg in "$@"; do
          case "$arg" in
            --from-file=routes.yml=*)
              route_file=${arg#--from-file=routes.yml=}
              cp "$route_file" "$MOCK_LOG.restore-routes"
              ;;
          esac
        done
        echo '{"kind":"Secret","metadata":{"name":"recipe-db-routes"}}'; exit ;;
      *"get deployments -o json")
        if [[ ${MOCK_CUTOVER_CAPTURE:-false} == true ]]; then transition_deployments
        else cat "$MOCK_LOG.restore-deployments"; fi
        exit ;;
      *"get deployment "*"-o json")
        name="${*: -3:1}"
        if [[ ${MOCK_CUTOVER_CAPTURE:-false} == true ]]; then
          transition_deployments | jq --arg name "$name" '.items[] | select(.metadata.name == $name)'
        else
          jq --arg name "$name" '.items[] | select(.metadata.name == $name)' "$MOCK_LOG.restore-deployments"
        fi
        exit ;;
      *"get configmap recipe-db-release -o json")
        release_artifact=$(jq -r '.items[0].spec.template.metadata.annotations["recipe-db/release"]' \
          "$MOCK_LOG.restore-deployments")
        jq -n --arg artifact "$release_artifact" --arg revision "$MOCK_REVISION" \
          '{data:{artifact:$artifact,revision:$revision}}'
        exit ;;
      *"get services,endpointslices.discovery.k8s.io -o json")
        if [[ ${MOCK_ROUTES_REQUIRE_BACKENDS:-false} == true && ! -f $MOCK_LOG.restore-deployments ]]; then
          echo '{"items":[]}'
        elif [[ -s $MOCK_LOG.kubernetes-routes ]]; then
          yq -o=json -I=0 '.' "$MOCK_LOG.kubernetes-routes" |
            jq -sc --arg ns recipe-db '
            [.[] | select(.metadata.namespace == $ns and .kind == "IngressRoute")
              | .spec.routes[]?.services[]? | {name,port}] |
            unique_by([.name,.port]) as $backends |
            {
              items:(
                ($backends | group_by(.name) | map(.[0] as $first | {
                  apiVersion:"v1",kind:"Service",
                  metadata:{namespace:$ns,name:$first.name},
                  spec:{ports:map({
                    name:("port-" + (.port | tostring)),port:.port,
                    targetPort:.port,protocol:"TCP"
                  })}
                })) +
                ($backends | group_by(.name) | map(.[0] as $first | {
                  apiVersion:"discovery.k8s.io/v1",kind:"EndpointSlice",
                  metadata:{namespace:$ns,name:("mock-" + $first.name),
                    labels:{"kubernetes.io/service-name":$first.name}},
                  ports:map({
                    name:("port-" + (.port | tostring)),port:.port,protocol:"TCP"
                  }),
                  endpoints:[{addresses:["10.0.0.1"],conditions:{ready:true}}]
                }))
              )
            }'
        else echo '{"items":[]}'; fi
        exit ;;
      *"get service graphql-projection -o json")
        echo '{"spec":{"type":"ClusterIP","selector":{"app.kubernetes.io/name":"graphql"},"ports":[{"name":"graphql","port":4000,"targetPort":4000,"protocol":"TCP"}]}}'
        exit ;;
      *"get service recipe-db-internal -o json")
        jq -n --argjson port "$(cat "$MOCK_LOG.internal-port" 2>/dev/null || printf 3000)" \
          '{metadata:{labels:{"app.kubernetes.io/part-of":"recipe-db"}},
            spec:{ports:[{port:80,targetPort:$port}]}}'; exit ;;
      *"patch service recipe-db-internal "*)
        printf '%s\n' "${*: -1}" | jq -r '.spec.ports[0].targetPort' > "$MOCK_LOG.internal-port"; exit ;;
      *"apply -f "*application.yml)
        yq -o=json -I=0 'select(.kind == "Deployment")' "${*: -1}" | jq -s '{items:map(. + {status:{readyReplicas:.spec.replicas}})}' \
          > "$MOCK_LOG.restore-deployments"; exit ;;
      *"scale deployment/"*"--replicas="*)
        name= replicas= resource_version=
        for argument in "$@"; do
          case "$argument" in
            deployment/*) name="${argument#deployment/}" ;;
            --replicas=*) replicas="${argument#--replicas=}" ;;
            --resource-version=*) resource_version="${argument#--resource-version=}" ;;
          esac
        done
        [[ -n $name && -n $replicas ]] || exit 1
        if [[ -n $resource_version ]]; then
          jq -e --arg name "$name" --arg version "$resource_version" '
            any(.items[]; .metadata.name == $name and .metadata.resourceVersion == $version)' \
            "$MOCK_LOG.restore-deployments" > /dev/null || exit 1
        fi
        jq -e --arg name "$name" 'any(.items[]; .metadata.name == $name)' \
          "$MOCK_LOG.restore-deployments" > /dev/null || exit 1
        if [[ ${MOCK_CUTOVER_CAPTURE:-false} == true ]]; then
          transition_patch "deployment/$name" -p "{\"spec\":{\"replicas\":$replicas}}" > /dev/null
          exit $?
        fi
        jq --arg name "$name" --argjson replicas "$replicas" \
          --arg resource_version "$resource_version" '
          (.items[] | select(.metadata.name == $name)) |=
            (.spec.replicas=$replicas | .status.readyReplicas=$replicas |
              if $resource_version == "" then . else
                .metadata.resourceVersion=((.metadata.resourceVersion | tonumber) + 1 | tostring)
              end)' \
          "$MOCK_LOG.restore-deployments" > "$MOCK_LOG.restore-deployments.next"
        mv "$MOCK_LOG.restore-deployments.next" "$MOCK_LOG.restore-deployments"; exit ;;
      *"set env deployment/"*"MODE="*)
        name="${*: -3:1}"; name="${name#deployment/}"; mode="${*: -2:1}"; mode="${mode#MODE=}"
        if [[ $name == graphql && $mode == production &&
          ${MOCK_GRAPHQL_REOPEN_FAIL:-false} == true &&
          -e $MOCK_LOG.reopening && ! -e $MOCK_LOG.reopen-transition-failed ]]; then
          touch "$MOCK_LOG.reopen-transition-failed"
          exit 1
        fi
        if [[ $name == graphql && $mode == production &&
          ${MOCK_GRAPHQL_REOPEN_UNCERTAIN:-false} == true && -e $MOCK_LOG.reopening ]]; then
          touch "$MOCK_LOG.reopen-mode-applied"
        fi
        if [[ $name == recipes && $mode == production ]]; then touch "$MOCK_LOG.recipes-production"; fi
        selected="${*: -1}"; selected="${selected#--containers=}"
        jq --arg name "$name" --arg mode "$mode" --arg selected "$selected" '
          (.items[] | select(.metadata.name == $name).spec.template.spec |
            (.containers[]?, .initContainers[]?) |
            select(.name == $selected).env[]? |
            select(.name == "MODE").value)=$mode' \
          "$MOCK_LOG.restore-deployments" > "$MOCK_LOG.restore-deployments.next"
        mv "$MOCK_LOG.restore-deployments.next" "$MOCK_LOG.restore-deployments"; exit ;;
      *"rollout status deployment/graphql "*)
        if [[ ${MOCK_GRAPHQL_REOPEN_UNCERTAIN:-false} == true &&
          -e $MOCK_LOG.reopen-mode-applied ]] &&
          jq -e 'any(.items[]; .metadata.name == "graphql" and
            any(.spec.template.spec.containers[].env[]; .name == "MODE" and .value == "production"))' \
            "$MOCK_LOG.restore-deployments" > /dev/null; then
          exit 1
        fi ;;
      *"rollout status deployment/recipes "*)
        if [[ ${MOCK_RESTORE_PRODUCTION_ROLLOUT_FAIL:-false} == true && -e $MOCK_LOG.recipes-production ]]; then
          exit 1
        fi ;;
    esac
  fi
  if [[ $MOCK_BACKUP = true || $MOCK_RELEASE_LIFECYCLE = true ]]; then
    handled=false
    case "$*" in
      *" create -f "*migration-claim.json)
        [[ $MOCK_MIGRATION_CLAIM_HELD != true && ! -e $MOCK_LOG.migration-claim ]] || exit 1
        jq '.metadata.uid="migration-claim-uid" | .metadata.resourceVersion="1"' \
          "${*: -1}" > "$MOCK_LOG.migration-claim"
        handled=true ;;
      *" get lease recipe-db-migration"*)
        [[ ! -e $MOCK_LOG.migration-claim ]] || cat "$MOCK_LOG.migration-claim"
        handled=true ;;
      *"delete --raw /apis/coordination.k8s.io/v1/namespaces/kube-system/leases/recipe-db-migration"*)
        jq -e --slurpfile current "$MOCK_LOG.migration-claim" '
          .preconditions.uid == $current[0].metadata.uid and
          .preconditions.resourceVersion == $current[0].metadata.resourceVersion
        ' "${*: -1}" > /dev/null || exit 1
        if [[ ${MOCK_CLOSEOUT_CLAIM_KILL:-false} == true ]]; then
          kill -KILL "$PPID"
          exit 1
        fi
        rm -f "$MOCK_LOG.migration-claim"
        handled=true ;;
      *" get jobs -l recipe-db/revision="*)
        migration_job_files=()
        [[ ! -f $MOCK_LOG.migration-job.json ]] || migration_job_files+=("$MOCK_LOG.migration-job.json")
        for migration_job_file in "$MOCK_LOG".migration-job-*.json; do
          [[ ! -f $migration_job_file ]] || migration_job_files+=("$migration_job_file")
        done
        if ((${#migration_job_files[@]} > 0)); then
          if [[ $MOCK_MULTI_MIGRATIONS == true ]]; then
            for migration_job_file in "${migration_job_files[@]}"; do
              migration_job_name=$(jq -r '.metadata.name' "$migration_job_file")
              if [[ -e $MOCK_LOG.migration-activated-$migration_job_name ]] &&
                [[ -z $MOCK_MIGRATION_RESULT_JOB || $MOCK_MIGRATION_RESULT_JOB == "$migration_job_name" ]]; then
                if [[ $MOCK_FAILED_MIGRATION == true ]]; then
                  jq --arg reason "$([[ ${MOCK_MIGRATION_DEADLINE_EXCEEDED:-false} == true \
                    ]] && echo DeadlineExceeded || echo BackoffLimitExceeded)" \
                    '.spec.suspend=false | .status={failed:1,conditions:[{type:"Failed",status:"True",reason:$reason}]}' \
                    "$migration_job_file" > "$migration_job_file.next"
                elif [[ $MOCK_COMPLETED_MIGRATION == true ]]; then
                  jq '.spec.suspend=false | .status={succeeded:1,conditions:[{type:"Complete",status:"True"}]}' \
                    "$migration_job_file" > "$migration_job_file.next"
                else
                  jq '.spec.suspend=false | .status={active:1}' \
                    "$migration_job_file" > "$migration_job_file.next"
                fi
                mv "$migration_job_file.next" "$migration_job_file"
              fi
            done
            jq -s '{items:.}' "${migration_job_files[@]}"
          else
            jq -s --argjson activated "$([[ -e $MOCK_LOG.migration-activated ]] && echo true || echo false)" \
              --argjson failed "$([[ $MOCK_FAILED_MIGRATION == true ]] && echo true || echo false)" \
              --argjson completed "$([[ $MOCK_COMPLETED_MIGRATION == true ]] && echo true || echo false)" '
              map(
                if $activated then .spec.suspend=false else . end
              | if $activated and $failed then
                  .status={failed:1,conditions:[{type:"Failed",status:"True",
                    reason:(if env.MOCK_MIGRATION_DEADLINE_EXCEEDED == "true"
                      then "DeadlineExceeded" else "BackoffLimitExceeded" end)}]}
                elif $activated and $completed then
                  .status={succeeded:1,conditions:[{type:"Complete",status:"True"}]}
                elif $activated then .status={active:1}
                else . end
              )
              | {items:.}
            ' "${migration_job_files[@]}"
          fi
        else
          echo '{"items":[]}'
        fi
        handled=true ;;
      *" get jobs -o json")
        migration_job_files=()
        [[ ! -f $MOCK_LOG.migration-job.json ]] || migration_job_files+=("$MOCK_LOG.migration-job.json")
        for migration_job_file in "$MOCK_LOG".migration-job-*.json; do
          [[ ! -f $migration_job_file ]] || migration_job_files+=("$migration_job_file")
        done
        {
          if ((${#migration_job_files[@]} > 0)); then
            for migration_job_file in "${migration_job_files[@]}"; do
              migration_job_name=$(jq -r '.metadata.name' "$migration_job_file")
              if [[ -e $MOCK_LOG.migration-activated-$migration_job_name ]] ||
                [[ -e $MOCK_LOG.migration-activated && ${#migration_job_files[@]} == 1 ]]; then
                if [[ $MOCK_FAILED_MIGRATION == true ]]; then
                  jq --arg reason BackoffLimitExceeded \
                    '.spec.suspend=false | .status={failed:1,conditions:[{type:"Failed",status:"True",reason:$reason}]}' \
                    "$migration_job_file"
                elif [[ $MOCK_COMPLETED_MIGRATION == true ]]; then
                  jq '.spec.suspend=false | .status={succeeded:1,conditions:[{type:"Complete",status:"True"}]}' \
                    "$migration_job_file"
                else
                  jq '.spec.suspend=false | .status={active:1}' "$migration_job_file"
                fi
              else
                cat "$migration_job_file"
              fi
            done
          fi
          [[ ! -f $MOCK_LOG.foreign-migration-job.json ]] \
            || cat "$MOCK_LOG.foreign-migration-job.json"
        } | jq -s '{items:.}'
        handled=true ;;
      *" delete job migration-"*)
        [[ ${MOCK_FINALIZE_DELETE_FAIL:-false} != true ]] || exit 1
        migration_job_name=
        expect_job_name=false
        for argument in "$@"; do
          if $expect_job_name; then
            migration_job_name=$argument
            expect_job_name=false
          elif [[ $argument == job ]]; then
            expect_job_name=true
          fi
        done
        for migration_job_file in "$MOCK_LOG".migration-job*.json; do
          [[ -f $migration_job_file ]] || continue
          if [[ $(jq -r '.metadata.name' "$migration_job_file") == "$migration_job_name" ]]; then
            rm -f -- "$migration_job_file"
          fi
        done
        if [[ ${MOCK_FINALIZE_INTERRUPT_AFTER_DELETE:-false} == true ]]; then
          delete_count=$(cat "$MOCK_LOG.finalize-delete-count" 2>/dev/null || echo 0)
          delete_count=$((delete_count + 1))
          printf '%s\n' "$delete_count" > "$MOCK_LOG.finalize-delete-count"
          if [[ $delete_count == 1 ]]; then
            kill -TERM "$PPID"
            exit 143
          fi
        fi
        handled=true ;;
      *" patch job migration-"*)
        if [[ $MOCK_MULTI_MIGRATIONS == true ]]; then
          migration_job_name=
          expect_job_name=false
          for argument in "$@"; do
            if $expect_job_name; then
              migration_job_name=$argument
              expect_job_name=false
            elif [[ $argument == job ]]; then
              expect_job_name=true
            fi
          done
          migration_job_file="$MOCK_LOG.migration-job-$migration_job_name.json"
          if [[ ! -f $migration_job_file && -f $MOCK_LOG.migration-job.json ]] &&
            [[ $(jq -r '.metadata.name' "$MOCK_LOG.migration-job.json") == "$migration_job_name" ]]; then
            migration_job_file="$MOCK_LOG.migration-job.json"
          fi
          [[ -f $migration_job_file ]] || exit 1
          jq '.spec.suspend=false | .status={active:1}' "$migration_job_file" \
            > "$migration_job_file.next"
          mv "$migration_job_file.next" "$migration_job_file"
          touch "$MOCK_LOG.migration-activated-$migration_job_name"
        else
          [[ -f $MOCK_LOG.migration-job.json ]] || exit 1
          jq '.spec.suspend=false | .status={active:1}' "$MOCK_LOG.migration-job.json" \
            > "$MOCK_LOG.migration-job.next"
          mv "$MOCK_LOG.migration-job.next" "$MOCK_LOG.migration-job.json"
        fi
        touch "$MOCK_LOG.migration-activated"
        [[ ${MOCK_MIGRATION_ACTIVATION_UNKNOWN:-false} != true ]] || exit 1
        handled=true ;;
      *" get pods -l job-name=migration-"*" -o json"*)
        if [[ ${MOCK_FINALIZE_ACTIVE_WORKER:-false} == true ]]; then
          migration_job_name=
          for argument in "$@"; do
            [[ $argument == job-name=* ]] && migration_job_name=${argument#job-name=}
          done
          jq -n --arg name "$migration_job_name" '
            {items:[{metadata:{name:($name+"-pod"),labels:{"job-name":$name}},
              status:{phase:"Running",containerStatuses:[{state:{running:{}}}]}}]}'
        elif [[ $MOCK_MULTI_MIGRATIONS == true ]]; then
          migration_job_name=
          for argument in "$@"; do
            [[ $argument == job-name=* ]] && migration_job_name=${argument#job-name=}
          done
          migration_job_file="$MOCK_LOG.migration-job-$migration_job_name.json"
          if [[ ! -f $migration_job_file && -f $MOCK_LOG.migration-job.json ]] &&
            [[ $(jq -r '.metadata.name' "$MOCK_LOG.migration-job.json") == "$migration_job_name" ]]; then
            migration_job_file="$MOCK_LOG.migration-job.json"
          fi
          if [[ -e $MOCK_LOG.migration-activated-$migration_job_name &&
            ! -e $MOCK_LOG.migration-worker-deleted &&
            ! -e $MOCK_LOG.migration-worker-deleted-$migration_job_name ]]; then
            job=$(cat "$migration_job_file")
            if [[ ${MOCK_MIGRATION_WORKER_TERMINATING:-false} == true ]]; then
              jq -n --arg name "$(jq -r '.metadata.name' <<< "$job")" \
                --arg claim "$(jq -r '.spec.template.spec.volumes[0].persistentVolumeClaim.claimName' <<< "$job")" \
                '{items:[{metadata:{name:($name+"-pod"),labels:{"job-name":$name},
                  deletionTimestamp:"2025-01-01T00:00:00Z"},
                  spec:{volumes:[{persistentVolumeClaim:{claimName:$claim}}]},
                  status:{phase:"Running",containerStatuses:[{state:{running:{}}}]}}]}'
            elif [[ $(jq -r '(.status.succeeded // 0)' <<< "$job") == 1 ]]; then
              jq -n --arg name "$(jq -r '.metadata.name' <<< "$job")" \
                --arg claim "$(jq -r '.spec.template.spec.volumes[0].persistentVolumeClaim.claimName' <<< "$job")" \
                '{items:[{metadata:{name:($name+"-pod"),labels:{"job-name":$name}},
                  spec:{volumes:[{persistentVolumeClaim:{claimName:$claim}}]},
                  status:{phase:"Succeeded",containerStatuses:[{state:{terminated:{exitCode:0}}}]}}]}'
            else
              jq -n --arg name "$(jq -r '.metadata.name' <<< "$job")" \
                --arg claim "$(jq -r '.spec.template.spec.volumes[0].persistentVolumeClaim.claimName' <<< "$job")" \
                '{items:[{metadata:{name:($name+"-pod"),labels:{"job-name":$name}},
                  spec:{volumes:[{persistentVolumeClaim:{claimName:$claim}}]},
                  status:{phase:"Running",containerStatuses:[{state:{running:{}}}]}}]}'
            fi
          else
            echo '{"items":[]}'
          fi
        elif [[ -e $MOCK_LOG.migration-activated && ! -e $MOCK_LOG.migration-worker-deleted ]]; then
          job=$(cat "$MOCK_LOG.migration-job.json")
          if [[ ${MOCK_MIGRATION_WORKER_TERMINATING:-false} == true ]]; then
            jq -n --arg name "$(jq -r '.metadata.name' <<< "$job")" \
              --arg claim "$(jq -r '.spec.template.spec.volumes[0].persistentVolumeClaim.claimName' <<< "$job")" \
              '{items:[{metadata:{name:($name+"-pod"),labels:{"job-name":$name},
                deletionTimestamp:"2025-01-01T00:00:00Z"},
                spec:{volumes:[{persistentVolumeClaim:{claimName:$claim}}]},
                status:{phase:"Running",containerStatuses:[{state:{running:{}}}]}}]}'
          elif [[ $MOCK_COMPLETED_MIGRATION == true ]]; then
            jq -n --arg name "$(jq -r '.metadata.name' <<< "$job")" \
              --arg claim "$(jq -r '.spec.template.spec.volumes[0].persistentVolumeClaim.claimName' <<< "$job")" \
              '{items:[{metadata:{name:($name+"-pod"),labels:{"job-name":$name}},
                spec:{volumes:[{persistentVolumeClaim:{claimName:$claim}}]},
                status:{phase:"Succeeded",containerStatuses:[{state:{terminated:{exitCode:0}}}]}}]}'
          else
            jq -n --arg name "$(jq -r '.metadata.name' <<< "$job")" \
              --arg claim "$(jq -r '.spec.template.spec.volumes[0].persistentVolumeClaim.claimName' <<< "$job")" \
              '{items:[{metadata:{name:($name+"-pod"),labels:{"job-name":$name}},
                spec:{volumes:[{persistentVolumeClaim:{claimName:$claim}}]},
                status:{phase:"Running",containerStatuses:[{state:{running:{}}}]}}]}'
          fi
        else
          echo '{"items":[]}'
        fi
        handled=true ;;
      *" delete pods -l job-name=migration-"*)
        if [[ $MOCK_MULTI_MIGRATIONS == true ]]; then
          migration_job_name=
          for argument in "$@"; do
            [[ $argument == job-name=* ]] && migration_job_name=${argument#job-name=}
          done
          touch "$MOCK_LOG.migration-worker-deleted-$migration_job_name"
        fi
        touch "$MOCK_LOG.migration-worker-deleted"
        handled=true ;;
      *"create -f "*migration-version-pod.json)
        jq -e '.spec.automountServiceAccountToken == false
          and .spec.containers[0].volumeMounts[0].readOnly == true
          and .spec.volumes[0].persistentVolumeClaim.readOnly == true' \
          "${*: -1}" > /dev/null || exit 1
        cp "${*: -1}" "$MOCK_LOG.migration-version-pod.json"
        handled=true ;;
      *" wait --for=jsonpath={.status.phase}=Succeeded pod/migration-version-"*)
        [[ $MOCK_VERSION_PROBE_FAIL != true ]] || exit 1
        handled=true ;;
      *" logs migration-version-"*)
        service=$(jq -r '.spec.volumes[0].persistentVolumeClaim.claimName' \
          "$MOCK_LOG.migration-version-pod.json")
        jq -er --arg service "$service" '.[$service]' <<< "$MOCK_STORAGE_VERSIONS" \
          || { echo MISSING; exit 0; }
        handled=true ;;
      *" delete pod migration-version-"*)
        handled=true ;;
      *" get job nats-init --ignore-not-found -o json"*)
        if [[ -f $MOCK_LOG.nats-init-job ]]; then
          echo '{"metadata":{"labels":{"app.kubernetes.io/part-of":"recipe-db"}}}'
        fi
        handled=true ;;
      *" get job migration-"*"--ignore-not-found"*" -o json"* | \
      *" get job migration-"*"-o json"*"--ignore-not-found"* | \
      *" get job migration-"*"-o json"*)
        [[ ${MOCK_MIGRATION_ACTIVATION_OBSERVE_FAIL:-false} != true ]] || exit 1
        migration_job_name=
        expect_job_name=false
        for argument in "$@"; do
          if $expect_job_name; then
            migration_job_name=$argument
            expect_job_name=false
          elif [[ $argument = job ]]; then
            expect_job_name=true
          fi
        done
        migration_job_file="$MOCK_LOG.migration-job-$migration_job_name.json"
        if [[ -f $migration_job_file && $MOCK_COMPLETED_MIGRATION = true ]]; then
          jq '.spec.suspend = false | .status={succeeded:1}' "$migration_job_file" \
            | jq --arg unsafe "$MOCK_UNSAFE_MIGRATION" '
                if $unsafe == "true" then
                  .spec.template.spec.initContainers = [{name:"unexpected",image:"untrusted"}]
                else . end
              ' \
            | tee "$MOCK_LOG.existing-migration-job.json"
        elif [[ -f $migration_job_file ]]; then
          cat "$migration_job_file"
        elif [[ -f $MOCK_LOG.migration-job.json &&
          $(jq -r '.metadata.name' "$MOCK_LOG.migration-job.json") = "$migration_job_name" &&
          $MOCK_COMPLETED_MIGRATION = true ]]; then
          jq '.spec.suspend = false | .status={succeeded:1}' "$MOCK_LOG.migration-job.json" \
            | tee "$MOCK_LOG.existing-migration-job.json"
        elif [[ -f $MOCK_LOG.migration-job.json &&
          $(jq -r '.metadata.name' "$MOCK_LOG.migration-job.json") = "$migration_job_name" ]]; then
          cat "$MOCK_LOG.migration-job.json"
        elif [[ $MOCK_COMPLETED_MIGRATION = true ]]; then
          default_migration_job "existing-migration-uid" "$MOCK_LOG.migration-template.json" \
            | jq --arg unsafe "$MOCK_UNSAFE_MIGRATION" \
                --arg single_selector "${MOCK_SINGLE_KEY_MIGRATION_SELECTOR:-false}" '
                .spec.suspend = false
                | .status.succeeded = 1
                | if $unsafe == "true" then
                    .spec.template.spec.initContainers = [{name:"unexpected",image:"untrusted"}]
                  else . end
                  | if $single_selector == "true" then
                      .spec.selector.matchLabels = {"batch.kubernetes.io/controller-uid":"existing-migration-uid"}
                    else . end
              ' \
            | tee "$MOCK_LOG.existing-migration-job.json"
        fi
        handled=true ;;
      *" delete job nats-init "*)
        rm -f "$MOCK_LOG.nats-init-job"
        handled=true ;;
      *" create --dry-run=server -f "*"-o json"*)
        for argument in "$@"; do
          case "$argument" in
            *.json) last=$argument ;;
          esac
        done
        default_migration_job "dry-run-migration-uid" "$last"
        handled=true ;;
      *"apply -f "*nats-init-job.json)
        touch "$MOCK_LOG.nats-init-job"
        handled=true ;;
      *"create -f "*migration-*.json)
        last="${*: -1}"
        migration_job_name=$(jq -r '.metadata.name' "$last")
        if [[ ! -f $MOCK_LOG.migration-job.json ]]; then
          default_migration_job "migration-job-uid" "$last" > "$MOCK_LOG.migration-job.json"
        else
          default_migration_job "migration-job-uid-$migration_job_name" "$last" \
            > "$MOCK_LOG.migration-job-$migration_job_name.json"
        fi
        handled=true ;;
      *" wait --for=condition=complete job/nats-init "*)
        [[ ${MOCK_NATS_INIT_FAIL:-false} != true ]] || exit 1
        handled=true ;;
      *" get --raw /api/v1/namespaces/recipe-db/pods")
        if [[ -n ${MOCK_RECOVERY_LIST_FAIL_AFTER_CAPTURE:-} &&
          -f $MOCK_RECOVERY_LIST_FAIL_AFTER_CAPTURE/tags.tar && ! -e $MOCK_LOG.copy-pod-active ]]; then
          touch "$MOCK_LOG.recovery-list-failed"
          exit 1
        fi
        transition_pods "$*"
        handled=true ;;
      *" get --raw /api/v1/namespaces/recipe-db/pods?watch=true&resourceVersion="*)
        touch "$MOCK_LOG.watch-started"
        watch_rv=${*: -1}
        watch_rv=${watch_rv##*resourceVersion=}
        watch_rv=${watch_rv%%&*}
        exec python3 -u - "$MOCK_LOG.events" "$watch_rv" "$MOCK_LOG.resume-watch-fail" << 'PY'
import pathlib
import sys
import time

path = pathlib.Path(sys.argv[1])
while not path.exists():
    time.sleep(0.1)
with path.open("rb") as events:
    events.seek(int(sys.argv[2]) - 41)
    while True:
        if pathlib.Path(sys.argv[3]).exists():
            sys.exit(1)
        position = events.tell()
        line = events.readline()
        if line.endswith(b"\n"):
            sys.stdout.buffer.write(line)
            sys.stdout.buffer.flush()
        else:
            events.seek(position)
            time.sleep(0.1)
PY
        ;;
      *" get deployments -o json"*)
        transition_deployments | jq --arg drift "${MOCK_RECOVERY_DRIFT:-false}" --arg cleaned "$([[ -e $MOCK_LOG.cleaned ]] && echo true || echo false)" \
          --arg fault "$([[ -e $MOCK_LOG.convergence-active ]] && echo "${MOCK_CONVERGENCE_FAULT:-}" || true)" \
          --arg resume "$([[ -e $MOCK_LOG.resume-stalled ]] && echo true || echo false)" '
          if $fault == "stalled" or $resume == "true" then
            (.items[] | select(.metadata.name == "recipes").status.readyReplicas)=0
          else . end |
          if $drift == "true" and $cleaned == "true" then
            (.items[] | select(.metadata.name == "tags").status.readyReplicas)=0
          else . end
        '
        [[ ${MOCK_CONVERGENCE_FAULT:-} != stalled || ! -e $MOCK_LOG.convergence-active ]] \
          || touch "$MOCK_LOG.convergence-observed"
        if [[ -e $MOCK_LOG.resume-stalled && -e $MOCK_LOG.resume-gateway-observed ]]; then
          touch "$MOCK_LOG.resume-stall-observed"
        fi
        if [[ ${MOCK_RESUME_STALL:-} == delayed && -e $MOCK_LOG.resume-gateway-observed ]]; then
          rm -f "$MOCK_LOG.resume-stalled"
        fi
        handled=true ;;
      *" get replicasets -o json"*)
        transition_replicasets
        handled=true ;;
      *" patch deployment/"*)
        transition_patch "$@" || exit $?
        handled=true ;;
      *"apply -f "*staged-application.yml)
        last="${*: -1}"
        yq -o=json -I=0 'select(.kind == "Deployment")' "$last" |
          jq -s --slurpfile existing "$MOCK_LOG.deployments" \
            '{items:(map(. + {status:{readyReplicas:.spec.replicas}}) +
              [$existing[0].items[] | select(.metadata.name == "prometheus" or .metadata.name == "grafana")])}' \
            > "$MOCK_LOG.deployments.next"
        mv "$MOCK_LOG.deployments.next" "$MOCK_LOG.deployments"
        handled=true ;;
      *" get deployment "*"-o json"*)
        name="${*: -3:1}"
        deployment_file="$MOCK_LOG.deployments"
        if [[ ${MOCK_RESTORE:-false} == true && -f $MOCK_LOG.restore-deployments ]]; then
          deployment_file="$MOCK_LOG.restore-deployments"
        fi
        if [[ $deployment_file == "$MOCK_LOG.deployments" ]]; then
          transition_deployments | jq --arg name "$name" '.items[] | select(.metadata.name == $name)'
        else
          jq --arg name "$name" '.items[] | select(.metadata.name == $name)' "$deployment_file"
        fi
        handled=true ;;
      *" get configmap recipe-db-release -o json"*)
        release_artifact=$(jq -r '.items[0].spec.template.metadata.annotations["recipe-db/release"]' \
          "$MOCK_LOG.deployments")
        release_revision=$MOCK_REVISION
        [[ $release_artifact != "$ARTIFACT" ]] \
          || release_revision=${MOCK_SOURCE_REVISION:-$MOCK_REVISION}
        jq -n --arg artifact "$release_artifact" --arg revision "$release_revision" \
          '{data:{artifact:$artifact,revision:$revision}}'
        handled=true ;;
      *" get secret recipe-db-runtime -o json"*)
        jq -n --arg auth "$(base64 -w0 auth-accounts.json)" \
          --arg google "$(base64 -w0 google-oauth-client-secret)" \
          --arg cookie "$(tr '/+' '_-' < oauth2-cookie-secret | tr -d '=' | base64 -w0)" \
          --arg graphql "$(printf '%043d' 0 | tr 0 a | base64 -w0)" \
          --arg typesense "$(printf '%064d' 0 | tr 0 a | base64 -w0)" \
          --arg grafana "${MOCK_MONITORING_PASSWORD:-}" \
          '{
          metadata:{namespace:"recipe-db",labels:{"app.kubernetes.io/part-of":"recipe-db"}},
          data:{"auth-accounts.json":$auth,"graphql-ingress-secret":$graphql,
            "typesense-api-key":$typesense,"google-oauth-client-secret":$google,
            "oauth2-cookie-secret":$cookie} +
            (if $grafana == "" then {} else {"grafana-admin-password":$grafana} end)}'
        handled=true ;;
      *" get service graphql-projection -o json"*)
        echo '{"spec":{"type":"ClusterIP","selector":{"app.kubernetes.io/name":"graphql"},"ports":[{"name":"graphql","port":4000,"targetPort":4000,"protocol":"TCP"}]}}'
        handled=true ;;
      *" patch service graphql-projection --type=merge "*)
        jq -er '.spec.ports[0].targetPort' <<< "${*: -1}" > "$MOCK_LOG.projection-port"
        if [[ ${MOCK_FINAL_INVENTORY_DRIFT:-false} == true &&
          $(cat "$MOCK_LOG.projection-port") == 4000 ]]; then
          jq '(.items[] | select(.metadata.name == "recipes").metadata.labels["recipe-db.io/startup-group"])="gateway"' \
            "$MOCK_LOG.deployments" > "$MOCK_LOG.deployments.next"
          mv "$MOCK_LOG.deployments.next" "$MOCK_LOG.deployments"
        fi
        handled=true ;;
      *" get namespace kube-system -o json"*)
        echo '{"metadata":{"uid":"system-namespace"}}'
        handled=true ;;
      *" get namespace recipe-db -o json"*)
        echo '{"metadata":{"uid":"application-namespace"}}'
        handled=true ;;
      *" get pv "*"-o json"*)
        volume="${*: -3:1}"
        jq -n --arg volume "$volume" --arg drift "${MOCK_LEGACY_PV_DRIFT:-false}" '{
          metadata:{name:$volume,uid:(if $drift == "true" then "replaced-pv" else ("uid-"+$volume) end)},
          status:{phase:"Bound"},
          spec:{claimRef:{name:($volume | ltrimstr("pv-")),namespace:"recipe-db",
            uid:("claim-"+($volume | ltrimstr("pv-")))}}}'
        handled=true ;;
      *" get pvc "*"-o json"*)
        pvc="${*: -3:1}"
        if [[ ${MOCK_CUTOVER_CAPTURE:-false} == true && -e $MOCK_LOG.imported ]]; then
          jq -n --arg pvc "$pvc" '{
            metadata:{uid:("claim-"+$pvc),namespace:"recipe-db",
              labels:{"app.kubernetes.io/part-of":"recipe-db"}},
            status:{phase:"Bound",capacity:{storage:"1Gi"}},
            spec:{volumeName:("pv-"+$pvc),storageClassName:"local-path",
              accessModes:["ReadWriteOnce"],volumeMode:"Filesystem",
              resources:{requests:{storage:"1Gi"}}}}'
        elif [[ -f $MOCK_LOG.pvcs ]]; then
          jq --arg name "$pvc" --arg drift "${MOCK_PVC_DRIFT:-false}" '
            .items[] | select(.metadata.name == $name) |
            (.metadata.uid //= ("claim-"+$name)) |
            (.spec.volumeName //= ("pv-"+$name)) |
            (.status //= {}) |
            (.status.capacity //= {}) |
            (.status.capacity.storage //= .spec.resources.requests.storage) |
            if $drift == "true" then .metadata.uid="changed-claim-uid" else . end
          ' "$MOCK_LOG.pvcs"
        else
          jq -n --arg pvc "$pvc" --arg drift "${MOCK_LEGACY_PVC_DRIFT:-false}" '{
            metadata:{uid:(if $drift == "true" then "replaced-claim" else ("claim-"+$pvc) end),namespace:"recipe-db",
              labels:{"app.kubernetes.io/part-of":"recipe-db"}},
            status:{phase:"Bound",capacity:{storage:"1Gi"}},
            spec:{volumeName:("pv-"+$pvc),storageClassName:"local-path",accessModes:["ReadWriteOnce"],
              volumeMode:"Filesystem",
              resources:{requests:{storage:"1Gi"}}}
          }'
        fi
        handled=true ;;
      *" get pods "*"-o json"*)
        if [[ $* == *"recipe-db/backup-id="* && -e $MOCK_LOG.copy-pod &&
          ( -e $MOCK_LOG.copy-pod-active || ${MOCK_COPY_GONE_FAIL:-false} == true ) ]]; then
          jq -n --slurpfile pod "$MOCK_LOG.copy-pod" '{items:[$pod[0]]}'
        else
          if [[ (${MOCK_CAPTURE_PVC_USER:-false} == true && -e $MOCK_LOG.cleaned &&
            -e $MOCK_LOG.capture-stop-checked) ||
            (${MOCK_RECOVERY_PVC_USER:-false} == true && $* == *" get pods -o json") ]]; then
            transition_pods "$*" | jq '.items += [{
              metadata:{name:"unexpected-pvc-user",uid:"unexpected-pvc-user"},
              spec:{containers:[{name:"foreign"}],volumes:[{persistentVolumeClaim:{claimName:"recipes"}}]},
              status:{phase:"Running"}}]'
            if [[ ${MOCK_CAPTURE_PVC_USER:-false} == true && -e $MOCK_LOG.capture-stop-checked ]]; then
              touch "$MOCK_LOG.capture-pvc-observed"
            fi
          elif [[ ${MOCK_CONVERGENCE_FAULT:-} == pvc-user && -e $MOCK_LOG.convergence-active ]]; then
            transition_pods "$*" | jq '
              [.items[] | select(.metadata.labels["app.kubernetes.io/name"] == "recipes")][0] as $pod |
              .items += [$pod | .metadata.name="unexpected-pvc-user" |
                .metadata.uid="unexpected-pvc-user" |
                .metadata.labels["app.kubernetes.io/name"]="unexpected"]'
            touch "$MOCK_LOG.convergence-observed"
          else
            transition_pods "$*"
            if [[ ${MOCK_CAPTURE_PVC_USER:-false} == true && -e $MOCK_LOG.cleaned ]] &&
              transition_deployments | jq -e 'all(.items[] |
                select(.metadata.name == "recipes" or .metadata.name == "images" or
                  .metadata.name == "tags" or .metadata.name == "search" or .metadata.name == "browse");
                .spec.replicas == 0)' > /dev/null; then
              touch "$MOCK_LOG.capture-stop-checked"
            fi
          fi
        fi
        handled=true ;;
      *" get pod backup-copy-"*"--ignore-not-found -o json"*)
        [[ ${MOCK_COPY_GONE_FAIL:-false} != true ]] || exit 1
        handled=true ;;
      *" get pod "*"--ignore-not-found -o json"*) handled=true ;;
      *" apply -f "*backup-cleanup-job.yml)
        touch "$MOCK_LOG.cleanup-job"
        handled=true ;;
      *" get job backup-cleanup -o json"*)
        if [[ $MOCK_CLEANUP_FAIL = true ]]; then
          echo '{"status":{"conditions":[{"type":"Failed","status":"True"}]}}'
        else
          echo '{"status":{"conditions":[{"type":"Complete","status":"True"}]}}'
        fi
        handled=true ;;
      *" wait --for=condition=complete job/backup-cleanup "*)
        if [[ $MOCK_CLEANUP_FAIL = true ]]; then
          rm -f "$FIXTURE_ROOT/tar-data/images/public/stale.png"
          exit 1
        fi
        touch "$MOCK_LOG.cleaned"
        handled=true ;;
      *" rollout status deployment/search "*)
        [[ ${MOCK_PROJECTION_FAIL:-false} != true ]] || exit 1
        if [[ ${MOCK_SEARCH_DEPENDENCIES:-false} == true ]]; then
          jq -e '[.items[] | select(.metadata.name == "tags" or .metadata.name == "typesense")] |
            length == 2 and all(.[]; .spec.replicas > 0)' "$MOCK_LOG.deployments" > /dev/null \
            || exit 1
          mode=$(jq -r '.items[] | select(.metadata.name == "graphql") |
            .spec.template.spec.containers[] | select(.name == "graphql") |
            .env[] | select(.name == "MODE") | .value' "$MOCK_LOG.deployments")
          if [[ $mode == backup ]]; then
            [[ $(cat "$MOCK_LOG.projection-port") == 4001 ]] || exit 1
          else
            [[ $(cat "$MOCK_LOG.projection-port") == 4000 ]] || exit 1
          fi
        fi
        handled=true ;;
      *" rollout status deployment/graphql "*)
        [[ ${MOCK_RELEASE_ROLLOUT_FAIL:-false} != true ]] || exit 1
        if [[ ${MOCK_GRAPHQL_REOPEN_FAIL:-false} = true && -e $MOCK_LOG.reopening ]]; then exit 1; fi
        handled=true ;;
      *" rollout status deployment/recipes "*)
        [[ ${MOCK_RELEASE_RECIPES_ROLLOUT_FAIL:-false} != true ]] || exit 1
        handled=true ;;
      *" scale deployment/"*"--replicas="*)
        resource="${*: -2:1}"
        service="${resource#deployment/}"
        replicas="${*: -1}"
        transition_patch "deployment/$service" -p \
          "{\"spec\":{\"replicas\":${replicas#--replicas=}}}" > /dev/null || exit $?
        handled=true ;;
      *" replace -f "*recipe-db-deploy-update.json)
        if [[ ${MOCK_MIGRATION_HANDOFF_LEASE_UPDATE_FAIL:-false} == true &&
          $(jq -r '.metadata.annotations["recipe-db/phase"]' "${*: -1}") == migration-result-recorded &&
          ! -e $MOCK_LOG.migration-handoff-update-failed ]]; then
          touch "$MOCK_LOG.migration-handoff-update-failed"
          exit 1
        fi
        cp "${*: -1}" "$MOCK_LOG.lease"
        handled=true ;;
      *" set env deployment/graphql MODE=production "*)
        [[ $MOCK_RECOVERY_FAIL != true ]] || exit 1
        touch "$MOCK_LOG.reopening"
        jq '(.items[] | select(.metadata.name == "graphql").spec.template.spec.containers[0].env[0].value)="production"' \
          "$MOCK_LOG.deployments" > "$MOCK_LOG.deployments.next"
        mv "$MOCK_LOG.deployments.next" "$MOCK_LOG.deployments"
        handled=true ;;
      *" set env deployment/"*" MODE="*)
        service="${*: -3:1}"
        service=${service#deployment/}
        mode="${*: -2:1}"
        selected="${*: -1}"; selected="${selected#--containers=}"
        if [[ $service == graphql && ${MOCK_GRAPHQL_REOPEN_FAIL:-false} = true &&
          -e $MOCK_LOG.reopening ]]; then exit 1; fi
        jq --arg service "$service" --arg mode "${mode#MODE=}" --arg selected "$selected" \
          '(.items[] | select(.metadata.name == $service).spec.template.spec |
            (.containers[]?, .initContainers[]?) |
            select(.name == $selected).env[]? |
            select(.name == "MODE").value)=$mode' \
          "$MOCK_LOG.deployments" > "$MOCK_LOG.deployments.next"
        mv "$MOCK_LOG.deployments.next" "$MOCK_LOG.deployments"
        if [[ $service == graphql && $mode == MODE=backup &&
          ${MOCK_TRANSITION_ANCHOR_DRIFT:-false} == true && ! -e $MOCK_LOG.anchor-drift ]]; then
          jq '(.items[] | select(.metadata.name == "recipes").spec.template.spec.containers[0].image)="foreign-release"' \
            "$MOCK_LOG.deployments" > "$MOCK_LOG.deployments.next"
          mv "$MOCK_LOG.deployments.next" "$MOCK_LOG.deployments"
          touch "$MOCK_LOG.anchor-drift"
        fi
        handled=true ;;
      *" create -f "*copy-pod.json)
        pod_file="${*: -1}"
        cp "$pod_file" "$MOCK_LOG.copy-pod"
        touch "$MOCK_LOG.copy-pod-active"
        jq -e --arg command "trap 'exit 0' TERM QUIT; while :; do sleep 1; done" \
          '.spec.volumes[0].persistentVolumeClaim.readOnly == true and
          .spec.containers[0].volumeMounts[0].readOnly == true and
          .spec.automountServiceAccountToken == false and
          .spec.containers[0].command == ["sh","-ec",$command]' \
          "$pod_file" > /dev/null || exit 1
        handled=true ;;
      *" wait --for=condition=Ready pod/backup-copy-"*)
        if [[ ${MOCK_COPY_SCHEDULE_FAIL:-false} == true ]]; then
          printf 'Error from server (Unschedulable): selected PVCs cannot be mounted together\n' >&2
          exit 1
        fi
        if [[ ${MOCK_COPY_MOUNT_FAIL:-false} == true ]]; then
          printf 'MountVolume.SetUp failed for a selected PVC\n' >&2
          exit 1
        fi
        [[ ${MOCK_COPY_READY_FAIL:-false} != true ]] || exit 1
        handled=true ;;
      *" delete pod backup-copy-"*)
        [[ ${MOCK_COPY_DELETE_FAIL:-false} != true ]] || exit 1
        rm -f "$MOCK_LOG.copy-pod-active"
        handled=true ;;
      *" exec backup-copy-"*"tar -C /data/"*" -cf - ."*)
        [[ $MOCK_COPY_FAIL != true ]] || exit 1
        service="${*: -4:1}"
        service="${service#/data/}"
        tar -C "$FIXTURE_ROOT/tar-data/$service" -cf - .
        printf 'copy-complete %s\n' "$service" >> "$MOCK_LOG"
        handled=true ;;
    esac
    if $handled; then exit 0; fi
  fi
  case "$*" in
  *"get secret recipe-db-routes --ignore-not-found -o json"*)
    echo '{"metadata":{"name":"recipe-db-routes"}}' ;;
  *"get job helm-install-traefik -o json")
    jq -n '{spec:{template:{metadata:{annotations:{
      "helmcharts.helm.cattle.io/configHash":"SHA256=fixture"}}}},
      status:{conditions:[{type:"Complete",status:"True"}]}}' ;;
  *"get secrets -l owner=helm,name=traefik,status=deployed -o json")
    release=$(jq -cn --slurpfile values "$MOCK_LOG.helm-values" \
      --arg stale "${MOCK_HELM_STALE:-false}" --arg config_stale "${MOCK_HELM_CONFIG_STALE:-false}" \
      --arg extra_stale "${MOCK_HELM_EXTRA_STALE:-false}" '
      {info:{status:"deployed"},config:($values[0] |
        if $stale == "true" then .service.spec.type = "LoadBalancer" else . end |
        if $config_stale == "true" then .deployment.podAnnotations["recipe-db/ingress-transition"] = "stale" else . end |
        if $extra_stale == "true" then .service.spec.allocateLoadBalancerNodePorts = false else . end)}' \
      | gzip -c | base64 -w0 | base64 -w0)
    jq -n --arg release "$release" '{items:[{metadata:{labels:{
      "helmcharts.helm.cattle.io/configHash":"fixture",version:"1"}},data:{release:$release}}]}' ;;
  *"get service traefik -o json"*)
    if [[ ${MOCK_HELM_DRIFT_ONCE:-false} == true && -f $MOCK_LOG.clusterip-patched &&
      ! -f $MOCK_LOG.helm-drifted ]]; then
      printf 'LoadBalancer\n' > "$MOCK_LOG.service-type"
      touch "$MOCK_LOG.helm-drifted"
    fi
    service_type=$MOCK_SERVICE_TYPE
    if [[ $service_type == auto && -f $MOCK_LOG.service-type ]]; then
      service_type=$(cat "$MOCK_LOG.service-type")
    fi
    if [[ ${MOCK_SERVICE_DRIFT:-false} == true && $service_type == LoadBalancer ]]; then
      MOCK_EXTERNAL_IP=true
    elif [[ ${MOCK_SERVICE_TRANSIENT:-false} == true ]]; then
      count=$(cat "$MOCK_LOG.service-check-count" 2> /dev/null || echo 0)
      count=$((count + 1))
      echo "$count" > "$MOCK_LOG.service-check-count"
      if ((count < 3)); then MOCK_EXTERNAL_IP=true; else MOCK_EXTERNAL_IP=false; fi
    fi
    [[ ! -e $MOCK_LOG.ingress-nodeports-removed ]] || MOCK_NODEPORT=false
    jq -n --arg lan "$MOCK_LAN" --arg pi "${MOCK_PI:-false}" --arg type "$service_type" \
      --arg nodeport "$MOCK_NODEPORT" --arg allocate "$MOCK_ALLOCATE_NODEPORT" \
      --arg external "$MOCK_EXTERNAL_IP" --arg https "$MOCK_HTTPS" \
      --arg private_http "${MOCK_PRIVATE_HTTP:-false}" \
      --arg target_drift "$MOCK_TARGET_DRIFT" --arg protocol_drift "$MOCK_PROTOCOL_DRIFT" '
      (if $type != "auto" then $type
       elif $lan == "true" or $pi != "true" then "LoadBalancer" else "ClusterIP" end) as $effectiveType |
      {metadata:{resourceVersion:"42",name:"traefik",namespace:"kube-system"},
        spec:{selector:{"app.kubernetes.io/name":"traefik"},type:$effectiveType,
        allocateLoadBalancerNodePorts:($allocate == "true"),
        externalIPs:(if $external == "true" then ["192.0.2.1"] else [] end),
        ports:(if $https == "true" then
          [{name:"public-http",port:8081,targetPort:"public-http",protocol:"TCP"},
           {name:"websecure",port:8443,targetPort:"websecure",protocol:"TCP"}] +
          (if $private_http == "true" then
            [{name:"web",port:80,targetPort:"web",protocol:"TCP"}] else [] end)
          else [{name:"web",port:80,targetPort:"web",protocol:"TCP"}] end)}} |
      if $target_drift == "true" then .spec.ports[0].targetPort = "rest-internal" else . end |
      if $protocol_drift == "true" then .spec.ports[0].protocol = "UDP" else . end |
      if $nodeport == "true" and $effectiveType == "LoadBalancer"
        then .spec.ports |= map(. + {nodePort:30080}) else . end' ;;
  *"patch service traefik --type=strategic --patch-file "*restore-service-type-patch.json)
    [[ ${MOCK_SERVICE_TYPE_PATCH_FAIL:-false} != true ]] || exit 1
    if [[ ${MOCK_DRIFT_PATCH_FAIL_ONCE:-false} == true && -f $MOCK_LOG.helm-drifted &&
      ! -f $MOCK_LOG.drift-patch-failed ]]; then
      touch "$MOCK_LOG.drift-patch-failed"
      printf 'public-service-patch-failed ClusterIP\n' >> "$MOCK_LOG"
      exit 1
    fi
    patchfile="${*: -1}"
    jq -e --arg https "$MOCK_HTTPS" --arg private "${MOCK_PRIVATE_HTTP:-false}" '
      if .spec.type == "ClusterIP" then
        ([.spec.ports[].port] | sort) ==
          (if $https == "true" then
            (if $private == "true" then [80,8081,8443] else [8081,8443] end)
          else [80] end)
        and all(.spec.ports[]; .nodePort == null)
      else .spec.type == "LoadBalancer" and
        .spec.allocateLoadBalancerNodePorts == false end
    ' "$patchfile" > /dev/null || exit 1
    jq -r '.spec.type' "$patchfile" > "$MOCK_LOG.service-type"
    [[ $(cat "$MOCK_LOG.service-type") != ClusterIP ]] || touch "$MOCK_LOG.clusterip-patched"
    printf 'public-service-patch %s\n' "$(cat "$MOCK_LOG.service-type")" >> "$MOCK_LOG" ;;
  *"patch service traefik --type=strategic --patch-file "*)
    [[ ${MOCK_INGRESS_PATCH_FAIL:-false} != true ]] || exit 1
    jq -e --arg https "$MOCK_HTTPS" '.metadata.resourceVersion == "42" and
      ([.spec.ports[].port] | sort) == (if $https == "true" then [8081,8443] else [80] end)
      and all(.spec.ports[]; .nodePort == null)' "${*: -1}" > /dev/null || exit 1
    touch "$MOCK_LOG.ingress-nodeports-removed" ;;
  *"config view --minify -o jsonpath="*) printf 'https://127.0.0.1:6445' ;;
  *"get nodes -o json"*)
    if [[ ${MOCK_PI:-false} = true ]]; then
      echo '{"items":[{"metadata":{"name":"recipe-db-pi"},"spec":{"providerID":"k3s://recipe-db-pi"},"status":{"nodeInfo":{"architecture":"arm64"},"conditions":[{"type":"Ready","status":"True"}]}}]}'
      exit
    fi
    jq -n --arg bad "$MOCK_BAD_NODES" '{items:[{metadata:{name:"k3d-recipe-db-rehearsal-server-0"},
      spec:{providerID:(if $bad == "true" then "foreign" else "k3s://k3d-recipe-db-rehearsal-server-0" end)}}]}' ;;
  *"get deployments -o json"*)
    jq '{items:(["nats","recipes","search"] +
      (if .volumes.grafana then ["prometheus","grafana"] else [] end) |
      map({metadata:{name:.}}))}' "$VALUES" ;;
  *"get storageclass local-path "*)
    echo '{"metadata":{"name":"local-path"},"provisioner":"rancher.io/local-path","reclaimPolicy":"Delete"}' ;;
  *"get storageclass recipe-db-retained "*)
    if [[ ${MOCK_RETAINED_CLASS_MISSING:-false} == true && ! -e $MOCK_LOG.retained-class ]]; then
      exit 1
    fi
    echo '{"metadata":{"name":"recipe-db-retained","labels":{"app.kubernetes.io/part-of":"recipe-db"}},"provisioner":"rancher.io/local-path","parameters":{"nodePath":"/srv/recipe-db/storage"},"reclaimPolicy":"Retain","volumeBindingMode":"WaitForFirstConsumer","allowedTopologies":[{"matchLabelExpressions":[{"key":"kubernetes.io/hostname","values":["recipe-db-pi"]}]}]}' ;;
  *"create -f "*retained-storage-class.json)
    touch "$MOCK_LOG.retained-class" ;;
  *"patch storageclass "*) echo 'StorageClass fields are immutable' >&2; exit 1 ;;
  *"get persistentvolumeclaims -o json"* | *"get pvc -o json"*)
    if [[ -f $MOCK_LOG.pvcs ]]; then cat "$MOCK_LOG.pvcs"; else echo '{"items":[]}'; fi ;;
  *"get persistentvolumes -o json"* | *"get pv -o json"*)
    if [[ -f $MOCK_LOG.pvs ]]; then cat "$MOCK_LOG.pvs"; else echo '{"items":[]}'; fi ;;
  *"get namespace recipe-db --ignore-not-found -o json"*)
    if [[ $MOCK_FOREIGN_NAMESPACE = true ]]; then
      echo '{"metadata":{"labels":{}}}'
    elif [[ -f $MOCK_LOG.pvcs ]]; then
      echo '{"metadata":{"name":"recipe-db","labels":{"app.kubernetes.io/part-of":"recipe-db"}}}'
    fi ;;
  *"get namespace recipe-db --ignore-not-found -o name"*)
    if [[ -f $MOCK_LOG.pvcs ]]; then echo namespace/recipe-db; fi ;;
  *"get pvc recipe-db-acme --ignore-not-found -o json"*)
    if [[ $MOCK_FOREIGN_ACME == true ]]; then echo '{"metadata":{"labels":{}}}'; fi ;;
  *"get secret recipe-db-acme-contact --ignore-not-found -o json"*)
    if [[ $MOCK_FOREIGN_ACME_CONTACT == true ]]; then echo '{"metadata":{"labels":{}}}'; fi ;;
  *"get helmchartconfig traefik -o json"*)
    if [[ $MOCK_FOREIGN_HELM = true ]]; then
      echo '{"metadata":{"labels":{"owner":"someone-else"}}}'
    elif [[ -f $MOCK_LOG.helm-values ]]; then
      jq -n --rawfile values "$MOCK_LOG.helm-values" '{
        apiVersion:"helm.cattle.io/v1",kind:"HelmChartConfig",
        metadata:{name:"traefik",namespace:"kube-system",
          labels:{"app.kubernetes.io/part-of":"recipe-db"}},
        spec:{valuesContent:$values}}'
    fi ;;
  *"get helmchartconfig traefik --ignore-not-found -o json"*)
    if [[ ${MOCK_HELM_READ_FAIL:-false} == true ]]; then
      [[ ! -f $MOCK_LOG.helm-read-seen ]] || exit 1
      touch "$MOCK_LOG.helm-read-seen"
    fi
    if [[ $MOCK_FOREIGN_HELM = true ]]; then
      echo '{"metadata":{"labels":{"owner":"someone-else"}}}'
    elif [[ -f $MOCK_LOG.helm-values ]]; then
      jq -n --rawfile values "$MOCK_LOG.helm-values" '{
        apiVersion:"helm.cattle.io/v1",kind:"HelmChartConfig",
        metadata:{name:"traefik",namespace:"kube-system",
          labels:{"app.kubernetes.io/part-of":"recipe-db"}},
        spec:{valuesContent:$values}}'
    fi ;;
  *"get deployment traefik -o json"*)
    if [[ $MOCK_HELM_PENDING = true ]]; then echo '{}'; exit; fi
    if [[ $MOCK_HELM_DELAYED = true && ! -f ${MOCK_LOG%/*}/helm-observed ]]; then
      touch "${MOCK_LOG%/*}/helm-observed"
      echo '{}'
      exit
    fi
    checksum=$(cat "$MOCK_LOG.route-checksum")
    if [[ $MOCK_STALE_ROUTES = true && ! -f ${MOCK_LOG%/*}/routes-observed ]]; then
      touch "${MOCK_LOG%/*}/routes-observed"
      checksum=old-routes
    fi
    echo '{"spec":{"template":{"spec":{"containers":[{
      "name":"traefik","image":"docker.io/traefik:v3.7.16@sha256:1336e85aaed293bd63d005086e0dd013b04078b26aaeb1c18b26a2f928af7e65",
      "args":["--providers.file.filename=/etc/recipe-db/routes.yml"],
      "ports":[{"containerPort":3000}],"volumeMounts":[{"mountPath":"/etc/recipe-db"}]}],
      "volumes":[{"name":"recipe-db-routes","secret":{"secretName":"recipe-db-routes"}}]}}}}' |
      jq --arg checksum "$checksum" --argjson https "$(jq 'has("https")' "$VALUES")" '
        .spec.template.metadata.annotations["recipe-db/routes-checksum"] = $checksum |
        if $https then
          .spec.template.spec.containers[0].args += ["--certificatesresolvers.letsencrypt.acme.email=$(ACME_ACCOUNT_EMAIL)"] |
          .spec.template.spec.containers[0].env = [{name:"ACME_ACCOUNT_EMAIL",
            valueFrom:{secretKeyRef:{name:"recipe-db-acme-contact",key:"email"}}}]
        else . end' ;;
  *"create -f "*lease.json*)
    [[ $MOCK_LOCK != true ]] || exit 1
    lock_file="${*: -1}"
    jq '.metadata.namespace="kube-system" | .metadata.uid="lease-uid" |
      .metadata.resourceVersion="42"' "$lock_file" > "$MOCK_LOG.lease"
    ;;
  *"get lease recipe-db-deploy"*)
    [[ -f $MOCK_LOG.lease ]] || exit 0
    if [[ $MOCK_LOCK_OWNER_CHANGE = true ]]; then
      jq '.spec.holderIdentity="foreign-operation"' "$MOCK_LOG.lease"
    else
      cat "$MOCK_LOG.lease"
    fi ;;
  *"create -f "*recovery-command-create.json)
    jq '.metadata.namespace="kube-system" | .metadata.uid="recovery-command-uid" |
      .metadata.resourceVersion="1"' "${*: -1}" > "$MOCK_LOG.recovery-command-lease" ;;
  *"get lease recipe-db-recovery-command"*)
    [[ ! -f $MOCK_LOG.recovery-command-lease ]] || cat "$MOCK_LOG.recovery-command-lease" ;;
  *"replace -f "*recovery-heartbeat-next.json)
    jq -e --slurpfile current "$MOCK_LOG.recovery-command-lease" '
      .spec.holderIdentity == $current[0].spec.holderIdentity
      and .metadata.uid == $current[0].metadata.uid
    ' "${*: -1}" > /dev/null || exit 1
    jq '.metadata.resourceVersion="2"' "${*: -1}" > "$MOCK_LOG.recovery-command-lease" ;;
  *"delete --raw /apis/coordination.k8s.io/v1/namespaces/kube-system/leases/recipe-db-recovery-command"*)
    jq -e --slurpfile current "$MOCK_LOG.recovery-command-lease" '
      .preconditions.uid == $current[0].metadata.uid and
      .preconditions.resourceVersion == $current[0].metadata.resourceVersion
    ' "${*: -1}" > /dev/null || exit 1
    rm -f "$MOCK_LOG.recovery-command-lease" ;;
  *"delete --raw /apis/coordination.k8s.io/v1/namespaces/kube-system/leases/recipe-db-deploy"*)
    jq -e --slurpfile current "$MOCK_LOG.lease" '
      .preconditions.uid == $current[0].metadata.uid and
      .preconditions.resourceVersion == $current[0].metadata.resourceVersion
    ' "${*: -1}" > /dev/null || exit 1
    phase=$(jq -r '.metadata.annotations["recipe-db/phase"]' "$MOCK_LOG.lease")
    rm -f "$MOCK_LOG.lease"
    if [[ ${MOCK_REOPEN_CLOSEOUT_KILL:-false} == true && $phase == migration-reopened ]]; then
      kill -KILL "$PPID"
    fi ;;
  *"rollout status "*)
    if [[ ${MOCK_ROUTE_SECRET_REQUIRED:-false} == true && $* == *"deployment/traefik"* &&
      ! -f $MOCK_LOG.routes-applied ]]; then
      exit 1
    fi
    if [[ ${MOCK_REOPEN_TRAEFIK_ROLLOUT_FAIL:-false} == true &&
      $* == *"deployment/traefik"* && -f $MOCK_LOG.clusterip-patched &&
      $(cat "$MOCK_LOG.service-type") == LoadBalancer ]]; then
      exit 1
    fi
    [[ $MOCK_ROLLOUT != true ]] ;;
  *"create secret generic recipe-db-routes"*)
    for argument in "$@"; do
      case "$argument" in
        --from-file=routes.yml=*)
          route_file=${argument#--from-file=routes.yml=}
          jq '.http.routers' "$route_file" > "$MOCK_LOG.routers"
          jq -e --slurpfile config "${route_file%/*}/config.json" --rawfile ingress "${route_file%/*}/graphql-ingress-secret" \
            '. as $root
            | all($root.http.routers | keys[];
              . == "traefik" or . == "graphql-internal" or startswith("grafana-")
              or . == "browse-maintenance" or . == "oauth2-public"
              or . == "public-oauth2-public" or . == "recipes-public"
              or . == "images-public" or . == "graphql" or . == "graphql-cookie"
              or . == "graphql-bearer" or . == "browse" or . == "pwa"
              or . == "pwa-internal" or . == "images" or . == "design"
              or . == "recipes-edit" or . == "images-edit" or . == "mcp")
            and all($root.http.services | keys[];
              . == "recipe-db-graphql-projection" or . == "grafana" or . == "oauth2-proxy"
              or . == "browse-maintenance"
              or . == "recipe-db-recipes" or . == "recipe-db-images"
              or . == "recipe-db-graphql" or . == "recipe-db-browse"
              or . == "recipe-db-design" or . == "recipe-db-recipes-edit"
              or . == "recipe-db-images-edit" or . == "recipe-db-pwa"
              or . == "recipe-db-mcp" or . == "recipes")
            and all($root.http.routers[];
              ((.entrypoints // []) | index("websecure") == null)
              or .service == "oauth2-proxy")
            and (if ($config[0].runtime | has("googleOAuthClientId")) | not then
              .http.middlewares["oauth2-forward-auth"] == null and
              .http.routers["oauth2-public"] == null and
              .http.routers["graphql-cookie"] == null and
              .http.services["oauth2-proxy"] == null
            else .http.middlewares["oauth2-forward-auth"].forwardAuth.address == "http://oauth2-proxy.recipe-db.svc.cluster.local/oauth2/auth" end)
            and .http.routers["graphql-internal"] == {
              rule:"PathPrefix(`/graphql`)",entrypoints:["rest-internal"],
              service:"recipe-db-graphql-projection",middlewares:["graphql-ingress"]}
            and .http.services["recipe-db-graphql-projection"].loadBalancer.servers[0].url ==
              "http://graphql-projection.recipe-db.svc.cluster.local:4000"
            and (if .http.routers["restore-public-barrier"] != null then
              .http.routers["restore-public-barrier"].rule == "PathPrefix(`/`)" and
              .http.routers.graphql == null
            else .http.routers.graphql == null end)
            and .http.middlewares["graphql-ingress"].headers.customRequestHeaders["X-Internal-Ingress-Token"] == ($ingress | rtrimstr("\n"))' \
            "$route_file" > /dev/null || exit 1
          cp "$route_file" "$MOCK_LOG.restore-routes" ;;
      esac
    done
    echo '{"kind":"Secret","data":{}}' ;;
  *"create secret generic recipe-db-runtime"*)
    for argument in "$@"; do
      case "$argument" in
        --from-file=graphql-ingress-secret=*)
          jq -eRs 'test("^[A-Za-z0-9_-]{43}\\z")' \
            "${argument#--from-file=graphql-ingress-secret=}" > /dev/null || exit 1 ;;
        --from-file=grafana-admin-password=*)
          path=${argument#--from-file=grafana-admin-password=}
          sha256sum "$path" | cut -d ' ' -f1 >> "$MOCK_LOG.grafana-key-checksums"
          jq -n --arg password "$(base64 -w0 "$path")" '{
            metadata:{namespace:"recipe-db",labels:{"app.kubernetes.io/part-of":"recipe-db"}},
            data:{"grafana-admin-password":$password}}' > "$MOCK_LOG.runtime-secret" ;;
        --from-file=typesense-api-key=*)
          path=${argument#--from-file=typesense-api-key=}
          jq -eRs 'test("^[0-9a-f]{64}\\n?\\z")' "$path" > /dev/null || exit 1
          sha256sum "$path" | cut -d ' ' -f1 >> "$MOCK_LOG.typesense-key-checksums"
          sha256sum "${path%/*}/template-values.json" | cut -d ' ' -f1 >> "$MOCK_LOG.input-checksums"
          sha256sum "${path%/*}/rendered-base.yml" | cut -d ' ' -f1 >> "$MOCK_LOG.render-checksums" ;;
        --from-file=oauth2-cookie-secret=*)
          jq -eRs 'test("^[A-Za-z0-9_-]+$")' \
            "${argument#--from-file=oauth2-cookie-secret=}" > /dev/null || exit 1 ;;
      esac
    done
    echo '{"kind":"Secret","data":{}}' ;;
  *"create secret generic recipe-db-acme-contact"*)
    if [[ ${MOCK_ACME_CONTACT_ERROR:-false} == true ]]; then
      echo 'unsafe-private-contact' >&2
      exit 1
    fi
    echo '{"kind":"Secret","data":{}}' ;;
  *"create namespace "* | *"create secret "*) echo '{"kind":"Secret","data":{}}' ;;
  *"apply -f -")
    input=$(cat)
    if [[ $MOCK_SECRET_ERROR = true ]]; then
      # Namespace creation is also piped through apply; fail only after acquiring the lock.
      if grep -q 'create -f .*lease.json' "$MOCK_LOG"; then
        echo 'unsafe-private-secret-contents' >&2
        exit 1
      fi
    fi
    if jq -e '.kind == "Secret" and .metadata.name == "recipe-db-routes"' \
      <<< "$input" > /dev/null 2>&1; then
      touch "$MOCK_LOG.routes-applied"
      printf 'route-secret-applied\n' >> "$MOCK_LOG"
    fi ;;
  *"apply -f "*kubernetes-routes.yml)
    cp "${*: -1}" "$MOCK_LOG.kubernetes-routes" ;;
  *"get ingressroutes.traefik.io"*)
    if [[ -f $MOCK_LOG.kubernetes-routes-existing ]]; then
      cat "$MOCK_LOG.kubernetes-routes-existing"
    elif [[ -s $MOCK_LOG.kubernetes-routes ]]; then
      yq -o=json -I=0 '.' "$MOCK_LOG.kubernetes-routes" \
        | jq -s --arg drift "${MOCK_KUBERNETES_ROUTE_RESOURCE_DRIFT:-false}" '
          [.[] | .metadata.uid=("mock-uid-" + .metadata.name) |
            if $drift == "true" and .metadata.name == "route-recipes-public"
            then .spec.routes[0].services[0].name = "unexpected-service"
            else . end] | {items:.}'
    else
      echo '{"items":[]}'
    fi ;;
  *"delete ingressroute.traefik.io"*)
    [[ ${MOCK_ROUTE_DELETE_FAIL:-false} != true ]] || exit 1 ;;
  *"apply -f "*restore-ingress-config.yml)
    [[ ${MOCK_INGRESS_CONFIG_APPLY_FAIL:-false} != true ]] || exit 1
    yq -o=json -I=0 '.spec.valuesContent | from_yaml' "${*: -1}" \
      > "$MOCK_LOG.helm-values"
    jq -c . "$MOCK_LOG.helm-values" >> "$MOCK_LOG.helm-values-history"
    jq -r '.service.spec.type' "$MOCK_LOG.helm-values" > "$MOCK_LOG.service-type"
    printf 'public-service-type %s\n' "$(cat "$MOCK_LOG.service-type")" >> "$MOCK_LOG" ;;
  *"apply -f "*infrastructure.yml)
    last="${*: -1}"
    if yq -e 'select(.metadata.namespace != "kube-system")' "$last" > /dev/null; then exit 1; fi
    yq -o=json -I=0 'select(.kind == "HelmChartConfig").spec.valuesContent | from_yaml' \
      "$last" > "$MOCK_LOG.infrastructure-helm-values"
    yq -r 'select(.kind == "HelmChartConfig").spec.valuesContent |
      from_yaml | .deployment.podAnnotations."recipe-db/routes-checksum"' \
      "$last" > "$MOCK_LOG.route-checksum"
    yq -o=json -I=0 'select(.kind == "HelmChartConfig").spec.valuesContent | from_yaml' \
      "$last" > "$MOCK_LOG.helm-values"
    jq -r '.service.spec.type' "$MOCK_LOG.helm-values" > "$MOCK_LOG.service-type"
    cat "$MOCK_LOG.route-checksum" >> "$MOCK_LOG.route-checksums"
    [[ $* == *"--namespace kube-system apply"* ]] ;;
  *"apply -f "*application.yml)
    if [[ -f $MOCK_LOG.cleanup-job ]]; then
      echo 'backup-cleanup Job template is immutable' >&2
      exit 1
    fi
    last="${*: -1}"
    if yq -e 'select(.metadata.namespace == "kube-system")' "$last" > /dev/null; then exit 1; fi
    yq -r 'select(.kind == "Deployment").spec.template.metadata.annotations."recipe-db/secrets-checksum"' \
      "$last" >> "$MOCK_LOG.checksums"
    if [[ ${MOCK_PI:-false} = true ]]; then
      yq -o=json -I=0 'select(.kind == "PersistentVolumeClaim")' "$last" > "$MOCK_LOG.applied-pvcs"
    fi ;;
  *"get deployments,pods,jobs,pvc"* | *"get events "*) echo safe-status ;;
  *"config current-context") echo explicit-pi ;;
  *"config view --minify --flatten --raw") echo private-pi-kubeconfig ;;
  *) ;;
esac
EOF
  cat > bin/oras << 'EOF'
  #!/usr/bin/env bash
  printf 'oras %s\n' "$*" >> "$MOCK_LOG"
  artifact_revision() {
    case "$1" in
      *"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        printf '%s' "${MOCK_SOURCE_REVISION:-$MOCK_REVISION}" ;;
      *) printf '%s' "$MOCK_REVISION" ;;
    esac
  }
  mock_release() {
    if [[ $MOCK_MULTI_MIGRATIONS = true ]]; then
      jq -n --arg revision "$(artifact_revision "$release")" \
        --arg missing "$MOCK_MISSING_MIGRATION" '{schemaVersion:2,revision:$revision,images:{
        recipes:("ghcr.io/dhhyi/recipe-db-recipes@sha256:"+("b"*64)),
        images:("ghcr.io/dhhyi/recipe-db-images@sha256:"+("b"*64)),
        graphql:("ghcr.io/dhhyi/recipe-db-graphql@sha256:"+("b"*64)),
        tags:("ghcr.io/dhhyi/recipe-db-tags@sha256:"+("b"*64)),
        search:("ghcr.io/dhhyi/recipe-db-search@sha256:"+("b"*64)),
        browse:("ghcr.io/dhhyi/recipe-db-browse@sha256:"+("b"*64))},
        migrations:[
          {service:"recipes",fromVersion:1,toVersion:2,timeoutSeconds:300,
            image:("ghcr.io/dhhyi/recipe-db-migrator-recipes-1-to-2@sha256:"+("e"*64))},
          (if $missing == "true" then empty else
            {service:"recipes",fromVersion:2,toVersion:3,timeoutSeconds:300,
              image:("ghcr.io/dhhyi/recipe-db-migrator-recipes-2-to-3@sha256:"+("d"*64))}
          end),
          {service:"images",fromVersion:1,toVersion:2,timeoutSeconds:300,
            image:("ghcr.io/dhhyi/recipe-db-migrator-images-1-to-2@sha256:"+("c"*64))},
          {service:"tags",fromVersion:1,toVersion:2,timeoutSeconds:300,
            image:("ghcr.io/dhhyi/recipe-db-migrator-tags-1-to-2@sha256:"+("f"*64))}
        ]}' > "$output"
    elif [[ $MOCK_MIGRATIONS = true ]]; then
      jq -n --arg revision "$(artifact_revision "$release")" '{schemaVersion:2,revision:$revision,images:{
        recipes:("ghcr.io/dhhyi/recipe-db-recipes@sha256:"+("b"*64)),
        images:("ghcr.io/dhhyi/recipe-db-images@sha256:"+("b"*64)),
        graphql:("ghcr.io/dhhyi/recipe-db-graphql@sha256:"+("b"*64)),
        tags:("ghcr.io/dhhyi/recipe-db-tags@sha256:"+("b"*64)),
        search:("ghcr.io/dhhyi/recipe-db-search@sha256:"+("b"*64)),
        browse:("ghcr.io/dhhyi/recipe-db-browse@sha256:"+("b"*64))},
        migrations:[{service:"images",fromVersion:1,toVersion:2,timeoutSeconds:300,
          image:("ghcr.io/dhhyi/recipe-db-migrator-images-1-to-2@sha256:"+("c"*64))}]}' \
        > "$output"
    else
      jq -n --arg revision "$(artifact_revision "$release")" '{schemaVersion:2,revision:$revision,images:{
    recipes:("ghcr.io/dhhyi/recipe-db-recipes@sha256:"+("b"*64)),
    images:("ghcr.io/dhhyi/recipe-db-images@sha256:"+("b"*64)),
    graphql:("ghcr.io/dhhyi/recipe-db-graphql@sha256:"+("b"*64)),
    tags:("ghcr.io/dhhyi/recipe-db-tags@sha256:"+("b"*64)),
    search:("ghcr.io/dhhyi/recipe-db-search@sha256:"+("b"*64)),
    browse:("ghcr.io/dhhyi/recipe-db-browse@sha256:"+("b"*64))},migrations:[]}' > "$output"
  fi
  if [[ ${MOCK_RECOVERY_GATEWAY:-false} == true ]]; then
    jq '.images.mcp=("ghcr.io/dhhyi/recipe-db-mcp@sha256:"+("b"*64))' "$output" > "$output.next"
    mv "$output.next" "$output"
  fi
  if [[ ${MOCK_RELEASE_SCHEMA_3:-false} == true ]]; then
    jq '.schemaVersion=3 | .smokeTest=("ghcr.io/dhhyi/recipe-db-smoke-test@sha256:"+("f"*64))' "$output" > "$output.next"
    mv "$output.next" "$output"
  fi
}
if [[ $1 == manifest && $2 == fetch ]]; then
  [[ ${MOCK_RELEASE_PULL_FAIL:-false} != true ||
    $3 != ghcr.io/dhhyi/recipe-db-releases@* ]] || exit 1
  [[ ${MOCK_IMAGE_INDEX_FAIL:-false} != true ||
    $3 == ghcr.io/dhhyi/recipe-db-releases@* ]] || exit 1
  if [[ $3 == ghcr.io/dhhyi/recipe-db-releases@* ]]; then
    release=$3
    payload=$(mktemp)
    output=$payload
    mock_release
    layer_digest=$(sha256sum "$payload" | cut -d ' ' -f1)
    size=$(wc -c < "$payload")
    rm -f "$payload"
    jq -n --arg shape "$MOCK_SHAPE" --arg revision "$(artifact_revision "$3")" \
      --arg digest "sha256:$layer_digest" --argjson size "$size" '{
      schemaVersion:2,artifactType:"application/vnd.dhhyi.recipe-db.release.v1+json",
      annotations:{"org.opencontainers.image.source":"https://github.com/dhhyi/recipe-db",
        "org.opencontainers.image.revision":$revision},
      layers:[{mediaType:"application/json",digest:$digest,size:$size,
        annotations:{"org.opencontainers.image.title":(if $shape == "true" then "../escape" else "release.json" end)}}]}'
  else
    incomplete=$MOCK_INCOMPLETE_INDEX
    [[ ${MOCK_SMOKE_INCOMPLETE_INDEX:-false} != true || $3 != *recipe-db-smoke-test@* ]] || incomplete=true
    jq -n --arg incomplete "$incomplete" '{schemaVersion:2,manifests:(
      [{platform:{os:"linux",architecture:"amd64"},digest:("sha256:"+("c"*64))},
       {platform:{os:"unknown",architecture:"unknown"},digest:("sha256:"+("d"*64))}] +
      (if $incomplete == "true" then [] else
        [{platform:{os:"linux",architecture:"arm64"},digest:("sha256:"+("e"*64))}] end))}'
  fi
elif [[ $# == 5 && $1 == blob && $2 == fetch && $3 == --output &&
  $5 == ghcr.io/dhhyi/recipe-db-releases@sha256:* ]]; then
  expected_digest=${5##*@}
  fetched=false
  for candidate in a c d e; do
    case "$candidate" in
      a) release=ghcr.io/dhhyi/recipe-db-releases@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ;;
      c) release=ghcr.io/dhhyi/recipe-db-releases@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc ;;
      d) release=ghcr.io/dhhyi/recipe-db-releases@sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd ;;
      e) release=ghcr.io/dhhyi/recipe-db-releases@sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee ;;
    esac
    payload=$(mktemp)
    output=$payload
    mock_release
    actual_digest="sha256:$(sha256sum "$payload" | cut -d ' ' -f1)"
    if [[ $actual_digest == "$expected_digest" ]]; then
      cp "$payload" "$4"
      fetched=true
      rm -f "$payload"
      break
    fi
    rm -f "$payload"
  done
  [[ $fetched == true ]] || exit 1
elif [[ $# == 4 && $1 == pull && $2 == ghcr.io/dhhyi/recipe-db-releases@sha256:* && $3 == --output ]]; then
  release=$2
  output=$4/release.json
  mock_release
else
  exit 1
fi
EOF
  cat > bin/ytt << 'EOF'
#!/usr/bin/env bash
printf 'ytt %s\n' "$*" >> "$MOCK_LOG"
while [[ $1 != --data-values-file ]]; do shift; done
if jq -e 'has("artifact")' "$2" > /dev/null; then jq -r '.artifact' "$2" >> "$MOCK_LOG.rendered-artifacts"; fi
if jq -e 'has("config")' "$2" > /dev/null; then
  jq -e 'keys == ["artifact","config","files","projects","release"]
    and (.files | del(.grafanaTraefik) | keys) == ["designNginx","grafanaDashboards","grafanaDatasources",
      "grafanaDiagnostics","grafanaOverview","maintenanceHtml","maintenanceNginx",
      "nats","oauthConfig","prometheusConfig"]
    and (if .files | has("grafanaTraefik") then
      .files.grafanaTraefik | type == "string" and length > 0
      else true end)' "$2" > /dev/null || exit 1
  if [[ $MOCK_RESTORE == true ]]; then
    jq -c '. as $input |
      (["graphql","recipes","images","tags","search","browse","nats","typesense","browse-maintenance"] +
        (if .config.runtime.googleOAuthClientId then ["redis","oauth2-proxy"] else [] end))[] |
      . as $name | select($name != (env.MOCK_RESTORE_MISSING_WORKLOAD // "")) |
      ($input.config.volumes | has($name)) as $durable |
      {apiVersion:"apps/v1",kind:"Deployment",metadata:{name:$name,namespace:"recipe-db",
        labels:{"app.kubernetes.io/part-of":"recipe-db","app.kubernetes.io/name":$name}},
        spec:{replicas:1,template:{metadata:{annotations:{"recipe-db/release":$input.artifact}},
          spec:{containers:([{name:$name,image:($input.release.images[$name] // "infrastructure"),
            env:([{name:"MODE",value:"production"}] +
              (if $name == "browse" then [{name:"GRAPHQL_URL",value:"http://traefik/graphql"}] else [] end))}] +
            (if env.MOCK_RESTORE_STORAGE_HELPERS == "true" and (["recipes","images","tags"] | index($name)) then
              [{name:"storage-version",image:"infrastructure",env:[{name:"MODE",value:"production"}]}]
             else [] end)),volumes:[]}}}} |
      if $durable then
        .spec.template.spec.containers[0].volumeMounts=[{name:"data",mountPath:"/data"}]
        | .spec.template.spec.volumes=[{name:"data",persistentVolumeClaim:{claimName:$name}}]
      else . end |
      if env.MOCK_STARTUP_GROUPS == "true" then
        .metadata.labels["recipe-db.io/startup-group"] =
          (if (["nats","typesense","redis"] | index($name)) then "foundation"
           elif $name == "search" then "projection"
           elif (["graphql","browse","browse-maintenance","oauth2-proxy"] | index($name)) then "gateway"
           else "backend" end)
      else . end |
      if env.MOCK_RESTORE_STORAGE_HELPERS == "true" and (["recipes","images","tags"] | index($name)) then
        .spec.template.spec.initContainers=[
          {name:"storage-version-gate",image:"infrastructure",env:[{name:"MODE",value:"production"}]},
          {name:"unrelated",image:"infrastructure",env:[{name:"MODE",value:"custom"}]}]
      elif env.MOCK_RESTORE_UNRELATED_INIT == "true" and $name == "recipes" then
        .spec.template.spec.initContainers=[{name:"unrelated",image:"infrastructure",env:[{name:"MODE",value:"custom"}]}]
      else . end' "$2" | while IFS= read -r doc; do
        printf '%s\n---\n' "$doc"
      done
    if [[ ${MOCK_PI:-false} != true ]]; then
      jq -c '.config.volumes | keys[] | {apiVersion:"v1",kind:"PersistentVolumeClaim",
        metadata:{name:.,namespace:"recipe-db"},spec:{}}' "$2" | while IFS= read -r doc; do
          printf '%s\n---\n' "$doc"
        done
    fi
    printf 'apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: nats-init\n  namespace: recipe-db\n  labels:\n    app.kubernetes.io/part-of: recipe-db\nspec:\n  template:\n    spec:\n      containers:\n        - name: provision\n          image: ghcr.io/dhhyi/recipe-db-graphql@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n          args: [provision-events]\n      volumes: []\n---\n'
    printf 'apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: backup-cleanup\n  namespace: recipe-db\n  labels:\n    app.kubernetes.io/part-of: recipe-db\nspec:\n  suspend: true\n---\n'
  elif [[ $MOCK_RELEASE_LIFECYCLE = true ]]; then
    jq -c '. as $input |
      (["graphql","recipes","images","tags","search","browse","nats","typesense","browse-maintenance"] +
        (if env.MOCK_MIGRATION_INFRASTRUCTURE == "true" and .config.runtime.googleOAuthClientId
         then ["redis","oauth2-proxy"] else [] end))[] |
      . as $name | ($input.config.volumes | has($name)) as $durable |
      {apiVersion:"apps/v1",kind:"Deployment",metadata:{name:$name,namespace:"recipe-db"},
        spec:{replicas:1,template:{
          metadata:{annotations:{"recipe-db/release":$input.artifact}},
          spec:{
            containers:[{name:$name,image:($input.release.images[$name] // "infrastructure"),
              env:([{name:"MODE",value:"production"}] +
                (if $durable then [{name:"DATA_LOCATION",value:"/data"}] else [] end) +
                (if $name == "browse" then [{name:"GRAPHQL_URL",value:"http://traefik/graphql"}] else [] end)),
              volumeMounts:(if $durable then [{name:"data",mountPath:"/data"}] else [] end)}],
            volumes:(if $durable then [{name:"data",persistentVolumeClaim:{claimName:$name}}] else [] end)
          }
        }}
      } |
      if env.MOCK_STARTUP_GROUPS == "true" then
        .metadata.labels["recipe-db.io/startup-group"] =
          (if (["nats","typesense","redis"] | index($name)) then "foundation"
           elif $name == "search" then "projection"
           elif (["graphql","browse","browse-maintenance","oauth2-proxy"] | index($name)) then "gateway"
           else "backend" end)
      else . end' "$2" |
      while IFS= read -r doc; do printf '%s\n---\n' "$doc"; done
    printf 'apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: nats-init\n  namespace: recipe-db\n  labels:\n    app.kubernetes.io/part-of: recipe-db\nspec:\n  template:\n    spec:\n      containers:\n        - name: provision\n          image: ghcr.io/dhhyi/recipe-db-graphql@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n          args: [provision-events]\n      volumes: []\n---\n'
    printf 'apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: backup-cleanup\n  namespace: recipe-db\n  labels:\n    app.kubernetes.io/part-of: recipe-db\nspec:\n  suspend: true\n---\n'
    if [[ $MOCK_MIGRATIONS = true ]]; then
      jq -c '
        . as $input |
        .release.migrations[] as $migration |
        ($input.release.revision) as $revision |
        {
          apiVersion:"batch/v1",
          kind:"Job",
          metadata:{
            name:("migration-" + $revision[0:12] + "-" + $migration.image[-40:]),
            namespace:$input.config.namespace,
            labels:{
              "app.kubernetes.io/part-of":"recipe-db",
              "app.kubernetes.io/name":"migration",
              "recipe-db/migration":"staged",
              "recipe-db/revision":$revision
            },
            annotations:{
              "recipe-db/release":$input.artifact,
              "recipe-db/revision":$revision,
              "recipe-db/migration-service":$migration.service,
              "recipe-db/migration-from-version":($migration.fromVersion|tostring),
              "recipe-db/migration-to-version":($migration.toVersion|tostring)
            }
          },
          spec:{
            suspend:true,
            activeDeadlineSeconds:$migration.timeoutSeconds,
            backoffLimit:0,
            template:{
              metadata:{labels:{
                "app.kubernetes.io/part-of":"recipe-db",
                "app.kubernetes.io/name":"migration",
                "recipe-db/migration":"staged",
                "recipe-db/revision":$revision
              }},
              spec:{
                restartPolicy:"Never",
                automountServiceAccountToken:false,
                containers:[{
                  name:"migration",
                  image:$migration.image,
                  resources:$input.config.resources,
                  volumeMounts:[{name:"data",mountPath:"/data"}]
                }],
                volumes:[{
                  name:"data",
                  persistentVolumeClaim:{claimName:$migration.service}
                }]
              }
            }
          }
        }
      ' "$2" | tee "$MOCK_LOG.migration-template.json" \
        | while IFS= read -r doc; do printf '%s\n---\n' "$doc"; done
    fi
  elif [[ $MOCK_BACKUP = true ]]; then
    jq -c '. as $input |
      (["graphql","recipes","images","tags","search","browse"] +
        (if env.MOCK_MIGRATION_INFRASTRUCTURE == "true" then
          ["nats","typesense","browse-maintenance"] +
          (if .config.runtime.googleOAuthClientId then ["redis","oauth2-proxy"] else [] end)
         elif env.MOCK_STARTUP_GROUPS == "true" then
          (["nats","typesense","browse-maintenance"] +
            (if env.MOCK_RECOVERY_GATEWAY == "true" then ["mcp"] else [] end)) else [] end))[] as $name |
      {apiVersion:"apps/v1",kind:"Deployment",metadata:{name:$name},
        spec:{replicas:1,template:{metadata:{annotations:{"recipe-db/release":$input.artifact}}}}} |
      if env.MOCK_STARTUP_GROUPS == "true" then
        .metadata.labels["recipe-db.io/startup-group"] =
          (if (["nats","typesense","redis"] | index($name)) then "foundation"
           elif $name == "search" then "projection"
           elif (["graphql","browse","browse-maintenance","oauth2-proxy","mcp"] | index($name)) then "gateway"
           else "backend" end)
      else . end' "$2" | while IFS= read -r doc; do printf '%s\n---\n' "$doc"; done
    printf 'apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: backup-cleanup\n  namespace: recipe-db\n  labels:\n    app.kubernetes.io/part-of: recipe-db\nspec:\n  suspend: true\n'
  else
    jq -n --arg config "${MOCK_RENDERED_CONFIG:-original}" \
      '{apiVersion:"v1",kind:"ConfigMap",metadata:{name:"release"},data:{config:$config}}' | yq -P
    printf '%s\n' '---'
    printf 'apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: recipes\nspec:\n  template:\n    metadata:\n      annotations: {}\n'
  fi
  if jq -e '.config.volumes | has("grafana")' "$2" > /dev/null; then
    printf '\n---\n'
    jq -c '. as $input | ["prometheus","grafana"][] as $name |
      {apiVersion:"apps/v1",kind:"Deployment",
        metadata:{name:$name,namespace:"recipe-db",labels:{"app.kubernetes.io/part-of":"recipe-db",
          "recipe-db.io/startup-group":"foundation"}},
        spec:{replicas:1,template:{metadata:{annotations:{"recipe-db/release":$input.artifact}},
          spec:{containers:[{name:$name,image:"infrastructure"}],volumes:[]}}}}' "$2" |
      while IFS= read -r doc; do printf '%s\n---\n' "$doc"; done
    printf 'apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: grafana-public-share\n  namespace: recipe-db\n  labels:\n    app.kubernetes.io/part-of: recipe-db\nspec:\n  template:\n    spec:\n      containers: []\n---\n'
  fi
  if [[ ${MOCK_PI:-false} = true ]]; then
    while IFS= read -r name; do
      printf '%s\n' '---'
      jq --arg name "$name" '{
        apiVersion:"v1",kind:"PersistentVolumeClaim",
        metadata:{name:$name,namespace:.config.namespace,
          labels:{"app.kubernetes.io/part-of":"recipe-db"}},
        spec:{storageClassName:.config.storageClass,accessModes:["ReadWriteOnce"],
          volumeMode:"Filesystem",resources:{requests:{storage:.config.volumes[$name]}}}
      }' "$2"
    done < <(jq -r '.config.volumes | keys[]' "$2")
  fi
  printf '%s\n' '---' 'apiVersion: helm.cattle.io/v1' 'kind: HelmChartConfig' 'metadata:' '  name: traefik' '  namespace: kube-system' 'spec:' '  valuesContent: "service: {spec: {type: LoadBalancer, allocateLoadBalancerNodePorts: false}}\ndeployment: {}"'
else
  jq -e --slurpfile config "$VALUES" '
    has("googleOAuthClientId") and
    .googleOAuthClientId == ($config[0].runtime.googleOAuthClientId // "")
  ' "$2" > /dev/null || exit 1
  if [[ ${MOCK_WEB_ROUTES:-false} != true ]]; then
    cat << 'YAML'
http:
  routers:
    recipes-public:
      rule: PathPrefix(`/recipes`)
      entrypoints: [web]
      service: recipe-db-recipes
    images-public:
      rule: PathPrefix(`/public/`)
      entrypoints: [web]
      service: recipe-db-images
    oauth2-public:
      rule: PathRegexp(`^/oauth2/(start|callback|sign_in|sign_out)$`)
      entrypoints: [web]
      priority: 400
      service: oauth2-proxy
      middlewares: [identity-strip]
  services:
    recipe-db-recipes:
      loadBalancer:
        servers: [{url: http://recipes:8081}]
    recipe-db-images:
      loadBalancer:
        servers: [{url: http://images:8082}]
    oauth2-proxy:
      loadBalancer:
        servers: [{url: http://oauth2-proxy:4180}]
YAML
    if jq -e '.googleOAuthClientId != ""' "$2" > /dev/null; then
      cat << 'YAML'
  middlewares:
    oauth2-forward-auth:
      forwardAuth:
        address: http://oauth2-proxy.recipe-db.svc.cluster.local/oauth2/auth
YAML
    fi
  else
  cat << 'YAML'
http:
  routers:
    graphql:
      rule: PathPrefix(`/graphql`)
      entrypoints: [web]
      priority: 100
      service: recipe-db-graphql
      middlewares: [graphql-ingress]
    graphql-cookie:
      rule: PathPrefix(`/graphql`) && HeaderRegexp(`Cookie`, `(^|;\s*)_oauth2_proxy(_[^=;\s]*)?(=|;|\s|$)`)
      entrypoints: [web]
      priority: 200
      service: recipe-db-graphql
      middlewares: [oauth2-forward-auth, graphql-ingress]
    graphql-bearer:
      rule: PathPrefix(`/graphql`) && HeaderRegexp(`Authorization`, `.*`)
      entrypoints: [web]
      priority: 300
      service: recipe-db-graphql
      middlewares: [graphql-ingress]
    oauth2-public:
      rule: PathRegexp(`^/oauth2/(start|callback|sign_in|sign_out)$`)
      entrypoints: [web]
      priority: 400
      service: oauth2-proxy
      middlewares: [identity-strip]
    browse:
      rule: PathPrefix(`/`)
      entrypoints: [web]
      service: recipe-db-browse
      middlewares: [frontend-compress, browse-unavailable]
    pwa:
      rule: PathPrefix(`/pwa`)
      entrypoints: [web]
      service: recipe-db-pwa
    pwa-internal:
      rule: PathPrefix(`/pwa-internal`)
      entrypoints: [rest-internal]
      service: recipe-db-pwa
    images:
      rule: PathPrefix(`/images`)
      entrypoints: [rest-internal]
      service: recipe-db-images
    design:
      rule: PathPrefix(`/design/`)
      entrypoints: [web]
      service: recipe-db-design
    images-public:
      rule: PathPrefix(`/public/`)
      entrypoints: [web]
      service: recipe-db-images
    recipes-edit:
      rule: PathPrefix(`/edit`)
      entrypoints: [web]
      service: recipe-db-recipes-edit
      middlewares: [recipes-edit-strip]
    images-edit:
      rule: PathPrefix(`/images`)
      entrypoints: [web]
      service: recipe-db-images-edit
    mcp:
      rule: PathPrefix(`/mcp`)
      entrypoints: [web]
      service: recipe-db-mcp
    browse-maintenance:
      rule: PathPrefix(`/`) && HeaderRegexp(`Accept`, `(?i)text/html`)
      entrypoints: [web]
      service: browse-maintenance
  middlewares:
    oauth2-forward-auth:
      forwardAuth:
        address: http://oauth2-proxy/oauth2/auth
  services:
    recipe-db-mcp:
      loadBalancer:
        servers:
          - url: h2c://mcp:5001
    oauth2-proxy:
      loadBalancer:
        servers:
          - url: http://oauth2-proxy:4180
    recipes:
      loadBalancer:
        servers:
          - url: http://recipes:4000
YAML
  fi
fi
EOF
  cat > bin/curl << 'EOF'
#!/usr/bin/env bash
if [[ ${MOCK_RESTORE:-false} != true ]]; then
  exec /usr/bin/curl "$@"
fi
request_file=
url=
output=
headers=
while (($#)); do
  case "$1" in
    --data-binary) request_file=${2#@}; shift ;;
    --output) output=$2; shift ;;
    --dump-header) headers=$2; shift ;;
    http://*) url=$1 ;;
  esac
  shift
done
restore_image_json=${MOCK_RESTORE_IMAGE_JSON:-null}
restore_image_url=$(jq -r '.url // empty' <<< "$restore_image_json")
restore_image_thumb_url=$(jq -r '.thumbUrl // empty' <<< "$restore_image_json")
if [[ $url == */api/http/routers ]]; then
  if [[ -f $MOCK_LOG.restore-routes ]]; then
    file_routers=$(jq '[.http.routers | to_entries[] |
      (.value.entrypoints // ["web"]) as $entrypoints |
      select(any($entrypoints[]; . == "web" or . == "websecure")) |
      {name:(.key + "@file"),status:"enabled",rule:.value.rule,
        service:.value.service,entryPoints:($entrypoints | sort),
        priority:(.value.priority // (.value.rule | utf8bytelength)),
        middlewares:(["identity-strip@file"] +
          [(.value.middlewares // [])[] | if contains("@") then . else . + "@file" end])}]' \
      "$MOCK_LOG.restore-routes")
  else
    file_routers='[{"name":"graphql@file","status":"enabled"}]'
  fi
  crd_routers='[]'
  if [[ -s $MOCK_LOG.kubernetes-routes ]]; then
    crd_routers=$(yq -o=json -I=0 '.' "$MOCK_LOG.kubernetes-routes" |
      jq -sc --arg ns recipe-db '
        [
          .[] | select(.metadata.namespace == $ns and .kind == "IngressRoute") as $route
          | $route.spec as $spec
          | select(any($spec.entryPoints[]?; . == "web" or . == "websecure"))
          | $spec.routes[0] as $routeSpec
          | ($ns + "-" + $route.metadata.name + "-mock") as $name
          | {name:($name + "@kubernetescrd"),status:"enabled",rule:$routeSpec.match,
              service:$name,
              priority:($routeSpec.priority // ($routeSpec.match | utf8bytelength)),
              entryPoints:$spec.entryPoints,
              middlewares:(["identity-strip@file"] +
                [($routeSpec.middlewares // [])[] | .name])}
        ]')
  fi
  jq -n --argjson file "$file_routers" --argjson crd "$crd_routers" '$file + $crd'
elif [[ $url == */api/http/services ]]; then
  if [[ -s $MOCK_LOG.kubernetes-routes ]]; then
    yq -o=json -I=0 '.' "$MOCK_LOG.kubernetes-routes" |
      jq -sc --arg ns recipe-db \
        --arg backendDrift "${MOCK_RESTORE_CRD_SERVICE_BACKEND_DRIFT:-false}" '
        [.[] | select(.metadata.namespace == $ns and .kind == "IngressRoute") as $route
          | select(any($route.spec.entryPoints[]?; . == "web" or . == "websecure"))
          | $route.spec.routes[]?.services[]? |
            . + {routerName:$route.metadata.name}] as $backends |
        [
          $backends[] as $backend |
          ($ns + "-" + $backend.routerName + "-mock") as $name |
          {name:($name + "@kubernetescrd"),provider:"kubernetescrd",
            type:"loadbalancer",status:"enabled",
            loadBalancer:{servers:[{url:(($backend.scheme // "http") + "://" +
              (if $backendDrift == "true" then "10.0.0.2" else "10.0.0.1" end) +
              ":" + ($backend.port | tostring))}]}}
        ] | unique_by(.name)
      '
  else
    echo '[]'
  fi
elif [[ $url == */graphql ]]; then
  query=$(jq -r .query "$request_file")
  case "$query" in
    *"createRecipe"*)
      jq -r .variables.name "$request_file" > "$MOCK_LOG.probe-name"
      touch "$MOCK_LOG.probe-created"
      sequence=$(cat "$MOCK_LOG.stream-sequence" 2>/dev/null || echo 0)
      printf '%s\n' "$((sequence + 1))" > "$MOCK_LOG.stream-sequence"
      echo '{"data":{"createRecipe":{"id":"recovery-probe"}}}' ;;
    *"updateRecipe"*)
      jq -r .variables.name "$request_file" > "$MOCK_LOG.probe-name"
      sequence=$(cat "$MOCK_LOG.stream-sequence")
      printf '%s\n' "$((sequence + 1))" > "$MOCK_LOG.stream-sequence"
      jq -n '{"data":{"updateRecipe":{"id":"recovery-probe"}}}' ;;
    *"deleteRecipe"*)
      sequence=$(cat "$MOCK_LOG.stream-sequence")
      printf '%s\n' "$((sequence + 1))" > "$MOCK_LOG.stream-sequence"
      rm -f "$MOCK_LOG.probe-name"
      echo '{"data":{"deleteRecipe":true}}' ;;
    *"searchRecipes"*)
      search=$(jq -r '.variables.options.q' "$request_file")
      filter=$(jq -r '.variables.options.filter_by // empty' "$request_file")
      if [[ ${MOCK_RESTORE_EMPTY:-false} == true ]]; then
        echo '{"data":{"searchRecipes":{"recipes":[],"found":0}}}'
      elif [[ $filter == 'id:=`recovery-probe`' && ! -f $MOCK_LOG.probe-name ]]; then
        echo '{"data":{"searchRecipes":{"recipes":[],"found":0}}}'
      elif [[ $search == '*' ]]; then
        echo '{"data":{"searchRecipes":{"recipes":[{"id":"fixture-recipe","name":"Recovery fixture recipe"}],"found":1}}}'
      elif [[ -f $MOCK_LOG.probe-name && $search == "$(cat "$MOCK_LOG.probe-name")" ]]; then
        jq -n --arg name "$search" \
          '{"data":{"searchRecipes":{"recipes":[{"id":"recovery-probe","name":$name}],"found":1}}}'
      else
        echo '{"data":{"searchRecipes":{"recipes":[],"found":0}}}'
      fi ;;
    *"recipe(id:"*)
      if [[ $restore_image_json != null ]]; then
        jq -cn --argjson image "$restore_image_json" \
          '{data:{recipe:{id:"fixture-recipe",name:"Recovery fixture recipe",image:$image,rating:{count:0}}}}'
      else
        echo '{"data":{"recipe":{"id":"fixture-recipe","name":"Recovery fixture recipe","image":null,"rating":{"count":0}}}}'
      fi ;;
    *"recipes {"*)
        if [[ ${MOCK_RESTORE_EMPTY:-false} == true && $query == *maintenance* ]]; then
          echo '{"data":{"maintenance":true,"recipes":[]}}'
        elif [[ $query == *maintenance* ]]; then
          echo '{"data":{"maintenance":true,"recipes":[{"id":"fixture-recipe","name":"Recovery fixture recipe"}]}}'
        else
          echo '{"data":{"recipes":[{"id":"fixture-recipe","name":"Recovery fixture recipe"}]}}'
        fi ;;
    *) echo '{"data":{"__typename":"Query"}}' ;;
  esac
elif [[ $url == */recipe/recovery-probe && ! -f $MOCK_LOG.probe-name ]]; then
  printf '404'
elif [[ $url == */recipe/* && -f $MOCK_LOG.probe-name ]]; then
  if [[ -n $headers ]]; then printf 'ETag: "cached"\r\n' > "$headers"; fi
  cat "$MOCK_LOG.probe-name"
elif [[ -n $restore_image_url && $url == *"$restore_image_url" ]]; then
  cat "$FIXTURE_ROOT/recovery-image-full" > "$output"
  printf 200
elif [[ -n $restore_image_thumb_url && $url == *"$restore_image_thumb_url" ]]; then
  cat "$FIXTURE_ROOT/recovery-image-thumbnail" > "$output"
  printf 200
elif [[ $url == */recipe/* ]]; then
  echo 'Recovery fixture recipe'
else
  printf 'unsupported restore curl request: %s\n' "$url" >&2
  exit 1
fi
EOF
  chmod +x bin/*
  mkdir -p "$FIXTURE_ROOT/tar-data/recipes" "$FIXTURE_ROOT/tar-data/tags" \
    "$FIXTURE_ROOT/tar-data/images/public" "$FIXTURE_ROOT/tar-data/images/manifests" "$FIXTURE_ROOT/backups"
  printf '1\n' > "$FIXTURE_ROOT/tar-data/images/storage-version"
  printf 'SQLite format 3\000fixture\n' > "$FIXTURE_ROOT/tar-data/recipes/recipes.sqlite3"
  printf 'SQLite format 3\000fixture\n' > "$FIXTURE_ROOT/tar-data/tags/tags.sqlite"
  printf 'sidecar\n' > "$FIXTURE_ROOT/tar-data/tags/tags.sqlite-wal"
  jq -n --arg artifact "$ARTIFACT" '{
    items: [{name:"graphql",claim:null},{name:"recipes",claim:"recipes"},
      {name:"images",claim:"images"},{name:"tags",claim:"tags"},
      {name:"search",claim:null},{name:"browse",claim:null}] | map({
      metadata:{name:.name},generation:1,spec:{replicas:1,template:{
        metadata:{annotations:{"recipe-db/release":$artifact}},spec:{
          containers:[{name:.name,image:("ghcr.io/dhhyi/recipe-db-"+.name+"@sha256:"+("b"*64)),
            env:[{name:"MODE",value:"production"}],
            volumeMounts:(if .claim == null then [] else [{name:"data",mountPath:"/data"}] end)}],
          volumes:(if .claim == null then [] else [{name:"data",persistentVolumeClaim:{claimName:.claim}}] end)}}},
      status:{readyReplicas:1}})}' > "$MOCK_LOG.deployments"
  git init -q
  git add .scripts/production-k3d.sh .scripts/lib/*.sh \
    .scripts/templates/storage-version-gate.sh.ytt .scripts/templates/storage-version-sidecar.sh.ytt \
    message-bus/nats.conf \
    browse-maintenance/nginx.conf browse-maintenance/unavailable.html oauth2-proxy/oauth2-proxy.cfg design/nginx.conf
  git -c user.name=Test -c user.email=test@example.invalid commit -qm 'Fixture release inputs'
  export MOCK_REVISION
  MOCK_REVISION=$(git rev-parse HEAD)
}

set_value() {
  jq "$1" "$VALUES" > values.next
  mv values.next "$VALUES"
}

prepare_monitoring_lifecycle() {
  set_value '.volumes.prometheus="2Gi" | .volumes.grafana="256Mi" |
    .infrastructure.prometheus="prom/prometheus:v3.15.1" |
    .infrastructure.grafana="grafana/grafana:13.1.0"'
  mkdir monitoring
  cp "$BATS_TEST_DIRNAME/../../monitoring/"* monitoring/
  git add monitoring
  git -c user.name=Test -c user.email=test@example.invalid commit -qm 'Monitoring release inputs'
  MOCK_REVISION=$(git rev-parse HEAD)
  export MOCK_MONITORING_PASSWORD
  MOCK_MONITORING_PASSWORD=$(printf '%043d' 0 | tr 0 a | base64 -w0)
  jq -n --arg password "$MOCK_MONITORING_PASSWORD" '{
    metadata:{namespace:"recipe-db",labels:{"app.kubernetes.io/part-of":"recipe-db"}},
    data:{"grafana-admin-password":$password}}' > "$MOCK_LOG.runtime-secret"
  jq '.items += ["prometheus","grafana"] | .items[-2:] |= map({
    metadata:{name:.,labels:{"recipe-db.io/startup-group":"foundation"}},
    spec:{replicas:1,template:{metadata:{annotations:{"recipe-db/release":env.ARTIFACT}},
      spec:{containers:[{name:.,image:"infrastructure"}],volumes:[]}}},status:{readyReplicas:1}})' \
    "$MOCK_LOG.deployments" > deployments.next
  mv deployments.next "$MOCK_LOG.deployments"
}
