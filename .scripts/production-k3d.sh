#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=.scripts/lib/production-config.sh
source "$root/.scripts/lib/production-config.sh"
# shellcheck source=.scripts/lib/project-metadata.sh
source "$root/.scripts/lib/project-metadata.sh"
# shellcheck source=.scripts/lib/cluster-operation-lock.sh
source "$root/.scripts/lib/cluster-operation-lock.sh"
# shellcheck source=.scripts/lib/production-storage.sh
source "$root/.scripts/lib/production-storage.sh"
# shellcheck source=.scripts/lib/production-restore.sh
source "$root/.scripts/lib/production-restore.sh"
# shellcheck source=.scripts/lib/smoke-kubernetes.sh
source "$root/.scripts/lib/smoke-kubernetes.sh"
# shellcheck source=.scripts/lib/production-recovery.sh
source "$root/.scripts/lib/production-recovery.sh"
# shellcheck source=.scripts/lib/production-restore-backup.sh
source "$root/.scripts/lib/production-restore-backup.sh"
# shellcheck source=.scripts/lib/release-data-cache.sh
source "$root/.scripts/lib/release-data-cache.sh"

release_sources_from_git=false
if [[ ${1:-} == --release-sources-from-git ]]; then
  release_sources_from_git=true
  shift
fi
[[ $# -ge 2 ]] || production_fail "usage: $0 [--release-sources-from-git] <operation> <absolute values.yaml> [operation arguments]"
command=$1
values=$2
shift 2
if [[ $release_sources_from_git == true ]]; then
  [[ $command == release-* || $command == render || $command == deploy || $command == maintenance-enter || $command == backup-enter ||
    $command == backup-capture || $command == maintenance-restore || $command == backup-run || $command == backup-exit ||
    $command == restore || $command == cutover-restore || $command == restore-status || $command == restore-recheck ||
    $command == restore-reopen || $command == restore-backup-* || $command == recovery-* ]] \
    || production_fail "Git release sources are limited to render, local deploy, backup operations, restore and guarded release operations"
  tooling_revision=$(git -C "$root" rev-parse HEAD)
  [[ -z $(git -C "$root" status --porcelain --untracked-files=all) ]] \
    || production_fail "Git release sources require a clean tooling checkout"
fi
case "$command" in
  create | create-new | status | verify | lock-status) [[ $# = 0 ]] || production_fail "unexpected arguments" ;;
  render | deploy | release-preflight) [[ $# = 1 ]] || production_fail "render/deploy/preflight require an immutable release artifact" ;;
  backup-run | backup-enter | maintenance-enter) [[ $# = 2 ]] || production_fail "$command requires an immutable release artifact and new absolute snapshot directory" ;;
  backup-capture) [[ $# = 1 || $# = 2 ]] || production_fail "backup-capture requires the existing maintenance state directory and optional legacy identity receipt" ;;
  maintenance-restore) [[ $# = 1 ]] || production_fail "maintenance-restore requires the existing maintenance state directory" ;;
  restore-backup-capture | restore-backup-upload-retry | restore-backup-maintenance-resume)
    [[ $# = 7 ]] || production_fail "$command requires backup values, uploader configuration, restore capture state, pending restore ID, exact holder, Lease UID and command confirmation"
    ;;
  release-stage) [[ $# = 4 ]] || production_fail "release-stage requires the maintenance state directory, candidate artifact, verified backup status and VERIFIED-<backup-id>-<status> confirmation" ;;
  release-fallback-stage) [[ $# = 3 ]] || production_fail "release-fallback-stage requires the maintenance state directory, failed candidate artifact and FALLBACK-<holder>-MARKERS-1-UNCHANGED-FORMAT confirmation" ;;
  release-migration-plan | release-migration-next | release-migration-status)
    [[ $# = 2 ]] || production_fail "$command requires the maintenance state directory and candidate artifact"
    ;;
  release-migration-recover-claim)
    [[ $# = 4 ]] || production_fail "release-migration-recover-claim requires the maintenance state directory, candidate artifact, exact abandoned claim holder, and RECOVER-<holder> confirmation"
    ;;
  release-migration-recover)
    [[ $# = 6 ]] || production_fail "release-migration-recover requires the maintenance state directory, candidate artifact, verified backup manifest, archive, exact backup ID and CLEAR-AND-RESTORE-<backup-id>-<candidate-revision>-ATTEMPT-<number> confirmation"
    ;;
  release-recovery-reopen)
    [[ $# = 3 ]] || production_fail "release-recovery-reopen requires the maintenance state directory, previous immutable release artifact and OPEN-RECOVERY-<backup-id>-<revision> confirmation"
    ;;
  release-migration-result)
    [[ $# = 4 ]] || production_fail "release-migration-result requires the maintenance state directory, candidate artifact, outcome and confirmation"
    ;;
  release-start) [[ $# = 2 ]] || production_fail "release-start requires the maintenance state directory and staged candidate artifact" ;;
  release-readonly-result) [[ $# = 5 ]] || production_fail "release-readonly-result requires the maintenance state directory, ready candidate artifact, passed|failed|unavailable result, operator notes and READONLY-<holder>-<result> confirmation (READONLY-RETRY-<holder>-<result> after failure)" ;;
  release-reopen) [[ $# = 3 ]] || production_fail "release-reopen requires the maintenance state directory, ready candidate artifact and OPEN-<holder> confirmation" ;;
  release-disposition) [[ $# = 4 ]] || production_fail "release-disposition requires the maintenance state directory, candidate artifact, disposition and DISPOSITION-<holder>-<choice> confirmation" ;;
  release-website-result) [[ $# = 5 ]] || production_fail "release-website-result requires the maintenance state directory, candidate artifact, passed|failed|unavailable result, operator notes and WEBSITE-<holder>-<result> confirmation" ;;
  release-backup-capture) [[ $# = 2 ]] || production_fail "release-backup-capture requires the maintenance state directory and accepted candidate artifact" ;;
  release-backup-verify) [[ $# = 4 ]] || production_fail "release-backup-verify requires the maintenance state directory, candidate artifact, verified-upload status and UPLOADED-<backup-id>-verified-upload confirmation" ;;
  release-accept) [[ $# = 3 ]] || production_fail "release-accept requires the maintenance state directory, candidate artifact and ACCEPT-<holder> confirmation" ;;
  release-finalize) [[ $# = 4 ]] || production_fail "release-finalize requires the maintenance state directory, candidate artifact, sequential GitHub release tag and PUBLISHED-<holder>-<tag> confirmation" ;;
  restore) [[ $# = 5 || $# = 6 ]] || production_fail "restore requires absolute package manifest, archive, expected backup ID, new absolute state directory and RESTORE-<backup-id> confirmation, with an optional configured staging limit" ;;
  cutover-restore) [[ $# = 8 ]] || production_fail "cutover-restore requires absolute package manifest, archive, expected backup ID, new absolute state directory, immutable cutover release artifact, new absolute snapshot directory, CUTOVER-RESTORE-<backup-id> confirmation and configured staging limit" ;;
  restore-status) [[ $# = 1 ]] || production_fail "restore-status requires the absolute retained restore state directory" ;;
  restore-recheck) [[ $# = 2 ]] || production_fail "restore-recheck requires the absolute retained restore state directory and RECHECK-RESTORE-<backup-id> confirmation" ;;
  restore-reopen) [[ $# = 2 ]] || production_fail "restore-reopen requires the absolute retained restore state directory and OPEN-RESTORE-<backup-id>-<holder> confirmation" ;;
  release-closeout) [[ $# = 3 ]] || production_fail "release-closeout requires release state, exact holder and CLOSEOUT-<holder>" ;;
  recovery-reset) [[ $# = 5 ]] || production_fail "recovery-reset requires manifest, archive, backup ID, private state directory and RESET-<backup-id>" ;;
  recovery-plan) [[ $# = 4 || $# = 5 ]] || production_fail "recovery-plan requires manifest, archive, backup ID, private state directory and optional private verified catalog" ;;
  recovery-restore) [[ $# = 5 ]] || production_fail "recovery-restore requires reset state, manifest, archive, backup ID and RESTORE-<backup-id>" ;;
  restore-abandon) [[ $# = 3 ]] || production_fail "restore-abandon requires absolute state directory, exact holder and ABANDON-<holder>-AFTER-ISOLATION confirmation" ;;
  backup-status) [[ $# = 1 ]] || production_fail "backup-status requires the absolute state directory" ;;
  backup-exit) [[ $# = 3 ]] || production_fail "backup-exit requires the absolute state directory, exact holder and EXIT-<holder> confirmation" ;;
  delete) [[ $# = 1 ]] || production_fail "delete requires an explicit confirmation" ;;
  storage-reattach) [[ $# = 1 ]] || production_fail "storage-reattach requires REATTACH-<cluster> confirmation" ;;
  lock-recover) [[ $# = 2 ]] || production_fail "lock-recover requires an explicit holder and confirmation" ;;
  kubectl) [[ $# -gt 0 ]] || production_fail "kubectl requires arguments" ;;
  *) production_fail "unknown command" ;;
esac
work=$(mktemp -d "$root/.production-k3d.XXXXXXXX")
release_root=$root
export TMPDIR="$work"
locked=false
retain_lock=false
lock_holder=
release_lease_phase=
production_failure_reason=
barrier_touched=false
barrier_established=false
release_mutation_started=false
release_fallback_mode=false
require_storage_versions=false
release_migration_claimed=false
release_migration_claim_holder=
release_migration_claim_artifact=
release_recovery_reopen_started=false
restore_backup_state_directory=
restore_backup_state_path=
restore_backup_snapshot=
restore_backup_started=false
restore_backup_current_graphql_mode=
pod_watch_pid=
backup_transition_sequence=0
backup_transition_dir=
release_recovery_reopen_cleanup() {
  local result=$1 failed=false
  [[ ${command:-} == release-recovery-reopen &&
    $result != 0 && $release_recovery_reopen_started == true ]] || return 0
  { cp "$work/recovery-existing-barrier.yml" "$work/restore-barrier-routes.json" \
    && restore_apply_public_ingress_barrier; } || {
    printf 'production: could not restore the public recovery barrier after reopening failure\n' >&2
    failed=true
  }
  restore_stop_forwards
  kube --namespace kube-system patch service recipe-db-internal --type=strategic \
    -p '{"spec":{"ports":[{"port":80,"targetPort":3000}]}}' > /dev/null || {
    printf 'production: could not restore the internal GraphQL barrier target after reopening failure\n' >&2
    failed=true
  }
  backup_reblock_graphql || failed=true
  release_recovery_state_write recovery-required migration-reopen-failed \
    "$(jq -cn --arg failedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{migrationRecovery:{status:"verified",phase:"complete",reopenFailedAt:$failedAt}}')" \
    migration-recovery-failed || {
    printf 'production: could not persist the failed recovery-reopen phase\n' >&2
    failed=true
  }
  printf 'production: recovery reopening failed; attempted to restore the public and GraphQL barriers; inspect state and Lease before retrying\n' >&2
  release_recovery_reopen_started=false
  [[ $failed == false ]]
}

cleanup() {
  local result=$?
  trap - EXIT
  if declare -F backup_transition_cleanup > /dev/null && ! backup_transition_cleanup; then
    ((result != 0)) || result=1
  fi
  restore_cleanup "$result"
  recovery_cleanup "$result"
  restore_backup_record_cleanup_failure "$result"
  if ((result == 0)) && [[ -s ${smoke_verifier_resources_file:-} ]]; then
    smoke_verifier_cleanup_retained || {
      printf 'production: successful restore verifier resources could not be cleaned up\n' >&2
      result=1
    }
  fi
  if ! recovery_command_release; then
    printf 'production: recovery command claim could not be released; inspect it after its 45-second heartbeat expires\n' >&2
    result=1
  fi
  if ! release_recovery_reopen_cleanup "$result"; then
    result=1
  fi
  if $release_migration_claimed; then
    if ! release_migration_release_claim; then
      printf 'production: could not safely release migration command claim; inspect it before continuing\n' >&2
      [[ $result -ne 0 ]] || result=1
    fi
  fi
  if [[ $result -ne 0 ]] && $locked && $retain_lock \
    && [[ $command != release-migration-* ]] \
    && [[ $command != release-recovery-reopen ]] \
    && [[ $command != maintenance-restore ]] \
    && [[ $command != restore-backup-* ]] \
    && ([[ $command != release-* ]] || $release_mutation_started) \
    && [[ -n ${snapshot:-} && -f $snapshot/backup-state.json ]] \
    && [[ $(jq -r .status "$snapshot/backup-state.json") != recovery-required ]]; then
    local interrupted_phase=interrupted state_phase
    if [[ $command == maintenance-enter ]]; then
      interrupted_phase=maintenance-entry-interrupted
    elif [[ $command == backup-exit ]]; then
      state_phase=$(jq -r .phase "$snapshot/backup-state.json")
      [[ $state_phase != maintenance-entry-aborted ]] \
        || interrupted_phase=maintenance-entry-aborting
    fi
    backup_state_write recovery-required "$interrupted_phase" \
      || printf 'production: could not record interrupted recovery state\n' >&2
    cluster_operation_lock_update recovery-required \
      || printf 'production: could not mark the retained operation Lease as requiring recovery\n' >&2
  fi
  if $locked && ! $retain_lock; then
    if ! cluster_operation_lock_release "$lock_holder"; then
      printf 'production: could not safely release recipe-db-deploy Lease; manual investigation required\n' >&2
      [[ $result -ne 0 ]] || result=1
    fi
  fi
  rm -rf -- "$work"
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
production_config "$values" "$command"
if [[ $release_sources_from_git == true && $command == deploy && $target != local ]]; then
  production_fail "Git release source deployment is restricted to local rehearsals"
fi
release_private_file() {
  [[ -n ${RECIPE_DB_RELEASE_SOCKET:-} ]] || return 0
  python3 "$root/.scripts/production-release.py" --file-request "$1"
}
if [[ -n ${RECIPE_DB_BACKUP_MAX_SNAPSHOT_BYTES:-} ]]; then
  [[ $RECIPE_DB_BACKUP_MAX_SNAPSHOT_BYTES =~ ^[1-9][0-9]*$ ]] \
    || production_fail "invalid configured backup staging limit"
fi

kube() {
  kubectl --kubeconfig "$work/kubeconfig" --context "$context" --namespace "$namespace" \
    --request-timeout="${timeout}s" "$@"
}

cluster_operation_lock_kubectl() {
  kube --namespace kube-system "$@"
}

local_identity() {
  [[ $target = local ]] || production_fail "this command requires a managed local cluster"
  [[ $(k3d version | head -n 1) = "k3d version v5.8.3" ]] \
    || production_fail "k3d v5.8.3 is required"
  k3d cluster list -o json > "$work/clusters.json"
  jq -e --arg cluster "$cluster" '
    [.[] | select(.name == $cluster)] | length == 1
    and .[0].serversCount == 1 and .[0].agentsCount == 0
  ' "$work/clusters.json" > /dev/null || production_fail "expected exactly one server and no agents"
  docker inspect "k3d-$cluster-server-0" "k3d-$cluster-serverlb" > "$work/containers.json"
  jq -e --arg cluster "$cluster" --arg http "$http_port" --arg api "$api_port" \
    --arg rehearsalId "${rehearsal_id:-}" '
    length == 2
    and .[0].Config.Labels["recipe-db.managed"] == "rehearsal"
    and ($rehearsalId == "" or .[0].Config.Labels["recipe-db.rehearsal-id"] == $rehearsalId)
    and .[0].Config.Labels["k3d.cluster"] == $cluster
    and .[0].Config.Labels["k3d.role"] == "server"
    and .[0].Config.Image == "rancher/k3s:v1.35.10-k3s1"
    and .[1].Config.Labels["k3d.cluster"] == $cluster
    and .[1].Config.Labels["k3d.role"] == "loadbalancer"
    and all(.[]; .State.Running == true)
    and all(.[] | .HostConfig.PortBindings // {} | .[]? | .[]?;
      .HostIp == "127.0.0.1")
    and (.[1].HostConfig.PortBindings["80/tcp"] == [{"HostIp":"127.0.0.1","HostPort":$http}])
    and ((.[1].HostConfig.PortBindings["6443/tcp"] // .[1].HostConfig.PortBindings["6443"])
      == [{"HostIp":"127.0.0.1","HostPort":$api}])
    and all(.[]; all(.Mounts[]?; .Type != "bind"))
  ' "$work/containers.json" > /dev/null || production_fail "cluster is not the expected managed loopback-only rehearsal"
  k3d kubeconfig get "$cluster" > "$work/kubeconfig.next" \
    || production_fail "could not export the managed local kubeconfig"
  mv "$work/kubeconfig.next" "$work/kubeconfig" \
    || production_fail "could not replace the managed local kubeconfig"
  [[ $(kube config view --minify -o jsonpath='{.clusters[0].cluster.server}') = "https://127.0.0.1:$api_port" ]] \
    || production_fail "managed kubeconfig server mismatch"
  kube get nodes -o json > "$work/nodes.json"
  jq -e --arg node "k3d-$cluster-server-0" '
    (.items | length) == 1 and .items[0].metadata.name == $node
    and .items[0].spec.providerID == ("k3s://" + $node)
  ' "$work/nodes.json" > /dev/null || production_fail "live cluster identity mismatch"
}

connect() {
  if [[ $target = local ]]; then
    local_identity
  else
    # Explicit context, never the caller default; keep embedded credentials private.
    kubectl --context "$context" config view --minify --flatten --raw > "$work/kubeconfig.next" \
      || production_fail "could not export the Pi kubeconfig"
    mv "$work/kubeconfig.next" "$work/kubeconfig" \
      || production_fail "could not replace the Pi kubeconfig"
    [[ $(kube config current-context) = "$context" ]] || production_fail "Pi context mismatch"
    kube get namespace kube-system -o name > /dev/null
  fi
}

pull_release() {
  artifact=$1
  local cache_artifact_manifest=false cache_inventory=false
  [[ $artifact =~ ^ghcr.io/dhhyi/recipe-db-releases@sha256:[0-9a-f]{64}$ ]] \
    || production_fail "release must be the GHCR release repository at an immutable sha256 digest"
  if ! release_data_cache_get artifact-manifests "${artifact##*@}" "$work/manifest.json"; then
    oras manifest fetch "$artifact" > "$work/manifest.json"
    cache_artifact_manifest=true
  fi
  jq -e '
    .schemaVersion == 2
    and .artifactType == "application/vnd.dhhyi.recipe-db.release.v1+json"
    and .annotations["org.opencontainers.image.source"] == "https://github.com/dhhyi/recipe-db"
    and (.annotations["org.opencontainers.image.revision"] | test("^[0-9a-f]{40}$"))
    and (.layers | length) == 1
    and .layers[0].mediaType == "application/json"
    and .layers[0].annotations["org.opencontainers.image.title"] == "release.json"
    and (.layers[0].digest | test("^sha256:[0-9a-f]{64}$"))
    and (.layers[0].size | type == "number" and . > 0 and . <= 1048576)
  ' "$work/manifest.json" > /dev/null || production_fail "unsafe or invalid release artifact shape"
  if [[ $cache_artifact_manifest == true ]]; then
    release_data_cache_put artifact-manifests "${artifact##*@}" "$work/manifest.json"
  fi
  mkdir -p "$work/pulled"
  local inventory_digest inventory_size inventory_reference
  inventory_digest=$(jq -er '.layers[0].digest' "$work/manifest.json")
  inventory_size=$(jq -er '.layers[0].size' "$work/manifest.json")
  if ! release_data_cache_get inventories "$inventory_digest" "$work/pulled/release.json" \
    || [[ $(wc -c < "$work/pulled/release.json") != "$inventory_size" ]]; then
    rm -f -- "$work/pulled/release.json"
    inventory_reference="${artifact%@*}@$inventory_digest"
    oras blob fetch --output "$work/pulled/release.json" "$inventory_reference" \
      || production_fail "could not fetch release inventory $inventory_digest"
    [[ -f $work/pulled/release.json && ! -L $work/pulled/release.json &&
      $(wc -c < "$work/pulled/release.json") == "$inventory_size" ]] \
      || production_fail "release artifact inventory is incomplete"
    cache_inventory=true
  fi
  release_data_cache_verify_digest "$inventory_digest" "$work/pulled/release.json" \
    || production_fail "release artifact inventory digest mismatch"
  [[ -f $work/pulled/release.json && ! -L $work/pulled/release.json ]] \
    || production_fail "release artifact did not contain a regular release.json"
  revision=$(jq -er .revision "$work/pulled/release.json")
  [[ $revision = "$(jq -r '.annotations["org.opencontainers.image.revision"]' "$work/manifest.json")" ]] \
    || production_fail "artifact and inventory revision mismatch"
  case "$command" in
    backup-run | backup-enter | backup-capture | maintenance-restore | backup-exit | restore | cutover-restore | restore-status | restore-recheck | restore-reopen | restore-backup-* | recovery-* | release-closeout | release-migration-recover | release-recovery-reopen)
      local inputs=(.scripts/lib/project-metadata.sh
        .scripts/templates/kubernetes-template.yml .scripts/templates/kubernetes.lib.yml
        .scripts/templates/storage-version-gate.sh.ytt .scripts/templates/storage-version-sidecar.sh.ytt
        .scripts/templates/traefik-template.yml .scripts/templates/browse-maintenance-template.lib.yml
        .scripts/templates/service-template.lib.yml package.json
        message-bus/nats.conf browse-maintenance/nginx.conf browse-maintenance/unavailable.html
        oauth2-proxy/oauth2-proxy.cfg design/nginx.conf monitoring ':(glob)*/.project.yaml')
      git -C "$root" cat-file -e "$revision^{commit}" 2> /dev/null \
        || production_fail "backup requires the release revision in the local checkout"
      if [[ $release_sources_from_git != true ]]; then
        git -C "$root" diff --quiet "$revision" -- "${inputs[@]}" \
          || production_fail "backup metadata and templates must match the immutable release revision"
        [[ -z $(git -C "$root" ls-files --others -- "${inputs[@]}") ]] \
          || production_fail "backup refuses untracked metadata or template inputs"
      fi
      ;;
  esac
  release_root=$root
  if [[ $release_sources_from_git == true ]]; then
    git -C "$root" cat-file -e "$revision^{commit}" 2> /dev/null \
      || production_fail "immutable release source revision is not available locally"
    release_root="$work/source-$revision"
    if [[ ! -d $release_root ]]; then
      mkdir "$release_root"
      git -C "$root" archive "$revision" | tar -xf - -C "$release_root" \
        || production_fail "cannot materialize immutable release sources"
    fi
  fi
  sh "$root/.scripts/validate-production-release.sh" "$work/pulled/release.json" "$revision" "$release_root"
  if [[ $cache_inventory == true ]]; then
    release_data_cache_put inventories "$inventory_digest" "$work/pulled/release.json"
  fi
  local image cache_image_index
  while IFS= read -r image; do
    if ! release_data_cache_get image-indexes "${image##*@}" "$work/image-index.json"; then
      oras manifest fetch "$image" > "$work/image-index.json"
      cache_image_index=true
    else
      cache_image_index=false
    fi
    sh "$root/.scripts/validate-production-image-index.sh" "$work/image-index.json"
    if [[ $cache_image_index == true ]]; then
      release_data_cache_put image-indexes "${image##*@}" "$work/image-index.json"
    fi
  done < <(jq -r '(.images[]), (.migrations[]?.image), (.smokeTest // empty)' "$work/pulled/release.json")
}

render() {
  application_project_metadata_to_jsonl "$release_root" "$work/projects.jsonl"
  local monitoring_file monitoring_output
  for monitoring_file in prometheus.yml grafana-datasources.yml grafana-dashboards.yml overview.json diagnostics.json traefik.json; do
    monitoring_output=$work/$monitoring_file
    if [[ -f $release_root/monitoring/$monitoring_file ]]; then
      cp -- "$release_root/monitoring/$monitoring_file" "$monitoring_output"
    else
      : > "$monitoring_output"
    fi
  done
  if [[ -s $work/traefik.json && -s $work/overview.json ]]; then
    jq -e '[.panels[] | select(.id == 6)] | length == 1 and
      (.[0].targets | length == 1) and
      (.[0].targets[0].expr | type == "string" and
        (split("entrypoint=~\"__PUBLIC_ENTRYPOINTS__\"") | length == 3))' \
      "$work/overview.json" > /dev/null \
      || production_fail "monitoring overview must retain both public entrypoint markers"
  fi
  jq -n --slurpfile config "$work/config.json" --slurpfile projects "$work/projects.jsonl" \
    --slurpfile release "$work/pulled/release.json" --arg artifact "$artifact" \
    --rawfile nats "$release_root/message-bus/nats.conf" \
    --rawfile maintenanceNginx "$release_root/browse-maintenance/nginx.conf" \
    --rawfile maintenanceHtml "$release_root/browse-maintenance/unavailable.html" \
    --rawfile oauthConfig "$release_root/oauth2-proxy/oauth2-proxy.cfg" \
    --rawfile designNginx "$release_root/design/nginx.conf" \
    --rawfile prometheusConfig "$work/prometheus.yml" \
    --rawfile grafanaDatasources "$work/grafana-datasources.yml" \
    --rawfile grafanaDashboards "$work/grafana-dashboards.yml" \
    --rawfile grafanaTraefik "$work/traefik.json" \
    --rawfile grafanaOverview "$work/overview.json" \
    --rawfile grafanaDiagnostics "$work/diagnostics.json" \
    '{config:$config[0],projects:$projects,release:$release[0],artifact:$artifact,
      files:({nats:$nats,maintenanceNginx:$maintenanceNginx,maintenanceHtml:$maintenanceHtml,oauthConfig:$oauthConfig,designNginx:$designNginx,prometheusConfig:$prometheusConfig,grafanaDatasources:$grafanaDatasources,grafanaDashboards:$grafanaDashboards,grafanaOverview:($grafanaOverview | gsub("__PUBLIC_ENTRYPOINTS__"; if $config[0].target == "pi" then "websecure|public-http" else "web" end)),grafanaDiagnostics:$grafanaDiagnostics} + (if $grafanaTraefik == "" then {} else {grafanaTraefik:$grafanaTraefik} end))}' \
    > "$work/template-values.json"
  local storage_input
  local storage_inputs=()
  for storage_input in storage-version-gate.sh.ytt storage-version-sidecar.sh.ytt; do
    if [[ -f $release_root/.scripts/templates/$storage_input ]]; then
      storage_inputs+=(-f "$release_root/.scripts/templates/$storage_input")
    fi
  done
  ytt -f "$release_root/.scripts/templates/kubernetes-template.yml" \
    -f "$release_root/.scripts/templates/kubernetes.lib.yml" \
    "${storage_inputs[@]}" \
    --data-values-file "$work/template-values.json" > "$work/rendered-base.yml"
  if [[ $command == restore || $command == cutover-restore || $command == restore-recheck ||
    $command == maintenance-enter || $command == recovery-* || $command == release-stage ||
    $command == release-fallback-stage || $command == release-migration-recover ||
    $command == release-recovery-reopen ]]; then
    restore_ingress_values
  fi
  yq '(select(.kind == "HelmChartConfig").metadata.labels."app.kubernetes.io/part-of") = "recipe-db"' \
    "$work/rendered-base.yml" > "$work/rendered.yml"
  monitoring_enabled=$(yq -o=json -I=0 'select(.kind == "Deployment" and .metadata.name == "grafana")' \
    "$work/rendered.yml" | jq -s 'length > 0')
  if $monitoring_enabled; then
    for monitoring_file in prometheus.yml grafana-datasources.yml grafana-dashboards.yml overview.json diagnostics.json; do
      [[ -s $work/$monitoring_file ]] \
        || production_fail "monitoring release input is missing or empty: $monitoring_file"
    done
  fi
  secret_keys=(auth-accounts.json graphql-ingress-secret typesense-api-key)
  if $google_enabled; then secret_keys+=(google-oauth-client-secret oauth2-cookie-secret); fi
  if $monitoring_enabled; then secret_keys+=(grafana-admin-password); fi
}

preserve_grafana_admin_password() {
  $monitoring_enabled || return 0
  kube get secret recipe-db-runtime --ignore-not-found -o json \
    > "$work/existing-runtime-secret.json" 2> "$work/runtime-secret-read-error" \
    || production_fail "could not inspect the existing Grafana administrator credential (details suppressed)"
  [[ -s $work/existing-runtime-secret.json ]] || return 0
  jq -e --arg ns "$namespace" '.metadata.namespace == $ns and
    .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db" and
    (.data | type == "object")' \
    "$work/existing-runtime-secret.json" > /dev/null \
    || production_fail "existing runtime Secret is unowned"
  jq -e '.data | has("grafana-admin-password")' "$work/existing-runtime-secret.json" > /dev/null || return 0
  production_read_grafana_password "$work/existing-runtime-secret.json"
}

provision_monitoring_share() {
  local wait_for_completion=${1:-true}
  $monitoring_enabled || return 0
  yq 'select(.kind == "Job" and .metadata.name == "grafana-public-share")' \
    "$work/rendered.yml" > "$work/grafana-public-share.yml"
  [[ -s $work/grafana-public-share.yml ]] || {
    printf 'production: monitoring release lacks its public-share provisioning Job\n' >&2
    return 1
  }
  kube get job grafana-public-share --ignore-not-found -o json > "$work/existing-grafana-share-job.json" \
    || {
      printf 'production: could not inspect the existing monitoring provisioning Job\n' >&2
      return 1
    }
  if [[ -s $work/existing-grafana-share-job.json ]]; then
    jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"' \
      "$work/existing-grafana-share-job.json" > /dev/null \
      || {
        printf 'production: refusing to replace an unowned monitoring provisioning Job\n' >&2
        return 1
      }
    kube delete job grafana-public-share --wait=true --timeout="${timeout}s" > /dev/null \
      || {
        printf 'production: could not remove the previous monitoring provisioning Job\n' >&2
        return 1
      }
  fi
  kube apply -f "$work/grafana-public-share.yml" > /dev/null || return 1
  if $wait_for_completion; then
    kube wait --for=condition=complete job/grafana-public-share --timeout="${timeout}s" || return 1
  else
    printf 'production: monitoring public-share provisioning started asynchronously; inspect job/grafana-public-share separately\n' >&2
  fi
}

apply_acme_contact() {
  [[ -f $work/acme-account-email ]] || return 0
  if ! {
    kube --namespace kube-system create secret generic recipe-db-acme-contact \
      "--from-file=email=$work/acme-account-email" --dry-run=client -o json \
      | jq '.metadata.labels["app.kubernetes.io/part-of"] = "recipe-db"' \
      | kube --namespace kube-system apply -f - > /dev/null
  } 2> "$work/acme-contact-error"; then
    production_fail "ACME contact Secret could not be applied (details suppressed to protect contact)"
  fi
}

annotate_credentials() {
  local checksum
  local route_inputs=(routes.yml config.json)
  checksum=$(
    cd "$work"
    sha256sum "${secret_keys[@]}" template-values.json rendered-base.yml | sha256sum
  )
  checksum=${checksum%% *}
  if [[ -f $work/acme-account-email ]]; then
    route_inputs+=(acme-account-email)
  fi
  route_checksum=$(cd "$work" && sha256sum "${route_inputs[@]}" | sha256sum)
  route_checksum=${route_checksum%% *}
  SECRET_CHECKSUM="$checksum" ROUTES_CHECKSUM="$route_checksum" yq \
    '(select(.kind == "Deployment").spec.template.metadata.annotations."recipe-db/secrets-checksum") = strenv(SECRET_CHECKSUM) |
      (select(.kind == "HelmChartConfig").spec.valuesContent) |=
        (from_yaml | .deployment.podAnnotations."recipe-db/routes-checksum" = strenv(ROUTES_CHECKSUM) | to_yaml)' \
    "$work/rendered.yml" > "$work/deployment.yml"
  mv "$work/deployment.yml" "$work/rendered.yml"
}

routes() {
  jq -n --slurpfile projects "$work/projects.jsonl" --slurpfile config "$work/config.json" \
    '{projects:$projects,target:$config[0].target,googleOAuthClientId:($config[0].runtime.googleOAuthClientId // "")}' > "$work/route-values.json"
  web_routers=$(jq -cs --argjson googleEnabled "$google_enabled" \
    --argjson monitoringEnabled "$monitoring_enabled" '
    [.[] | (.traefik.labels.http.routers // {}) | to_entries[]
      | select((.value.entrypoints // "" | split(",") | index("web")) != null)
      | select(.key != "graphql-cookie" or $googleEnabled)
      | .key
    ] + (if $monitoringEnabled then ["grafana-public"] else [] end) | unique
  ' "$work/projects.jsonl")
  ytt -f "$release_root/.scripts/templates/traefik-template.yml" \
    -f "$release_root/.scripts/templates/browse-maintenance-template.lib.yml" \
    -f "$release_root/.scripts/templates/service-template.lib.yml" \
    --data-values-file "$work/route-values.json" > "$work/routes-base.yml"
  yq -o=json '.' "$work/routes-base.yml" > "$work/routes-base.json"
  jq --arg ns "$namespace" --argjson googleEnabled "$google_enabled" \
    --argjson webRouters "$web_routers" \
    --slurpfile config "$work/config.json" --rawfile secret "$work/graphql-ingress-secret" '
    walk(if type == "string" then
      gsub("(?<scheme>http|h2c)://(?<host>[a-z][a-z0-9-]*)(?=[:/?#]|$)";
        "\(.scheme)://\(.host).\($ns).svc.cluster.local")
      else . end)
    | .http.routers["graphql-internal"] = {
        rule:"PathPrefix(`/graphql`)",entrypoints:["rest-internal"],
        service:"recipe-db-graphql-projection",middlewares:["graphql-ingress"]}
    | .http.services["recipe-db-graphql-projection"] = {
        loadBalancer:{servers:[{url:("http://graphql-projection." + $ns + ".svc.cluster.local:4000")}]}}
    | .http.middlewares["graphql-ingress"] = {
        headers:{customRequestHeaders:{"X-Internal-Ingress-Token":($secret | rtrimstr("\n"))}}}
    | if $googleEnabled then . else
        del(.http.routers["oauth2-public"], .http.routers["graphql-cookie"],
          .http.middlewares["oauth2-forward-auth"], .http.services["oauth2-proxy"])
      end
    | if $config[0].https then
        if all(.http.routers[]; all(.entrypoints[]; . == "web" or . == "rest-internal")) then .
        else error("existing routes must use supported application or internal entrypoints") end
        | ("Host(`" + $config[0].https.hostname + "`)") as $host
        | {certResolver:"letsencrypt",domains:[{main:$config[0].https.hostname}]} as $tls
        | def public_router($name):
            .http.routers[$name] as $router |
            if $router == null or $router.service == null then
              error("missing required application router: " + $name)
            else
              .http.routers["public-" + $name] = ($router + {
                rule:($host + " && (" + $router.rule + ")"),
                entrypoints:["websecure"], tls:$tls,
                middlewares:(["identity-strip"] + [($router.middlewares // [])[] | select(. != "identity-strip")])})
            end;
          reduce $webRouters[] as $name (. ; public_router($name))
          | if $googleEnabled then public_router("oauth2-public") else . end
      else . end
  ' "$work/routes-base.json" > "$work/routes-full.json"
  jq -r --arg ns "$namespace" --arg artifact "$artifact" --arg revision "$revision" \
    --slurpfile projects "$work/projects.jsonl" --slurpfile config "$work/config.json" '
    def backend($root; $router):
      ([$projects[] | select(.category == "backend" or .category == "api" or
        .category == "frontend") |
        select((.traefik.labels.http.services // {}) | has($router.service))]) as $matches
      | if ($matches | length) == 1 then
          $matches[0] as $project |
          ($project.traefik.labels.http.services[$router.service].loadBalancer.server // {}) as $server |
          {name:$project.name,port:($server.port // $project.devcontainer.ports[0]),
            scheme:($server.scheme // "http")}
          | select(.port != null)
        else
          try ($root.http.services[$router.service].loadBalancer.servers[0].url
            | capture("^(?<scheme>[^:]+)://(?<host>[^/:]+):(?<port>[0-9]+)$")
            | . + {name:(.host | split(".")[0]),port:(.port | tonumber)}) catch null
        end;
    def ingress_route($name; $router; $backend; $entrypoints):
      {
        apiVersion:"traefik.io/v1alpha1",
        kind:"IngressRoute",
        metadata:{
          name:$name,
          namespace:$ns,
          labels:{
            "app.kubernetes.io/part-of":"recipe-db",
            "app.kubernetes.io/name":"traefik-route",
            "recipe-db/traefik-managed":"true"
          },
          annotations:{"recipe-db/release":$artifact,"recipe-db/revision":$revision}
        },
        spec:{
          entryPoints:$entrypoints,
          routes:[{
            kind:"Rule",
            match:$router.rule,
            middlewares:[($router.middlewares // [])[] |
              {name:(if contains("@") then . else . + "@file" end)}],
            services:[{
              name:$backend.name,
              port:$backend.port,
              scheme:$backend.scheme
            }]
          }]
        }
      }
      | if $router.priority != null then .spec.routes[0].priority=$router.priority else . end
      | if $router.tls != null then .spec.tls=$router.tls else . end;
    . as $root
    | ($projects | map(select(.category == "backend" or .category == "api" or
        .category == "frontend") | .name)) as $projectNames
    | ([$projects[] | select(.category == "backend" or .category == "api" or
        .category == "frontend") | (.traefik.labels.http.services // {}) | keys[]] +
       $projectNames | unique) as $applicationServices
    | [
        $root.http.routers | to_entries[]
        | .key as $routerName
        | .value as $router
        | select($router.service != "api@internal")
        | backend($root; $router) as $backend
        | select($backend != null)
        | select(($applicationServices | index($router.service)) or
            ($projectNames | index($backend.name)))
        | select(any(($router.entrypoints // [])[];
            . == "rest-internal" or
              . == (if $config[0].https then "websecure" else "web" end) or
              ($config[0].https and . == "web" and
                ($routerName == "graphql" or $routerName == "graphql-cookie" or
                  $routerName == "graphql-bearer"))))
        | ingress_route("route-" + $routerName; $router; $backend;
            $router.entrypoints)
      ]
    | unique_by(.metadata.name)[]
    | "---\n" + tojson
  ' "$work/routes-full.json" > "$work/kubernetes-routes.yml"
  jq --slurpfile projects "$work/projects.jsonl" '
    ($projects | map(select(.category == "backend" or .category == "api" or
        .category == "frontend") | .name)) as $projectNames
    | ([$projects[] | select(.category == "backend" or .category == "api" or
        .category == "frontend") | (.traefik.labels.http.services // {}) | keys[]] +
       $projectNames | unique) as $applicationServices
    | .http.routers |= with_entries(select(
        .value.service as $service |
        ($applicationServices | index($service) | not) or
        ((.value.entrypoints // []) |
          all(. != "web" and . != "websecure" and . != "rest-internal"))))
    | .http.routers as $keptRouters
    | .http.services |= with_entries(. as $entry | select(
        ($applicationServices | index($entry.key) | not) or
        ([$keptRouters[]?.service] | index($entry.key) != null)))
  ' "$work/routes-full.json" > "$work/routes.yml"
}

apply_kubernetes_routes() {
  [[ -s $work/kubernetes-routes.yml ]] \
    || production_fail "Kubernetes Traefik routes were not rendered"
  restore_apply_kubernetes_routes "$work/kubernetes-routes.yml" \
    || production_fail "Kubernetes Traefik routes could not be applied"
}

remove_google_auth_workloads() {
  local resource path
  for resource in deployment/oauth2-proxy service/oauth2-proxy configmap/oauth-config deployment/redis service/redis; do
    path="$work/optional-resource.json"
    kube get "$resource" --ignore-not-found -o json > "$path"
    if jq -e '.metadata != null' "$path" > /dev/null 2>&1; then
      jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"' "$path" > /dev/null \
        || production_fail "refusing to remove unowned Google authentication resource: $resource"
      kube delete "$resource" --wait=true --timeout="${timeout}s" > /dev/null
    fi
  done
}

diagnostics() {
  # Never dump raw logs, environment, manifests, Secret data or event messages.
  kube get deployments,pods,jobs,pvc -o wide >&2 || true
  kube get events -o custom-columns=TYPE:.type,REASON:.reason,KIND:.involvedObject.kind,NAME:.involvedObject.name >&2 || true
  kube --namespace kube-system get deployments,pods,jobs -o wide >&2 || true
}

guard_helm_config() {
  kube --namespace kube-system get helmchartconfig traefik --ignore-not-found -o json \
    > "$work/existing-helm-config.json"
  if [[ -s $work/existing-helm-config.json ]]; then
    jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"' \
      "$work/existing-helm-config.json" > /dev/null \
      || production_fail "refusing to overwrite an unowned Traefik HelmChartConfig"
  fi
}

guard_ingress_service() {
  remove_ingress_nodeports
  wait_ingress_service_convergence true \
    || production_fail "ingress does not match the requested exposure without NodePorts"
}

guard_acme_claim() {
  [[ $(jq -r 'has("https")' "$work/config.json") == true ]] || return 0
  kube --namespace kube-system get pvc recipe-db-acme --ignore-not-found -o json \
    > "$work/existing-acme-claim.json"
  if [[ -s $work/existing-acme-claim.json ]]; then
    jq -e --arg class "$storage_class" '
      .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
      and .spec.storageClassName == $class
      and .spec.accessModes == ["ReadWriteOnce"]
      and .spec.resources.requests.storage == "64Mi"
    ' "$work/existing-acme-claim.json" > /dev/null \
      || production_fail "refusing to overwrite an unowned or incompatible ACME claim"
  fi
  kube --namespace kube-system get secret recipe-db-acme-contact --ignore-not-found -o json \
    > "$work/existing-acme-contact.json" 2> "$work/acme-contact-error" \
    || production_fail "cannot inspect existing ACME contact Secret (details suppressed)"
  if [[ -s $work/existing-acme-contact.json ]]; then
    jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"' \
      "$work/existing-acme-contact.json" > /dev/null \
      || production_fail "refusing to overwrite an unowned ACME contact Secret"
  fi
}

ensure_namespace() {
  kube get namespace "$namespace" --ignore-not-found -o json > "$work/existing-namespace.json"
  if [[ -s $work/existing-namespace.json ]]; then
    jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"' \
      "$work/existing-namespace.json" > /dev/null \
      || production_fail "refusing to adopt an unowned application namespace"
    kube get configmap recipe-db-restore --ignore-not-found -o json > "$work/existing-restore-state.json"
    if [[ ${command:-} == recovery-restore && ${restore_mode:-} == existing-reset ]]; then
      [[ -s $work/existing-restore-state.json ]] \
        || production_fail "reset namespace recovery ConfigMap is missing"
      recovery_validate_namespace_handoff "$work/existing-restore-state.json"
    elif [[ -s $work/existing-restore-state.json ]]; then
      jq -e '.data["restore-state.json"] | fromjson |
      (.status == "succeeded" and .phase == "complete")
      or (.status == "succeeded" and .phase == "operator-reopened"
        and .import.status == "complete"
        and (.readChecks.status == "passed" or .readChecks.status == "unavailable")
        and .writesMayHaveOpened == true)' \
        "$work/existing-restore-state.json" > /dev/null \
        || production_fail "target has unresolved or abandoned restore state; keep it isolated and select a new empty target"
    fi
  else
    jq -n --arg ns "$namespace" '{apiVersion:"v1",kind:"Namespace",
      metadata:{name:$ns,labels:{"app.kubernetes.io/part-of":"recipe-db"}}}' > "$work/namespace.json"
    # Create atomically: a namespace appearing concurrently is not implicitly adopted.
    kube create -f "$work/namespace.json" > /dev/null
  fi
}

wait_traefik() {
  local deadline expected
  deadline=$((SECONDS + timeout))
  expected=$(jq -r '.infrastructure.traefik // ""' "$work/config.json")
  [[ -n $expected ]] || production_fail "an explicitly pinned Traefik image is required"
  # A rollout status call alone can observe the old deployment before the Helm controller acts.
  while ((SECONDS < deadline)); do
    if kube --namespace kube-system get deployment traefik -o json > "$work/traefik.json" 2> /dev/null \
      && jq -e --arg image "$expected" --arg checksum "$route_checksum" \
        --argjson https "$(jq 'has("https")' "$work/config.json")" '
        .spec.template.metadata.annotations["recipe-db/routes-checksum"] == $checksum
        and any(.spec.template.spec.containers[]?;
          (.image | sub("^docker.io/"; "")) == ($image | sub("^docker.io/"; ""))
          and any(.args[]?; . == "--providers.file.filename=/etc/recipe-db/routes.yml")
          and (if $https then
            any(.args[]?; . == "--certificatesresolvers.letsencrypt.acme.email=$(ACME_ACCOUNT_EMAIL)")
            and any(.env[]?; .name == "ACME_ACCOUNT_EMAIL"
              and .valueFrom.secretKeyRef == {name:"recipe-db-acme-contact",key:"email"})
            else true end)
          and any(.ports[]?; .containerPort == 3000)
          and any(.volumeMounts[]?; .mountPath == "/etc/recipe-db"))
        and any(.spec.template.spec.volumes[]?; .secret.secretName == "recipe-db-routes")
      ' "$work/traefik.json" > /dev/null; then
      kube --namespace kube-system rollout status deployment/traefik \
        --timeout="$((deadline - SECONDS + 1))s"
      return
    fi
    sleep 1
  done
  printf 'production: timed out waiting for the configured Traefik Helm rollout\n' >&2
  return 1
}

wait_deployments() {
  local deployment
  kube get deployments -o json > "$work/deployments.json" || return 1
  jq -er '.items[].metadata.name' "$work/deployments.json" > "$work/deployments" || return 1
  while IFS= read -r deployment; do
    kube rollout status "deployment/$deployment" --timeout="${timeout}s" || return 1
  done < "$work/deployments"
}

lifecycle_inventory() {
  local actual=$1 expected=$2 saved=$3 release=$4
  rm -f "$work/startup-inventory.json" "$work/startup-mode" "$work/startup-validation.json"
  jq -en --arg release "$release" --slurpfile actual "$actual" \
    --slurpfile expected "$expected" --slurpfile saved "$saved" \
    --slurpfile projects "$work/projects.jsonl" '
    def group: .metadata.labels["recipe-db.io/startup-group"];
    def names: map(.metadata.name) | sort;
    def validgroup: . as $g | ["foundation","backend","gateway","projection"] | index($g) != null;
    def application: select(.metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics");
    [$actual[0].items[] | application] as $live |
    [$expected[0][] | application] as $expected |
    [$saved[0][] | select(.name != "prometheus" and .name != "grafana" and .name != "kube-state-metrics")] as $saved |
    [$projects[] | select(.category == "frontend" or .category == "api" or .category == "backend")] as $apps |
    (if ($apps | length) > 0 and all($apps[]; has("startupGroup") | not)
      then "legacy"
      elif ($apps | length) > 0 and all($apps[]; .startupGroup | validgroup)
      then "grouped" else "invalid" end) as $mode |
    (($expected | type == "array" and length > 0) and
      ($live | type == "array") and ($saved | type == "array") and
      ($expected | names) == ($live | names) and
      ($expected | names) == ([$saved[].name] | sort) and
      ([$expected[].metadata.name] | unique | length) == ($expected | length) and
      ([$live[].metadata.name] | unique | length) == ($live | length) and
      ([$saved[].name] | unique | length) == ($saved | length) and
      ([$apps[].name] | unique | length) == ($apps | length) and
      all($apps[]; . as $p | any($expected[]; .metadata.name == $p.name)) and
      all($expected[]; . as $e |
        [$live[] | select(.metadata.name == $e.metadata.name)] as $matches |
        ($matches | length) == 1 and
        $e.spec.template.metadata.annotations["recipe-db/release"] == $release and
        $matches[0].spec.template.metadata.annotations["recipe-db/release"] == $release and
        any($saved[]; .name == $e.metadata.name and .release == $release and
          (.replicas | type == "number" and . >= 0 and floor == .)) and
        (if $mode == "grouped" then
          ($e | group | validgroup) and ($matches[0] | group) == ($e | group)
        elif $mode == "legacy" then
          if any($apps[]; .name == $e.metadata.name) then
            ($e | group) == null and ($matches[0] | group) == null
          else
            (($matches[0] | group) == null or ($matches[0] | group) == ($e | group))
          end
        else false end)) and
      (if $mode == "grouped" then
        all($apps[]; . as $p | any($expected[];
          .metadata.name == $p.name and group == $p.startupGroup))
      else $mode == "legacy" end)) as $valid |
    if $valid then
      {mode:$mode, workloads:[$saved[] as $s |
        ($expected | map(select(.metadata.name == $s.name)) | .[0]) as $e |
        {name:$s.name,replicas:$s.replicas,release:$s.release,
         group:(if $mode == "grouped" then ($e | group) else null end)}]}
    else error("startup inventory mismatch") end
  ' > "$work/startup-validation.json" || {
    printf 'production: startup groups, workload membership or release do not match the saved immutable release\n' >&2
    return 1
  }
  jq -c .workloads "$work/startup-validation.json" > "$work/startup-inventory.json" \
    && jq -r .mode "$work/startup-validation.json" > "$work/startup-mode"
}

backup_validate_saved_frontend_modes() {
  local deployments=${1:-} current release
  if jq -en --slurpfile prior "$work/prior-workloads.json" --slurpfile projects "$work/projects.jsonl" '
    all($projects[] | select(.category == "frontend"); . as $project |
      [$prior[0][] | select(.name == $project.name)] as $saved |
      ($saved | length) == 1 and $saved[0].modeSource == "named-container"
      and ($saved[0].mode | type == "string" and length > 0))
  ' > /dev/null; then
    return 0
  fi
  if [[ -n ${backup_legacy_frontend_modes_verified:-} &&
    ${backup_legacy_frontend_modes_verified} == "${snapshot:-}" ]]; then return 0; fi
  case $command in
    backup-exit | backup-capture | maintenance-restore) ;;
    *)
      printf 'production: historical frontend MODE provenance cannot be proved for this recovery phase; retain state and investigate\n' >&2
      return 1
      ;;
  esac
  release=$(jq -er .source.artifact "$snapshot/backup-state.json") || return 1
  current=$(cluster_operation_lock_status) || return 1
  jq -e --arg holder "$backup_id" --arg release "$release" \
    --slurpfile state "$snapshot/backup-state.json" '
    .spec.holderIdentity == $holder
    and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and .metadata.annotations["recipe-db/operation"] == "backup"
    and .metadata.annotations["recipe-db/release"] == $release
    and (.metadata.annotations["recipe-db/phase"] == "maintenance-entered"
      or .metadata.annotations["recipe-db/phase"] == "upload-pending"
      or .metadata.annotations["recipe-db/phase"] == "captured"
      or .metadata.annotations["recipe-db/phase"] == "maintenance-entry-barrier"
      or .metadata.annotations["recipe-db/phase"] == "maintenance-entering"
      or .metadata.annotations["recipe-db/phase"] == "maintenance-entry-aborting"
      or .metadata.annotations["recipe-db/phase"] == "maintenance-entry-aborted"
      or (.metadata.annotations["recipe-db/phase"] == "recovery-required"
        and ($state[0].phase == "maintenance-entry-interrupted"
          or $state[0].phase == "maintenance-entry-aborting")))
  ' <<< "$current" > /dev/null || {
    printf 'production: historical frontend MODE provenance is ambiguous after recovery started; retain state and investigate\n' >&2
    return 1
  }
  if [[ -z $deployments ]]; then
    deployments="$work/legacy-frontend-deployments.json"
    kube get deployments -o json > "$deployments" || return 1
  fi
  jq -e --slurpfile prior "$work/prior-workloads.json" --slurpfile projects "$work/projects.jsonl" '
    . as $actual | all($projects[] | select(.category == "frontend"); . as $project |
      [$prior[0][] | select(.name == $project.name)] as $saved |
      [$actual.items[] | select(.metadata.name == $project.name)] as $deployment |
      ($saved | length) == 1 and ($deployment | length) == 1
      and ($saved[0].modeSource == null or $saved[0].modeSource == "named-container")
      and (($saved[0].mode // "production") | type == "string" and length > 0)
      and ([$deployment[0].spec.template.spec.containers[] |
        select(.name == $project.name)] as $named |
        ($named | length) == 1 and
        ([$named[0].env[]? | select(.name == "MODE") | .value] as $modes |
          ($modes == [] and ($saved[0].mode // "production") == "production")
          or $modes == [($saved[0].mode // "production")]))
      and all($deployment[0].spec.template.spec.containers[] | select(.name != $project.name);
        [.env[]? | select(.name == "MODE")] == []))
  ' "$deployments" > /dev/null || {
    printf 'production: historical frontend MODE is ambiguous from live container topology; retain state and investigate\n' >&2
    return 1
  }
  backup_legacy_frontend_modes_verified=$snapshot
}

backup_validate_saved_replica_support() {
  local workloads=${1:-$work/prior-workloads.json} unsupported
  unsupported=$(jq -r --slurpfile projects "$work/projects.jsonl" '
    .[] | . as $saved |
    select(.replicas == 0 and
      (any($projects[]; .name == $saved.name and .category == "frontend") | not)) |
    "deployment/\(.name)"' "$workloads") || return 1
  if [[ -n $unsupported ]]; then
    printf 'production: zero-replica backend or infrastructure workloads cannot be safely resumed; retain state and investigate:\n%s\n' \
      "$unsupported" >&2
    return 1
  fi
}

backup_validate_startup_inventory() {
  local deployments=$1 release=$2
  backup_validate_saved_frontend_modes "$deployments" || return 1
  backup_validate_saved_replica_support || return 1
  yq -o=json -I=0 'select(.kind == "Deployment")' "$work/rendered.yml" \
    | jq -s '.' > "$work/startup-expected.json" || return 1
  lifecycle_inventory "$deployments" "$work/startup-expected.json" \
    "$work/prior-workloads.json" "$release" || return 1
  if [[ $(cat "$work/startup-mode") == grouped ]]; then
    jq -e 'any(.[]; .name == "graphql" and .group == "gateway" and .replicas > 0)
      and any(.[]; .name == "search" and .group == "projection")
      and any(.[]; .name == "browse" and .group == "gateway")
      and any(.[]; .name == "nats" and .group == "foundation" and .replicas > 0)' \
      "$work/startup-inventory.json" > /dev/null || {
      printf 'production: core startup groups do not match the required dependency barriers\n' >&2
      return 1
    }
  fi
  jq -e --slurpfile projects "$work/projects.jsonl" --rawfile mode "$work/startup-mode" '
    (sort == ($projects | map(select(.name != "graphql" and
      (if ($mode | rtrimstr("\n")) == "grouped" then true
       else (.category == "api" or .category == "backend" or .name == "browse" or .name == "mcp") end)) | .name) | sort))
  ' "$work/maintenance-workloads.json" > /dev/null || {
    printf 'production: saved maintenance workload membership differs from the release\n' >&2
    return 1
  }
  jq -se --slurpfile projects "$work/projects.jsonl" '
    (map(.name) | sort) == ($projects | map(select(.backupRole == "authoritative-read-only"
      or .backupRole == "cleanup-participant") | .name) | sort)
  ' "$work/backup-pvcs.jsonl" > /dev/null || {
    printf 'production: saved backup PVC workload membership differs from the release\n' >&2
    return 1
  }
}

backup_state_write() {
  local status=$1 phase=$2
  if [[ $command == restore || $command == cutover-restore || $command == recovery-* ]]; then
    restore_state_write in-progress "$phase"
    return
  fi
  jq --arg status "$status" --arg phase "$phase" \
    --arg updatedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg command "$command" \
    '.status=$status | .phase=$phase | .updatedAt=$updatedAt
      | if $command == "maintenance-restore" and $status == "captured" and $phase == "captured"
        then .maintenanceRestored=true else . end' \
    "$snapshot/backup-state.json" > "$snapshot/backup-state.next" \
    && mv "$snapshot/backup-state.next" "$snapshot/backup-state.json" \
    && release_private_file checkpoint
}

backup_wait_pods_gone() {
  local name=$1 deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    kube get pods -l "app.kubernetes.io/name=$name" -o json > "$work/pods.json" || return 1
    if jq -e '(.items | length) == 0' "$work/pods.json" > /dev/null; then
      return 0
    fi
    sleep 2
  done
  printf 'production: timed out waiting for %s Pods to terminate\n' "$name" >&2
  return 1
}

backup_wait_pod_gone() {
  local pod=$1 deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    kube get pod "$pod" --ignore-not-found -o json > "$work/copy-pod.json" || return 1
    if [[ ! -s $work/copy-pod.json ]]; then
      return 0
    fi
    sleep 2
  done
  printf 'production: timed out waiting for read-only copy Pod to terminate\n' >&2
  return 1
}

backup_wait_selected_pvcs_unmounted() {
  local deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    kube get pods -o json > "$work/pods.json" || return 1
    if jq -e --slurpfile pvcs "$work/backup-pvcs.jsonl" '
      [.items[] as $pod | $pod.spec.volumes[]? |
        select(.persistentVolumeClaim.claimName as $claim |
          any($pvcs[]; .pvc == $claim))] | length == 0
    ' "$work/pods.json" > /dev/null; then
      return 0
    fi
    sleep 2
  done
  printf 'production: selected PVCs are still mounted by Pods; refusing backup-mode transition or copy\n' >&2
  return 1
}

backup_role_inventory() {
  local project name role pvc storage
  local authoritative=0 participants=0
  : > "$work/backup-pvcs.jsonl"
  while IFS= read -r project; do
    name=$(jq -r .name <<< "$project")
    role=$(jq -r .backupRole <<< "$project")
    case "$role" in
      authoritative-read-only) ((authoritative += 1)) ;;
      cleanup-participant) ((participants += 1)) ;;
      derived-stateless | excluded-external-cache) continue ;;
      *) production_fail "unclassified backup service: $name" ;;
    esac
    [[ $role != authoritative-read-only && $role != cleanup-participant ]] && continue
    jq -e --arg name "$name" '.volumes | has($name)' "$work/config.json" > /dev/null \
      || production_fail "backup service has no configured PVC: $name"
    pvc=$name
    kube get pvc "$pvc" -o json > "$work/pvc.json" \
      || production_fail "backup PVC is missing: $pvc"
    if [[ $target = pi ]]; then
      production_storage_validate_existing_claim "$name" "$(cat "$work/pvc.json")" \
        || production_fail "backup Pi PVC identity cannot be verified: $pvc"
    fi
    jq -e --arg ns "$namespace" --arg storage "$storage_class" --arg target "$target" '
      .metadata.namespace == $ns
      and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
      and .status.phase == "Bound"
      and (.spec.storageClassName == $storage or ($target == "pi" and .spec.storageClassName == "local-path"))
      and (.spec.accessModes | index("ReadWriteOnce") != null)
    ' "$work/pvc.json" > /dev/null \
      || production_fail "backup PVC is unowned, unbound, or has unexpected storage: $pvc"
    storage=$(jq -ce '
      {uid:.metadata.uid,volumeName:.spec.volumeName,
       storageClassName:.spec.storageClassName,
       requestedStorage:.spec.resources.requests.storage,
       capacity:.status.capacity.storage,
       accessModes:.spec.accessModes,volumeMode:(.spec.volumeMode // "Filesystem")}
      | select(all([.uid,.volumeName,.storageClassName,.requestedStorage,.capacity,.volumeMode][];
          type == "string" and length > 0)
        and (.accessModes | type == "array" and length > 0))
    ' "$work/pvc.json") || production_fail "backup PVC storage identity is incomplete: $pvc"
    kube get deployment "$name" -o json > "$work/deployment.json" \
      || production_fail "backup workload is missing: $name"
    jq -e --arg pvc "$pvc" --arg name "$name" '
      [.spec.template.spec.volumes[] | select(.persistentVolumeClaim != null)] as $volumes
      | ($volumes | length) == 1
        and $volumes[0].persistentVolumeClaim.claimName == $pvc
        and any(.spec.template.spec.containers[];
          .name == $name and any(.volumeMounts[];
            .name == $volumes[0].name and .mountPath == "/data" and (.readOnly // false) == false))
        and .spec.template.metadata.annotations["recipe-db/release"] != null
    ' "$work/deployment.json" > /dev/null \
      || production_fail "backup workload does not mount its own PVC at /data: $name"
    jq -cn --arg name "$name" --arg role "$role" --arg pvc "$pvc" \
      --argjson storage "$storage" \
      '{name:$name,role:$role,pvc:$pvc,storage:$storage}' \
      >> "$work/backup-pvcs.jsonl"
  done < <(jq -c 'select(.category == "backend" or .category == "api")' "$work/projects.jsonl")
  [[ $authoritative = 1 && $participants -gt 0 ]] \
    || production_fail "backup inventory requires one authoritative source and at least one cleanup participant"
  jq -s -e 'any(.[]; .name == "tags" and .role == "cleanup-participant")' \
    "$work/backup-pvcs.jsonl" > /dev/null \
    || production_fail "tags must be classified as a cleanup participant before backup"
}

backup_validate_workload_images() {
  local deployments=$1 names=${2:-null}
  jq -e --slurpfile release "$work/pulled/release.json" --argjson names "$names" '
    . as $actual | all($release[0].images | to_entries[] |
      select($names == null or (.key as $name | $names | index($name))); . as $expected |
      [$actual.items[] | select(.metadata.name == $expected.key) |
        .spec.template.spec.containers[] | select(.name == $expected.key) | .image]
      == [$expected.value])
  ' "$deployments" > /dev/null || {
    printf 'production: workload container images do not match the immutable release inventory\n' >&2
    return 1
  }
}

backup_capture_workloads() {
  local artifact=$1 allow_readonly_graphql=${2:-false}
  kube get deployments -o json > "$work/deployments.json" \
    || production_fail "cannot inspect workload release and replicas"
  backup_validate_workload_images "$work/deployments.json" \
    || production_fail "refusing backup of a different workload version"
  jq -e --arg artifact "$artifact" --argjson readonlyGraphql "$allow_readonly_graphql" \
    --slurpfile projects "$work/projects.jsonl" '
    . as $deployments |
    any($deployments.items[]; .metadata.name == "graphql")
    and all($deployments.items[] | select(.metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics");
      .spec.template.metadata.annotations["recipe-db/release"] == $artifact)
    and all($projects[] | select(.category == "api" or .category == "backend");
      . as $project |
      any($deployments.items[]; . as $deployment |
        $deployment.metadata.name == $project.name and
        ([$deployment.spec.template.spec.containers[] |
          select(.name == $project.name) | .env[]? |
          select(.name == "MODE") | .value] ==
            (if $readonlyGraphql and $project.name == "graphql" then ["maintenance"]
             else ["production"] end))))
  ' "$work/deployments.json" > /dev/null \
    || production_fail "all workloads must be production mode at the requested immutable release"
  jq -e --slurpfile projects "$work/projects.jsonl" '
    . as $actual | all($projects[] | select(.category == "frontend"); . as $project |
      [$actual.items[] | select(.metadata.name == $project.name) |
        .spec.template.spec.containers[] | select(.name == $project.name)] as $containers |
      ($containers | length) == 1 and
      ([$containers[0].env[]? | select(.name == "MODE") | .value] as $modes |
        ($modes | length) <= 1 and all($modes[]; type == "string" and length > 0)))
  ' "$work/deployments.json" > /dev/null \
    || production_fail "frontend MODE must be absent or a single literal value on its named container"
  jq -c --slurpfile projects "$work/projects.jsonl" '[.items[] |
    select(.metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics") |
    .metadata.name as $name | {
    name:$name,
    replicas:(.spec.replicas // 1),
    readyReplicas:(.status.readyReplicas // 0),
    release:.spec.template.metadata.annotations["recipe-db/release"],
    mode:([.spec.template.spec.containers[] | select(.name == $name) |
      .env[]? | select(.name == "MODE") | .value][0] // "production")
  } | if any($projects[]; .name == $name and .category == "frontend")
    then . + {modeSource:"named-container"} else . end]' \
    "$work/deployments.json" > "$work/prior-workloads.json"
  jq -sc '[.[] | select(.name != "graphql" and
    (has("startupGroup") or .category == "api" or .category == "backend" or .name == "browse" or .name == "mcp")) | .name]' \
    "$work/projects.jsonl" > "$work/maintenance-workloads.json"
  backup_validate_startup_inventory "$work/deployments.json" "$artifact" \
    || production_fail "cannot validate backup workload startup inventory"
  jq -r '.items[] | select((.metadata.name == "prometheus" or .metadata.name == "grafana" or .metadata.name == "kube-state-metrics")
    and (.status.readyReplicas // 0) != (.spec.replicas // 1)) |
    "production: warning: monitoring workload " + .metadata.name + " is unavailable; application backup continues"' \
    "$work/deployments.json" >&2
  jq -e 'all(.[] | select(.name != "prometheus" and .name != "grafana" and .name != "kube-state-metrics"); .readyReplicas == .replicas)
    and any(.[]; .name == "graphql" and .replicas > 0)' \
    "$work/prior-workloads.json" > /dev/null \
    || production_fail "all workloads must be ready and GraphQL must have at least one replica"
  kube get pods -o json > "$work/initial-pods.json" \
    || production_fail "cannot inspect PVC-attached Pods before backup"
  while IFS= read -r entry; do
    local name pvc replicas
    name=$(jq -r .name <<< "$entry")
    pvc=$(jq -r .pvc <<< "$entry")
    replicas=$(jq -er --arg name "$name" '.[] | select(.name == $name) | .replicas' \
      "$work/prior-workloads.json")
    jq -e --arg name "$name" --arg pvc "$pvc" --argjson replicas "$replicas" '
      [.items[] as $pod |
        select(any($pod.spec.volumes[]?;
          .persistentVolumeClaim.claimName == $pvc)) | $pod] as $mounted |
      ($mounted | length) == $replicas
      and all($mounted[]; .metadata.labels["app.kubernetes.io/name"] == $name
        and .status.phase == "Running" and .metadata.deletionTimestamp == null)
    ' "$work/initial-pods.json" > /dev/null \
      || production_fail "selected PVC has an unexpected or terminating Pod: $pvc"
  done < "$work/backup-pvcs.jsonl"
  kube get configmap recipe-db-release -o json > "$work/deployed-release.json" \
    || production_fail "deployed immutable release metadata is missing"
  jq -e --arg artifact "$artifact" --arg revision "$revision" \
    '.data.artifact == $artifact and .data.revision == $revision' \
    "$work/deployed-release.json" > /dev/null \
    || production_fail "deployed release metadata does not match the requested release"
  kube get secret recipe-db-runtime -o json > "$work/deployed-secret.json" 2> "$work/secret-error" \
    || production_fail "deployed runtime Secret is missing (details suppressed)"
  jq -e --arg ns "$namespace" --argjson keys "$(printf '%s\n' "${secret_keys[@]}" | jq -R . | jq -s .)" '
    .metadata.namespace == $ns and
    .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db" and
    (. as $secret | all($keys[]; . as $key | ($secret.data[$key] | type == "string" and length > 0)))
  ' "$work/deployed-secret.json" > /dev/null \
    || production_fail "deployed runtime Secret is unowned or incomplete"
  kube get service graphql-projection -o json > "$work/projection-service.json" \
    || production_fail "release must provide the private projection routing service"
  jq -e '.spec.type == "ClusterIP" and .spec.selector["app.kubernetes.io/name"] == "graphql"
    and .spec.ports == [{name:"graphql",port:4000,targetPort:4000,protocol:"TCP"}]' \
    "$work/projection-service.json" > /dev/null \
    || production_fail "private projection service is not in its normal state"
  cp "$work/deployments.json" "$work/backup-transition-anchor.json" \
    || production_fail "cannot preserve the validated pre-barrier workload state"
}

backup_remove_cleanup_job() {
  local deadline=$((SECONDS + timeout))
  kube get job backup-cleanup --ignore-not-found -o json > "$work/existing-cleanup-job.json" \
    || return 1
  [[ -s $work/existing-cleanup-job.json ]] || return 0
  jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"' \
    "$work/existing-cleanup-job.json" > /dev/null || {
    printf 'production: refusing to delete an unowned backup-cleanup Job\n' >&2
    return 1
  }
  kube delete job backup-cleanup --wait=true --timeout="${timeout}s" > /dev/null || return 1
  while ((SECONDS < deadline)); do
    kube get pods -l job-name=backup-cleanup -o json > "$work/cleanup-pods.json" || return 1
    if jq -e '.items | length == 0' "$work/cleanup-pods.json" > /dev/null; then return 0; fi
    sleep 1
  done
  printf 'production: cleanup worker Pods remain; refusing to proceed\n' >&2
  return 1
}

backup_cleanup_job() {
  yq -o=yaml 'select(.kind == "Job" and .metadata.name == "backup-cleanup")' \
    "$work/rendered.yml" > "$work/backup-cleanup-job.yml"
  [[ -s $work/backup-cleanup-job.yml ]] || {
    printf 'production: immutable release did not render the metadata-derived cleanup Job\n' >&2
    return 1
  }
  cluster_operation_lock_update cleanup || return 1
  backup_remove_cleanup_job || return 1
  kube apply -f "$work/backup-cleanup-job.yml" > /dev/null || return 1
  kube patch job backup-cleanup --type=merge -p '{"spec":{"suspend":false}}' > /dev/null || return 1
  if kube wait --for=condition=complete "job/backup-cleanup" --timeout="${timeout}s" \
    && kube get job backup-cleanup -o json > "$work/cleanup-result.json" \
    && jq -e 'any(.status.conditions[]?; .type == "Complete" and .status == "True")' \
      "$work/cleanup-result.json" > /dev/null; then
    return 0
  fi
  backup_remove_cleanup_job || return 1
  printf 'production: cleanup exhausted its per-operation retries or failed validation; snapshot capture is prohibited\n' >&2
  return 1
}

backup_transition_cleanup() {
  local deadline result=0 signalled=false
  if [[ -n $pod_watch_pid ]]; then
    if kill "$pod_watch_pid" 2> /dev/null; then signalled=true; fi
    deadline=$((SECONDS + 3))
    while kill -0 "$pod_watch_pid" 2> /dev/null && ((SECONDS < deadline)); do sleep 0.1; done
    if kill -0 "$pod_watch_pid" 2> /dev/null; then
      kill -KILL "$pod_watch_pid" 2> /dev/null || true
    fi
    wait "$pod_watch_pid" 2> /dev/null || result=$?
    pod_watch_pid=
    if ! $signalled || ((result != 143 && result != 137)); then
      printf 'production: Pod termination watch exited before cancellation (status %s)\n' "$result" >&2
      return 1
    fi
  fi
  return 0
}

backup_transition_begin() {
  local desired=$1 anchor=${2:-} resource_version
  backup_transition_cleanup || return 1
  backup_transition_sequence=$((${backup_transition_sequence:-0} + 1))
  backup_transition_dir="$work/transition-$backup_transition_sequence"
  mkdir "$backup_transition_dir" || return 1
  cp "$desired" "$backup_transition_dir/desired.json" || return 1
  : > "$backup_transition_dir/barrier.jsonl"
  if [[ -n $anchor ]]; then
    cp "$anchor" "$backup_transition_dir/anchor-deployments.json" || return 1
    cp "$work/graphql-barrier-verification/submitted.jsonl" "$backup_transition_dir/barrier.jsonl" || return 1
    jq -se 'length == 1 and .[0].metadata.name == "graphql" and .[0].spec.replicas > 0' \
      "$backup_transition_dir/barrier.jsonl" > /dev/null || return 1
  fi
  jq -e 'type == "array" and length > 0
    and (map(.name) | length == (unique | length))
    and all(.[]; (.name | type == "string" and test("^[a-z][a-z0-9-]*$"))
      and (.replicas | type == "number" and floor == . and . >= 0)
      and (if has("mode") then
        (.mode | type == "string" and length > 0) and .replicas > 0
        and (if has("storageMode") then .storageMode == "production" else true end)
        else .replicas == 0 and (has("storageMode") | not) end))' "$backup_transition_dir/desired.json" > /dev/null || return 1
  kube get deployments -o json > "$backup_transition_dir/initial-deployments.json" || return 1
  backup_transition_validate_anchor "$backup_transition_dir/initial-deployments.json" || return 1
  kube get replicasets -o json > "$backup_transition_dir/initial-replicasets.json" || return 1
  kube get --raw "/api/v1/namespaces/$namespace/pods" > "$backup_transition_dir/initial-pods.json" || return 1
  jq -e --slurpfile desired "$backup_transition_dir/desired.json" '
    .items as $deployments | all($desired[0][]; . as $want |
      [$deployments[] | select(.metadata.name == $want.name)] as $found |
      ($found | length) == 1 and
      ($found[0].metadata.uid | type == "string" and length > 0)
      and ($found[0].metadata.resourceVersion | type == "string" and length > 0))
  ' "$backup_transition_dir/initial-deployments.json" > /dev/null || return 1
  jq --slurpfile desired "$backup_transition_dir/desired.json" \
    --slurpfile deployments "$backup_transition_dir/initial-deployments.json" \
    --slurpfile replicasets "$backup_transition_dir/initial-replicasets.json" '
    [$deployments[0].items[] |
      select(.metadata.name as $name | any($desired[0][]; .name == $name)) |
      .metadata.uid] as $deploymentUIDs |
    [$replicasets[0].items[] |
      select(any(.metadata.ownerReferences[]?; .controller == true and .kind == "Deployment"
        and (.uid as $uid | $deploymentUIDs | index($uid)))) |
      .metadata.uid] as $replicaSetUIDs |
    [.items[] |
      select((.metadata.labels["app.kubernetes.io/name"] as $name |
        any($desired[0][]; .name == $name)) or
        any(.metadata.ownerReferences[]?; .controller == true and .kind == "ReplicaSet"
          and (.uid as $uid | $replicaSetUIDs | index($uid)))) |
      {uid:.metadata.uid,name:.metadata.name,
        optionalContainers:([.spec.initContainers[]? | select(.restartPolicy == "Always") | .name]
          + [.spec.ephemeralContainers[]?.name]),
        containers:([.spec.containers[].name] +
          [. as $pod | .spec.initContainers[]? |
            select(.restartPolicy == "Always") | .name as $name |
            select(any($pod.status.initContainerStatuses[]?;
              .name == $name and (.state.running != null or .state.terminated != null
                or (.restartCount // 0) > 0))) | .name]
          + [. as $pod | .spec.ephemeralContainers[]? | .name as $name |
            select(any($pod.status.ephemeralContainerStatuses[]?;
              .name == $name and (.state.running != null or .state.terminated != null
                or (.restartCount // 0) > 0))) | .name])}]
  ' "$backup_transition_dir/initial-pods.json" > "$backup_transition_dir/original-identities.json" || return 1
  jq -e 'all(.[]; (.uid | type == "string" and length > 0)
    and (.containers | length > 0)) and (map(.uid) | length == (unique | length))' \
    "$backup_transition_dir/original-identities.json" > /dev/null || return 1
  resource_version=$(jq -er 'select(.kind == "PodList" and (.items | type == "array")) |
    .metadata.resourceVersion |
    select(type == "string" and length > 0)' "$backup_transition_dir/initial-pods.json") || {
    printf 'production: Pod list has no resource version; transition is prohibited\n' >&2
    return 1
  }
  : > "$backup_transition_dir/termination-events.json"
  : > "$backup_transition_dir/watch-error"
  backup_transition_deadline=$((SECONDS + timeout))
  # The resource version covers changes even if the watch connects after submission.
  kubectl --kubeconfig "$work/kubeconfig" --context "$context" --namespace "$namespace" \
    --request-timeout="${timeout}s" get \
    --raw "/api/v1/namespaces/$namespace/pods?watch=true&resourceVersion=$resource_version&timeoutSeconds=$timeout" \
    > "$backup_transition_dir/termination-events.json" 2> "$backup_transition_dir/watch-error" &
  pod_watch_pid=$!
}

backup_transition_validate_anchor() {
  local deployments=$1
  [[ -f $backup_transition_dir/anchor-deployments.json ]] || return 0
  backup_validate_workload_images "$deployments" || return 1
  backup_validate_startup_inventory "$deployments" "$artifact" || return 1
  jq -e --slurpfile prior "$work/prior-workloads.json" '
    [$prior[0][] | select(.name == "graphql")] as $saved |
    [.items[] | select(.metadata.name == "graphql")] as $current |
    ($saved | length) == 1 and ($current | length) == 1
    and $current[0].spec.replicas == $saved[0].replicas
    and ($current[0].status.readyReplicas // 0) == $saved[0].replicas
    and [$current[0].spec.template.spec.containers[] |
      select(.name == "graphql") | [.env[]? | select(.name == "MODE")]] ==
      [[{name:"MODE",value:"backup"}]]
  ' "$deployments" > /dev/null || {
    printf 'production: GraphQL backup barrier changed during the transition\n' >&2
    return 1
  }
  jq -e --slurpfile anchor "$backup_transition_dir/anchor-deployments.json" '
    def stable:
      .metadata.name as $name |
      .spec | del(.replicas,.strategy) |
      .template.spec.containers |= map(
        if .name == $name or .name == "storage-version" then
          .env = [.env[]? | select(.name != "MODE")] else . end) |
      .template.spec.initContainers |= ((. // []) | map(
        if .name == "storage-version" or .name == "storage-version-gate" then
          .env = [.env[]? | select(.name != "MODE")] else . end));
    .items as $live |
    ($live | map(.metadata.name) | sort) == ($anchor[0].items | map(.metadata.name) | sort)
    and all($anchor[0].items[]; . as $old |
      [$live[] | select(.metadata.name == $old.metadata.name)] as $current |
      ($current | length) == 1 and $current[0].metadata.uid == $old.metadata.uid
      and $current[0].metadata.labels == $old.metadata.labels
      and ($current[0] | stable) == ($old | stable))
  ' "$deployments" > /dev/null || {
    printf 'production: workloads drifted from the validated pre-barrier state; transition is prohibited\n' >&2
    return 1
  }
}

backup_transition_submit() {
  local selective_stop=${1:-false} desired name patch
  : > "$backup_transition_dir/submitted.jsonl"
  while IFS= read -r desired; do
    name=$(jq -er .name <<< "$desired") || return 1
    if [[ $selective_stop == true ]] && jq -e '.replicas == 0 and (has("mode") | not)' <<< "$desired" > /dev/null \
      && jq -e --arg name "$name" '
      any(.items[]; .metadata.name == $name and .spec.replicas == 0)
    ' "$backup_transition_dir/initial-deployments.json" > /dev/null; then
      jq -c --arg name "$name" '.items[] | select(.metadata.name == $name)' \
        "$backup_transition_dir/initial-deployments.json" >> "$backup_transition_dir/submitted.jsonl" || return 1
      continue
    fi
    patch=$(jq -cn --argjson desired "$desired" \
      --slurpfile deployments "$backup_transition_dir/initial-deployments.json" '
      def mode($mode): {name:.name,env:[{name:"MODE",value:$mode}]};
      ($deployments[0].items[] | select(.metadata.name == $desired.name)) as $old |
      (if $desired | has("mode") then
        $old.spec.template.spec as $spec |
        {spec:{replicas:$desired.replicas,strategy:{type:"Recreate",rollingUpdate:null},
          template:{spec:{
            containers:[$spec.containers[] |
              select(.name == $desired.name or .name == "storage-version") |
              mode(if .name == $desired.name then $desired.mode else ($desired.storageMode // $desired.mode) end)],
            initContainers:[$spec.initContainers[]? |
              select(.name == "storage-version" or .name == "storage-version-gate") |
              mode($desired.storageMode // $desired.mode)]
          }}}}
      else {spec:{replicas:$desired.replicas}} end) |
      .metadata = {uid:$old.metadata.uid,resourceVersion:$old.metadata.resourceVersion}') || return 1
    kube patch "deployment/$name" --type=strategic -p "$patch" -o json \
      > "$backup_transition_dir/submitted-$name.json" || return 1
    jq -e --argjson desired "$desired" \
      --slurpfile initial "$backup_transition_dir/initial-deployments.json" '
      def normalize:
        .spec.containers |= (map(.env = ((.env // []) | sort_by(.name))) | sort_by(.name)) |
        .spec.initContainers |= ((. // []) |
          map(.env = ((.env // []) | sort_by(.name))) | sort_by(.name));
      ($initial[0].items[] | select(.metadata.name == $desired.name)) as $old |
      ($old.spec.template |
        if $desired | has("mode") then
          .spec.containers |= map(if .name == $desired.name or .name == "storage-version" then
            .env = ([.env[]? | select(.name != "MODE")] +
              [{name:"MODE",value:(if .name == $desired.name then $desired.mode else ($desired.storageMode // $desired.mode) end)}])
            else . end) |
          if .spec.initContainers then
            .spec.initContainers |= map(if .name == "storage-version" or .name == "storage-version-gate" then
              .env = ([.env[]? | select(.name != "MODE")] + [{name:"MODE",value:($desired.storageMode // $desired.mode)}])
              else . end)
          else . end
        else . end | normalize) as $expected |
      .metadata.name == $desired.name and .metadata.uid == $old.metadata.uid
      and (.metadata.generation | type == "number" and . >= 1 and floor == .)
      and .spec.replicas == $desired.replicas
      and (.spec.template | normalize) == $expected
      and (if $desired | has("mode") then .spec.strategy.type == "Recreate" else true end)
    ' "$backup_transition_dir/submitted-$name.json" > /dev/null || {
      printf 'production: Deployment update did not establish the intended state: %s\n' "$name" >&2
      return 1
    }
    jq -c . "$backup_transition_dir/submitted-$name.json" >> "$backup_transition_dir/submitted.jsonl" || return 1
  done < <(jq -c '.[]' "$backup_transition_dir/desired.json")
}

backup_transition_watch_events() {
  python3 - "$backup_transition_dir/termination-events.json" "${pod_watch_pid:+live}" \
    > "$backup_transition_dir/events-complete.json" << 'PY'
import pathlib
import re
import sys

data = pathlib.Path(sys.argv[1]).read_bytes()
end = data.rfind(b"\n") + 1
trailing = data[end:]
if trailing.strip():
    event_type = re.match(rb'\s*\{\s*"type"\s*:\s*"([^"]*)"', trailing)
    if event_type and event_type[1] == b"ERROR":
        sys.exit("production: Pod watch ended during an error event")
    if not sys.argv[2]:
        sys.exit("production: Pod watch ended with an incomplete event")
sys.stdout.buffer.write(data[:end])
PY
}

backup_transition_watch_ok() {
  local result
  [[ ! -s $backup_transition_dir/watch-error ]] || {
    printf 'production: Pod termination watch failed; transition is prohibited\n' >&2
    return 1
  }
  if [[ -n $pod_watch_pid ]] && ! kill -0 "$pod_watch_pid" 2> /dev/null; then
    result=0
    wait "$pod_watch_pid" || result=$?
    pod_watch_pid=
    printf 'production: Pod termination watch exited before cancellation (status %s)\n' "$result" >&2
    return 1
  fi
  backup_transition_watch_events || return 1
  jq -se 'all(.[]; .type == "ADDED" or .type == "MODIFIED" or .type == "DELETED"
    or .type == "BOOKMARK")' "$backup_transition_dir/events-complete.json" > /dev/null || {
    printf 'production: Pod termination watch history is unavailable or failed\n' >&2
    return 1
  }
}

backup_transition_evidence() {
  local evidence
  backup_transition_watch_events || return 2
  evidence=$(jq -s --slurpfile expected "$backup_transition_dir/original-identities.json" \
    --slurpfile desired "$backup_transition_dir/desired.json" \
    --slurpfile deployments "$backup_transition_dir/initial-deployments.json" \
    --slurpfile replicasets "$backup_transition_dir/initial-replicasets.json" '
    def clean:
      .state.terminated as $end |
      $end != null and ($end.finishedAt | type == "string" and length > 0)
      and ($end.exitCode == 0 or ($end.exitCode == 143 and ($end.signal // 15) == 15))
      and ($end.signal // 0) != 9 and $end.reason != "OOMKilled";
    . as $events |
    def selected($pod; $want):
      $pod.metadata.labels["app.kubernetes.io/name"] == $want.name
      or any($replicasets[0].items[]; . as $rs |
        any($pod.metadata.ownerReferences[]?; .controller == true and .kind == "ReplicaSet"
          and .uid == $rs.metadata.uid)
        and any($deployments[0].items[]; . as $deployment |
          $deployment.metadata.name == $want.name
          and any($rs.metadata.ownerReferences[]?; .controller == true and .kind == "Deployment"
            and .uid == $deployment.metadata.uid)));
    any($events[] | select(.type == "ADDED" or .type == "MODIFIED" or .type == "DELETED");
      .object as $pod |
      ($pod.metadata.uid as $uid | all($expected[0][]; .uid != $uid))
      and any($desired[0][]; . as $want | selected($pod; $want)
        and (if $want.replicas == 0 then true else
          [$pod.spec.containers[]? | select(.name == $want.name) |
            .env[]? | select(.name == "MODE") | .value] != [$want.mode] end))) as $unexpected |
    [$expected[0][] | . as $pod |
      [$events[] | select(.type == "DELETED" and .object.metadata.uid == $pod.uid)] as $deleted |
      {observed:($deleted | length > 0),
        clean:all($deleted[];
          (($pod.optionalContainers // []) + [.object.spec.ephemeralContainers[]?.name]) as $optional |
          ([.object.status.containerStatuses[]?, .object.status.initContainerStatuses[]?,
            .object.status.ephemeralContainerStatuses[]?]) as $statuses |
          all($pod.containers[]; . as $name |
            [$statuses[] | select(.name == $name)] as $found |
            ($found | length) == 1 and ($found[0] | clean))
          and all((.object.status.initContainerStatuses[]?, .object.status.ephemeralContainerStatuses[]?) |
            select(.name as $name | $optional | index($name)) |
            select(.state.running != null or .state.terminated != null or (.restartCount // 0) > 0);
            clean))}] |
    if $unexpected or any(.[]; .observed and (.clean | not)) then 2
    elif all(.[]; .observed and .clean) then 0 else 1 end
  ' "$backup_transition_dir/events-complete.json" 2> /dev/null) || return 2
  return "$evidence"
}

backup_transition_check() {
  kube get pods -o json > "$backup_transition_dir/current-pods.json" || return 2
  kube get deployments -o json > "$backup_transition_dir/current-deployments.json" || return 2
  kube get replicasets -o json > "$backup_transition_dir/current-replicasets.json" || return 2
  backup_transition_validate_anchor "$backup_transition_dir/current-deployments.json" || return 2
  jq -en --slurpfile desired "$backup_transition_dir/desired.json" \
    --slurpfile submitted "$backup_transition_dir/submitted.jsonl" \
    --slurpfile barrier "$backup_transition_dir/barrier.jsonl" \
    --slurpfile originals "$backup_transition_dir/original-identities.json" \
    --slurpfile pods "$backup_transition_dir/current-pods.json" \
    --slurpfile deployments "$backup_transition_dir/current-deployments.json" \
    --slurpfile replicasets "$backup_transition_dir/current-replicasets.json" '
    def controller($kind):
      [.metadata.ownerReferences[]? | select(.controller == true)] |
      if length == 1 and .[0].kind == $kind and .[0].apiVersion == "apps/v1"
        then .[0] else null end;
    def template: del(.metadata.labels["pod-template-hash"]);
    def owned($pod; $deployment):
      ($pod | controller("ReplicaSet")) as $owner |
      [$replicasets[0].items[] | select(.metadata.uid == $owner.uid
        and .metadata.name == $owner.name)] as $rs |
      ($rs[0] | controller("Deployment")) as $parent |
      $owner != null and ($rs | length) == 1 and $parent != null
      and $parent.uid == $deployment.metadata.uid
      and $parent.name == $deployment.metadata.name;
    def replacement($pod; $deployment; $want):
      ($pod | controller("ReplicaSet")) as $owner |
      [$replicasets[0].items[] | select(.metadata.uid == $owner.uid
        and .metadata.name == $owner.name)] as $rs |
      owned($pod; $deployment)
      and ($pod.metadata.uid | type == "string" and length > 0)
      and $pod.metadata.labels["app.kubernetes.io/name"] == $want.name
      and ($pod.metadata.labels["pod-template-hash"] | type == "string" and length > 0)
      and $pod.metadata.labels["pod-template-hash"] == $rs[0].metadata.labels["pod-template-hash"]
      and $pod.metadata.labels["pod-template-hash"] == $rs[0].spec.template.metadata.labels["pod-template-hash"]
      and $pod.metadata.deletionTimestamp == null
      and $pod.status.phase == "Running"
      and any($pod.status.conditions[]?; .type == "Ready" and .status == "True")
      and ($pod.metadata.uid as $uid | all($originals[0][]; .uid != $uid))
      and ($rs[0].spec.template | template) == ($deployment.spec.template | template)
      and all(($deployment.spec.template.metadata.labels // {} | to_entries)[];
        . as $label | $pod.metadata.labels[$label.key] == $label.value)
      and all(($deployment.spec.template.metadata.annotations // {} | to_entries)[];
        . as $annotation | $pod.metadata.annotations[$annotation.key] == $annotation.value)
      and $pod.spec.containers == $deployment.spec.template.spec.containers
      and ($pod.spec.initContainers // []) == ($deployment.spec.template.spec.initContainers // [])
      and ($pod.spec.ephemeralContainers // []) == ($deployment.spec.template.spec.ephemeralContainers // [])
      and ($pod.spec.volumes // []) == ($deployment.spec.template.spec.volumes // [])
      and all(($pod.spec.containers[] |
          select(.name == $want.name or .name == "storage-version")),
        ($pod.spec.initContainers[]? |
          select(.name == "storage-version" or .name == "storage-version-gate"));
        [.env[]? | select(.name == "MODE")] ==
          [{name:"MODE",value:(if .name == $want.name then $want.mode else ($want.storageMode // $want.mode) end)}]);
    all($originals[0][]; . as $old |
      all($pods[0].items[]; .metadata.uid != $old.uid))
    and all(($desired[0] + [$barrier[] | {name:"graphql",mode:"backup",replicas:.spec.replicas}])[]; . as $want |
      [($submitted + $barrier)[] | select(.metadata.name == $want.name)] as $sent |
      [$deployments[0].items[] | select(.metadata.name == $want.name)] as $current |
      [$pods[0].items[] |
        select(owned(.; $sent[0]) or .metadata.labels["app.kubernetes.io/name"] == $want.name)] as $users |
      ($sent | length) == 1 and ($current | length) == 1
      and $current[0].metadata.uid == $sent[0].metadata.uid
      and $current[0].spec == $sent[0].spec
      and ($current[0].status.observedGeneration // 0) >= $current[0].metadata.generation
      and ($current[0].status.replicas // 0) == $want.replicas
      and ($current[0].status.readyReplicas // 0) == $want.replicas
      and (if $want.replicas > 0 then
        ($current[0].status.updatedReplicas // 0) == $want.replicas
        and ($current[0].status.availableReplicas // 0) == $want.replicas
        and (all($current[0].status.conditions[]?;
          .type != "Progressing" or .reason != "ProgressDeadlineExceeded"))
        else true end)
      and ($users | length) == $want.replicas
      and all($users[]; replacement(.; $sent[0]; $want)))
  ' > /dev/null || return 1
  [[ -f $backup_transition_dir/pvcs.jsonl ]] || return 0
  jq -en --slurpfile desired "$backup_transition_dir/desired.json" \
    --slurpfile submitted "$backup_transition_dir/submitted.jsonl" \
    --slurpfile pvcs "$backup_transition_dir/pvcs.jsonl" \
    --slurpfile pods "$backup_transition_dir/current-pods.json" \
    --slurpfile replicasets "$backup_transition_dir/current-replicasets.json" '
    all($pvcs[]; . as $pvc |
      [$desired[0][] | select(.name == $pvc.name and .mode == "backup")] as $want |
      [$submitted[] | select(.metadata.name == $pvc.name)] as $deployment |
      [$pods[0].items[] |
        select(any(.spec.volumes[]?; .persistentVolumeClaim.claimName == $pvc.pvc))] as $users |
      ($want | length) == 1 and ($deployment | length) == 1
      and ($users | length) == $want[0].replicas
      and all($users[]; . as $pod |
        [.metadata.ownerReferences[]? | select(.controller == true and .kind == "ReplicaSet")] as $owner |
        ($owner | length) == 1 and
        any($replicasets[0].items[]; .metadata.uid == $owner[0].uid
          and .metadata.name == $owner[0].name
          and any(.metadata.ownerReferences[]?; .controller == true and .kind == "Deployment"
            and .uid == $deployment[0].metadata.uid and .name == $pvc.name))
        and $pod.metadata.labels["app.kubernetes.io/name"] == $pvc.name))
  ' > /dev/null
}

backup_transition_wait() {
  local result
  while :; do
    backup_transition_watch_ok || return 1
    if backup_transition_evidence; then
      break
    else
      result=$?
    fi
    if ((result == 2)); then
      printf 'production: original Pod shutdown was unclean or its terminal status incomplete; transition is prohibited\n' >&2
      return 1
    fi
    if ((SECONDS >= backup_transition_deadline)) || [[ -z $pod_watch_pid ]]; then
      printf 'production: clean original Pod termination evidence is missing or unsuccessful; transition is prohibited\n' >&2
      return 1
    fi
    sleep 1
  done
  while :; do
    backup_transition_watch_ok || return 1
    if backup_transition_check; then
      backup_transition_watch_ok || return 1
      if ((SECONDS > backup_transition_deadline)); then
        printf 'production: final transition verification exceeded its deadline\n' >&2
        return 1
      fi
      return 0
    else
      result=$?
    fi
    if ((result == 2)); then
      printf 'production: cannot inspect final transition state; transition is prohibited\n' >&2
      return 1
    fi
    if ((SECONDS >= backup_transition_deadline)); then
      printf 'production: workload or PVC users did not converge to the submitted state; transition is prohibited\n' >&2
      return 1
    fi
    sleep 1
  done
}

backup_transition_run() {
  local desired=$1 pvcs=${2:-} anchor=${3:-} selective_stop=${4:-false} result=0
  if backup_transition_begin "$desired" "$anchor"; then
    if [[ -n $pvcs ]]; then
      cp "$pvcs" "$backup_transition_dir/pvcs.jsonl" || result=1
    fi
    if ((result == 0)); then
      backup_transition_submit "$selective_stop" && backup_transition_wait || result=$?
    fi
  else
    result=$?
  fi
  # In a live transition test with no original Pods, an injected watch-start
  # delay allowed cancellation before real Pod events were consumed. No unsafe
  # outcome was reproduced; partial events still do not prove watch catch-up.
  if ! backup_transition_cleanup; then
    ((result != 0)) || result=1
  fi
  if ((result == 0)); then
    backup_transition_watch_ok && backup_transition_evidence || result=1
  fi
  return "$result"
}

backup_stop() {
  local names=$1 selective_stop=${2:-false} desired
  desired="$work/stop-desired-$((${backup_transition_sequence:-0} + 1)).json"
  jq -cn --argjson names "$names" '$names | map({name:.,replicas:0})' > "$desired" || return 1
  if [[ $names == '[]' ]]; then
    return 0
  fi
  backup_transition_run "$desired" "" "" "$selective_stop"
}

backup_scale_zero() {
  backup_stop "$(< "$work/maintenance-workloads.json")" "${1:-false}" || return 1
  backup_wait_selected_pvcs_unmounted || return 1
}

backup_mode_containers() {
  jq -er --arg name "$1" '
    [.items[] | select(.metadata.name == $name) | .spec.template.spec |
      [$name] + [.initContainers[]? | select(.name == "storage-version" or .name == "storage-version-gate") | .name]
      + [.containers[]? | select(.name == "storage-version") | .name] | unique]
    | if length == 1 then .[0][] else empty end' "$2"
}

backup_set_backend_mode() {
  local name=$1 mode=$2 deployments=$3 containers container
  containers=$(backup_mode_containers "$name" "$deployments") || return 1
  while IFS= read -r container; do
    kube set env "deployment/$name" "MODE=$mode" "--containers=$container" > /dev/null || return 1
  done <<< "$containers"
}

backup_require_active_participants() {
  local workloads=$1 participants=$2 invalid
  invalid=$(jq -nr --slurpfile workloads "$workloads" --slurpfile participants "$participants" '
    [$participants[].name as $name |
      [$workloads[0][] | select(.name == $name)] as $found |
      select(($found | length) != 1 or
        ($found[0].replicas | type != "number" or floor != . or . <= 0)) |
      $name] | unique | join(", ")
  ') || return 1
  if [[ -n $invalid ]]; then
    printf 'production: backup participants must have positive saved replicas; refusing to start: %s\n' "$invalid" >&2
    return 1
  fi
}

backup_start_modes() {
  local startup_mode
  startup_mode=$(cat "$work/startup-mode") || return 1
  [[ $startup_mode == legacy || $startup_mode == grouped ]] || return 1
  jq -rse 'map(.name) | select(length > 0 and length == (unique | length) and
    all(.[]; type == "string" and test("^[a-z][a-z0-9-]*$"))) | .[]' \
    "$work/backup-pvcs.jsonl" > "$work/backup-mode-workloads" || return 1
  backup_require_active_participants "$work/prior-workloads.json" "$work/backup-pvcs.jsonl" || return 1
  if [[ $startup_mode == grouped ]]; then
    jq -e --rawfile names "$work/backup-mode-workloads" '
      . as $inventory |
      ($names | split("\n") | map(select(length > 0))) as $names |
      all($names[]; . as $name | any($inventory[]; .name == $name))' \
      "$work/startup-inventory.json" > /dev/null || return 1
  fi
  jq -cn --slurpfile maintenance "$work/maintenance-workloads.json" \
    --slurpfile participants "$work/backup-pvcs.jsonl" \
    --slurpfile prior "$work/prior-workloads.json" '
    ($maintenance[0] + [$participants[].name] | unique) |
    map(. as $name |
      if any($participants[]; .name == $name) then
        {name:$name,mode:"backup",replicas:($prior[0][] | select(.name == $name) | .replicas)}
      else {name:$name,replicas:0} end)
  ' > "$work/backup-desired.json" || return 1
  backup_transition_run "$work/backup-desired.json" "$work/backup-pvcs.jsonl" \
    "$work/backup-transition-anchor.json"
}

backup_copy_pvc() {
  local name=$1 pvc=$2 role=$3 pod=$4 archive size sha files storage existing_bytes state_bytes
  storage=$(jq -ce --arg name "$name" 'select(.name == $name) | .storage' \
    "$work/backup-pvcs.jsonl") || return 1
  archive="$snapshot/$name.tar"
  existing_bytes=$(find "$snapshot" -maxdepth 1 -type f -name '*.tar' -printf '%s\n' \
    | awk '{sum += $1} END {printf "%.0f", sum}') || return 1
  state_bytes=0
  [[ ! -f $snapshot/backup-state.json ]] \
    || state_bytes=$(stat -c '%s' "$snapshot/backup-state.json") || return 1
  if [[ -n ${RECIPE_DB_BACKUP_MAX_SNAPSHOT_BYTES:-} ]] \
    && ((existing_bytes + state_bytes + 67108864 >= RECIPE_DB_BACKUP_MAX_SNAPSHOT_BYTES)); then
    printf 'production: snapshot exceeds configured staging limit\n' >&2
    return 1
  fi
  kube exec "$pod" -- tar -C "/data/$name" -cf - . \
    | python3 "$root/.scripts/write-backup-archive.py" "$archive" \
      "$((existing_bytes + state_bytes))" "${RECIPE_DB_BACKUP_MAX_SNAPSHOT_BYTES:-}" || return 1
  [[ -s $archive ]] || return 1
  if $require_storage_versions; then
    python3 "$root/.scripts/validate-backup-snapshot.py" \
      --require-storage-version --include-directories "$archive" > "$work/$name-files.json" || return 1
  else
    python3 "$root/.scripts/validate-backup-snapshot.py" --include-directories "$archive" \
      > "$work/$name-files.json" || return 1
  fi
  size=$(stat -c '%s' "$archive") || return 1
  sha=$(sha256sum "$archive") || return 1
  sha=${sha%% *}
  files=$(jq '.files | length' "$work/$name-files.json")
  jq -cn --arg name "$name" --arg role "$role" --arg pvc "$pvc" \
    --arg archive "$name.tar" --arg sha256 "$sha" --argjson sizeBytes "$size" \
    --argjson fileCount "$files" --argjson storage "$storage" \
    --slurpfile files "$work/$name-files.json" \
    '{service:$name,role:$role,pvc:$pvc,archive:$archive,sha256:$sha256,
      sizeBytes:$sizeBytes,fileCount:$fileCount,files:$files[0].files,
      directories:$files[0].directories,directoryMetadata:$files[0].directoryMetadata,
      storage:$storage}'
}

backup_check_capacity() {
  local destination=$1 requested free_kib
  requested=$(jq -er --slurpfile pvcs "$work/backup-pvcs.jsonl" '
    [.volumes as $volumes | $pvcs[] |
      ($volumes[.name] | capture("^(?<n>[0-9]+)(?<unit>Mi|Gi)$")) |
      (.n | tonumber) * (if .unit == "Gi" then 1048576 else 1024 end)] | add
  ' "$work/config.json") || production_fail "cannot calculate selected PVC capacity"
  free_kib=$(df -Pk "$destination" | awk 'NR == 2 {print $4}') \
    || production_fail "cannot inspect snapshot filesystem capacity"
  [[ $free_kib =~ ^[0-9]+$ && $free_kib -ge $((requested + 65536)) ]] \
    || production_fail "snapshot filesystem needs selected PVC capacity plus 64 MiB staging headroom"
}

backup_capture_archives() {
  local pod=$1 entry name role pvc
  local inventory="$work/archive-inventory.jsonl"
  : > "$inventory" || return 1
  while IFS= read -r entry; do
    name=$(jq -r .name <<< "$entry")
    role=$(jq -r .role <<< "$entry")
    pvc=$(jq -r .pvc <<< "$entry")
    cluster_operation_lock_update "copy-$name" || return 1
    backup_copy_pvc "$name" "$pvc" "$role" "$pod" >> "$inventory" || return 1
  done < "$work/backup-pvcs.jsonl"
}

backup_capture() {
  local final_status=${1:-captured} pod="backup-copy-${backup_id##*-}" failed=false
  local helper_command="trap 'exit 0' TERM QUIT; while :; do sleep 1; done"
  jq -n --arg name "$pod" --arg namespace "$namespace" --arg image "$copy_image" \
    --arg id "$backup_id" --arg command "$helper_command" \
    --argjson resources "$(jq -c .resources "$work/config.json")" \
    --slurpfile pvcs "$work/backup-pvcs.jsonl" '
    {apiVersion:"v1",kind:"Pod",metadata:{name:$name,namespace:$namespace,
      labels:{"app.kubernetes.io/part-of":"recipe-db","app.kubernetes.io/name":"backup-copy",
        "recipe-db/backup-id":$id}},
     spec:{restartPolicy:"Never",automountServiceAccountToken:false,
       containers:[{name:"copy",image:$image,command:["sh","-ec",$command],
         resources:$resources,volumeMounts:[$pvcs[] |
           {name:.name,mountPath:("/data/" + .name),readOnly:true}]}],
       volumes:[$pvcs[] | {name:.name,persistentVolumeClaim:{claimName:.pvc,readOnly:true}}]}}
  ' > "$work/copy-pod.json" || return 1
  kube create -f "$work/copy-pod.json" > /dev/null || return 1
  kube wait --for=condition=Ready "pod/$pod" --timeout=60s > /dev/null \
    && backup_capture_archives "$pod" || failed=true
  kube delete pod "$pod" --wait=true --timeout="${timeout}s" > /dev/null || return 1
  backup_wait_pod_gone "$pod" || return 1
  $failed && return 1
  local inventory="$work/archive-inventory.jsonl"
  jq -s '.' "$inventory" > "$work/archive-inventory.json" || return 1
  jq -e '[.[].fileCount] | add <= 100000' "$work/archive-inventory.json" > /dev/null || {
    printf 'production: too many snapshot files\n' >&2
    return 1
  }
  captured_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  jq --arg capturedAt "$captured_at" --arg captureKind "$final_status" \
    '.capturedAt=$capturedAt
      | if $captureKind == "backup-only" then .maintenanceKind="backup-only" else . end' \
    "$snapshot/backup-state.json" > "$snapshot/backup-state.next" \
    && mv "$snapshot/backup-state.next" "$snapshot/backup-state.json" \
    && { [[ $final_status == pending ]] || backup_state_write captured captured; }
}

backup_remove_copy_pods() {
  local pod
  kube get pods -l "recipe-db/backup-id=$backup_id" -o json > "$work/copy-pods.json" \
    || return 1
  while IFS= read -r pod; do
    [[ -n $pod ]] || continue
    kube delete pod "$pod" --wait=true --timeout="${timeout}s" > /dev/null || return 1
    backup_wait_pod_gone "$pod" || return 1
  done < <(jq -r '.items[] | select(.metadata.labels["app.kubernetes.io/name"] == "backup-copy") | .metadata.name' \
    "$work/copy-pods.json")
}

backup_reblock_graphql() {
  if kube set env deployment/graphql MODE=backup --containers=graphql > /dev/null \
    && kube rollout status deployment/graphql --timeout="${timeout}s"; then
    barrier_established=true
    return 0
  fi
  printf 'production: GraphQL backup rollout failed; stopping GraphQL to preserve the client barrier\n' >&2
  if kube scale deployment/graphql --replicas=0 > /dev/null && backup_wait_pods_gone graphql; then
    barrier_established=true
    return 0
  fi
  printf 'production: could not verify the GraphQL client barrier; immediate operator intervention required\n' >&2
  return 1
}

backup_projection_route() {
  local port=$1
  kube patch service graphql-projection --type=merge \
    -p "{\"spec\":{\"ports\":[{\"name\":\"graphql\",\"port\":4000,\"targetPort\":$port,\"protocol\":\"TCP\"}]}}" \
    > /dev/null
}

backup_refresh_projections() {
  local name replicas refresh_replicas startup_mode saved_mode current_mode category
  startup_mode=$(cat "$work/startup-mode") || return 1
  [[ $startup_mode == legacy || $startup_mode == grouped ]] || return 1
  [[ $startup_mode != grouped || -f $work/startup-inventory.json ]] || return 1
  if [[ $startup_mode == grouped ]]; then
    jq -e 'any(.[]; .name == "search" and .group == "projection")
      and any(.[]; .name == "browse" and .group == "gateway")' \
      "$work/startup-inventory.json" > /dev/null || return 1
  fi
  if [[ ${restore_mode:-standalone} == migration-recovery ]]; then
    restore_phase projection-refresh || return 1
  else
    cluster_operation_lock_update projection-refresh || return 1
  fi
  backup_projection_route 4001 || return 1
  if [[ $startup_mode == grouped ]]; then
    jq -r '.[] | select(.group == "projection" or .name == "browse") | .name' \
      "$work/startup-inventory.json" > "$work/projection-workloads" || return 1
    kube get deployments -o json > "$work/projection-deployments.json" || return 1
  else
    printf '%s\n' search browse > "$work/projection-workloads"
  fi
  while IFS= read -r name; do
    replicas=$(jq -er --arg name "$name" '.[] | select(.name == $name) | .replicas' \
      "$work/prior-workloads.json") || {
      printf 'production: required disposable projection workload is missing: %s\n' "$name" >&2
      return 1
    }
    refresh_replicas=$replicas
    if [[ $name == search || $name == browse ]] && ((refresh_replicas == 0)); then
      refresh_replicas=1
    fi
    if [[ $startup_mode == legacy ]]; then
      saved_mode=production
      if [[ $name == browse ]]; then
        saved_mode=$(jq -er --arg name "$name" '.[] | select(.name == $name) | .mode // "production"' \
          "$work/prior-workloads.json") || return 1
      fi
      kube set env "deployment/$name" "MODE=$saved_mode" "--containers=$name" > /dev/null || return 1
    else
      category=$(jq -er --arg name "$name" 'select(.name == $name) | .category' \
        "$work/projects.jsonl") || return 1
      case "$category" in
        frontend)
          saved_mode=$(jq -er --arg name "$name" '.[] | select(.name == $name) | .mode // "production"' \
            "$work/prior-workloads.json") || return 1
          current_mode=$(jq -er --arg name "$name" '
            [.items[] | select(.metadata.name == $name) | .spec.template.spec.containers[] |
              select(.name == $name) | [.env[]? | select(.name == "MODE") | .value]] |
            if length != 1 then error("missing frontend container")
            elif .[0] == [] then "production"
            elif (.[0] | length) == 1 and (.[0][0] | type) == "string" then .[0][0]
            else error("invalid frontend mode") end
          ' "$work/projection-deployments.json") || return 1
          if [[ $current_mode != "$saved_mode" ]]; then
            kube set env "deployment/$name" "MODE=$saved_mode" "--containers=$name" > /dev/null || return 1
          fi
          ;;
        api | backend)
          backup_set_backend_mode "$name" production "$work/projection-deployments.json" || return 1
          ;;
        *) return 1 ;;
      esac
    fi
    if [[ $name == search || $name == browse ]]; then
      kube rollout restart "deployment/$name" > /dev/null || return 1
    fi
    kube scale "deployment/$name" "--replicas=$refresh_replicas" > /dev/null || return 1
    if [[ $startup_mode == legacy ]]; then
      kube rollout status "deployment/$name" --timeout="${timeout}s" || return 1
      if ((replicas == 0)); then
        backup_stop "$(jq -cn --arg name "$name" '[$name]')" || return 1
      fi
    fi
  done < "$work/projection-workloads"
  if [[ $startup_mode == grouped ]]; then
    while IFS= read -r name; do
      replicas=$(jq -er --arg name "$name" '.[] | select(.name == $name) | .replicas' \
        "$work/prior-workloads.json") || return 1
      if ((replicas > 0)) || [[ $name == search || $name == browse ]]; then
        kube rollout status "deployment/$name" --timeout="${timeout}s" || return 1
      fi
      if ((replicas == 0)) && [[ $name == search || $name == browse ]]; then
        backup_stop "$(jq -cn --arg name "$name" '[$name]')" || return 1
      elif ((replicas == 0)); then
        backup_wait_pods_gone "$name" || return 1
      fi
    done < "$work/projection-workloads"
  fi
  if [[ ${restore_mode:-standalone} == migration-recovery ]]; then
    restore_phase projections-ready || return 1
  elif [[ $command != maintenance-restore ]]; then
    backup_state_write recovering projections-ready || return 1
  fi
}

backup_verify_recovered_workloads() {
  local names=$1 graphql_mode=${2:-production} deployments=${3:-} name expected_mode startup_mode category allow_unset
  startup_mode=$(cat "$work/startup-mode") || return 1
  [[ $startup_mode == legacy || $startup_mode == grouped ]] || return 1
  jq -en --slurpfile prior "$work/prior-workloads.json" --argjson names "$names" '
    ($names | type == "array") and
    ($names | length) == ($names | unique | length) and
    all($names[]; . as $name | any($prior[0][]; .name == $name))
  ' > /dev/null || return 1
  if [[ $startup_mode == legacy ]]; then
    jq -e 'type == "array" and all(.[]; type == "string")' \
      "$work/maintenance-workloads.json" > /dev/null || return 1
  fi
  jq -en --slurpfile projects "$work/projects.jsonl" '
    ($projects | length) > 0 and
    all($projects[]; (.name | type == "string" and length > 0) and
      (.category == "frontend" or .category == "api" or .category == "backend")) and
    ([$projects[].name] | unique | length) == ($projects | length)
  ' > /dev/null || return 1
  jq -nr --slurpfile projects "$work/projects.jsonl" --argjson names "$names" '
    ([$projects[] | select(.category == "frontend" or .category == "api" or .category == "backend") | .name]
      + ["graphql"] | unique)[] | select(. as $name | $names | index($name))
  ' > "$work/verify-mode-workloads" || return 1
  if [[ -z $deployments ]]; then
    deployments="$work/recovered-deployments.json"
    kube get deployments -o json > "$deployments" || return 1
  fi
  backup_validate_workload_images "$deployments" "$names" || return 1
  jq -e --slurpfile prior "$work/prior-workloads.json" --argjson names "$names" '
    . as $actual | all($prior[0][] |
      select(.name != "prometheus" and .name != "grafana" and .name != "kube-state-metrics") |
      select(.name as $name | $names | index($name)); . as $wanted |
      [$actual.items[] | select(.metadata.name == $wanted.name)] as $found |
      ($found | length) == 1
      and ($found[0].spec.replicas // 1) == $wanted.replicas
      and ($found[0].status.readyReplicas // 0) == $wanted.replicas
      and $found[0].spec.template.metadata.annotations["recipe-db/release"] == $wanted.release)
  ' "$deployments" > /dev/null || return 1
  while IFS= read -r name; do
    expected_mode=production
    allow_unset=false
    [[ $name != graphql ]] || expected_mode=$graphql_mode
    if [[ $name != graphql ]]; then
      category=$(jq -er --arg name "$name" 'select(.name == $name) | .category' \
        "$work/projects.jsonl") || return 1
      if [[ $category == frontend ]]; then
        expected_mode=$(jq -er --arg name "$name" '.[] | select(.name == $name) | .mode // "production"' \
          "$work/prior-workloads.json") || return 1
        [[ $expected_mode != production ]] || allow_unset=true
      elif [[ $category != api && $category != backend ]]; then
        return 1
      fi
    fi
    jq -e --arg name "$name" --arg expectedMode "$expected_mode" --argjson allowUnset "$allow_unset" '
      any(.items[]; .metadata.name == $name and
        any(.spec.template.spec.containers[];
          .name == $name and
          ([.env[]? | select(.name == "MODE") | .value] as $m |
            $m == [$expectedMode] or ($allowUnset and $m == []))) and
        all(.spec.template.spec.initContainers[]? | select(.name == "storage-version" or .name == "storage-version-gate");
          [.env[]? | select(.name == "MODE") | .value] == ["production"]) and
        all(.spec.template.spec.containers[] | select(.name == "storage-version");
          [.env[]? | select(.name == "MODE") | .value] == ["production"]))
      ' "$deployments" > /dev/null || return 1
  done < "$work/verify-mode-workloads"
}

backup_resume_workloads() {
  local startup_mode
  startup_mode=$(cat "$work/startup-mode") || return 1
  [[ $startup_mode == legacy || $startup_mode == grouped ]] || return 1
  jq -cn --arg startup "$startup_mode" \
    --slurpfile maintenance "$work/maintenance-workloads.json" \
    --slurpfile prior "$work/prior-workloads.json" \
    --slurpfile projects "$work/projects.jsonl" \
    --slurpfile inventory "$work/startup-inventory.json" '
    if ($maintenance[0] | type) != "array" then error("invalid maintenance inventory") else . end |
    [$maintenance[0][] | select(. != "search" and . != "browse") |
      . as $name |
      if $startup == "grouped" and
        (any($inventory[0][]; .name == $name and
          (.group == "foundation" or .group == "backend" or .group == "gateway")) | not)
      then empty else
        [$prior[0][] | select(.name == $name)] as $saved |
        [$projects[] | select(.name == $name)] as $project |
        if ($saved | length) != 1 or ($project | length) != 1 then error("invalid recovery inventory")
        elif (["frontend","api","backend"] | index($project[0].category)) == null then
          error("invalid recovery category")
        elif $saved[0].replicas == 0 then {name:$name,replicas:0}
        elif $project[0].category == "frontend" then
          {name:$name,replicas:$saved[0].replicas,mode:($saved[0].mode // "production"),storageMode:"production"}
        elif $project[0].category == "api" or $project[0].category == "backend" then
          {name:$name,replicas:$saved[0].replicas,mode:"production"}
        else error("invalid recovery category") end
      end]
  ' > "$work/resume-desired.json" || return 1
  if jq -e 'length == 0' "$work/resume-desired.json" > /dev/null; then
    return 0
  fi
  backup_transition_run "$work/resume-desired.json"
}

backup_revalidate_recovery_inventory() {
  local release
  release=$(jq -er .source.artifact "$snapshot/backup-state.json") || return 1
  kube rollout status deployment/graphql --timeout="${timeout}s" || return 1
  kube get deployments -o json > "$work/preopen-deployments.json" || return 1
  backup_validate_workload_images "$work/preopen-deployments.json" || return 1
  backup_validate_startup_inventory "$work/preopen-deployments.json" "$release"
}

backup_restore_production() {
  local name replicas failed=false
  cluster_operation_lock_update recovering || return 1
  if ! $barrier_established; then
    if $barrier_touched; then
      replicas=$(jq -er '.[] | select(.name == "graphql") | .replicas' \
        "$work/prior-workloads.json") || return 1
      if ! backup_reblock_graphql \
        || ! kube scale deployment/graphql "--replicas=$replicas" > /dev/null \
        || ! backup_revalidate_recovery_inventory \
        || ! backup_verify_recovered_workloads "$(jq -c '[.[] | .name]' "$work/prior-workloads.json")" \
          backup "$work/preopen-deployments.json"; then
        backup_reblock_graphql || true
        return 1
      fi
      if ! $failed; then
        kube set env deployment/graphql MODE=production --containers=graphql > /dev/null || failed=true
        kube scale deployment/graphql "--replicas=$replicas" > /dev/null || failed=true
        kube rollout status deployment/graphql --timeout="${timeout}s" || failed=true
        if ! $failed; then
          kube get deployment graphql -o json > "$work/recovered-graphql.json" || failed=true
        fi
        if ! $failed; then
          jq -e --argjson replicas "$replicas" '
            (.spec.replicas // 1) == $replicas
            and (.status.readyReplicas // 0) == $replicas
            and any(.spec.template.spec.containers[]; .name == "graphql" and
              any(.env[]?; .name == "MODE" and .value == "production"))
          ' "$work/recovered-graphql.json" > /dev/null || failed=true
        fi
      fi
      if $failed; then
        backup_reblock_graphql || true
        return 1
      fi
    fi
    backup_state_write recovered recovered || return 1
    return 0
  fi
  kube get deployments -o json > "$work/recovery-startup-deployments.json" || return 1
  backup_validate_startup_inventory "$work/recovery-startup-deployments.json" \
    "$(jq -er .source.artifact "$snapshot/backup-state.json")" || return 1
  backup_remove_copy_pods || {
    printf 'production: read-only copy Pod could not be removed; data backends remain stopped\n' >&2
    return 1
  }
  backup_remove_cleanup_job || {
    printf 'production: cleanup workers could not be stopped; GraphQL remains blocked\n' >&2
    return 1
  }
  backup_scale_zero true || failed=true
  if ! $failed; then
    kube get deployments -o json > "$work/mode-deployments.json" || failed=true
  fi
  if ! $failed; then
    backup_resume_workloads || failed=true
  fi
  if $failed; then
    printf 'production: backend recovery failed; GraphQL remains blocked in backup mode\n' >&2
    return 1
  fi
  if ! backup_refresh_projections || ! backup_projection_route 4000; then
    printf 'production: projection recovery failed; GraphQL remains blocked in backup mode\n' >&2
    return 1
  fi
  if ! backup_verify_recovered_workloads "$(jq -c '[.[] | .name | select(. != "graphql")]' "$work/prior-workloads.json")"; then
    printf 'production: recovered backend state could not be verified; GraphQL remains blocked\n' >&2
    backup_reblock_graphql || true
    return 1
  fi
  if ! backup_revalidate_recovery_inventory; then
    printf 'production: recovered workload inventory changed; GraphQL remains blocked\n' >&2
    backup_reblock_graphql || true
    return 1
  fi
  if ! backup_verify_recovered_workloads "$(jq -c '[.[] | .name]' "$work/prior-workloads.json")" \
    backup "$work/preopen-deployments.json"; then
    printf 'production: preopen workload state or GraphQL barrier changed; retaining recovery state\n' >&2
    backup_reblock_graphql || true
    return 1
  fi
  # GraphQL is restored last so clients remain blocked until every data backend is safe.
  if ! kube set env deployment/graphql MODE=production --containers=graphql > /dev/null; then
    backup_reblock_graphql || printf 'production: recovery could not reblock GraphQL\n' >&2
    return 1
  fi
  local graphql_replicas
  graphql_replicas=$(jq -er '.[] | select(.name == "graphql") | .replicas' \
    "$work/prior-workloads.json") || return 1
  if ! kube scale deployment/graphql "--replicas=$graphql_replicas" > /dev/null; then
    backup_reblock_graphql || printf 'production: recovery could not reblock GraphQL\n' >&2
    return 1
  fi
  kube rollout status deployment/graphql --timeout="${timeout}s" || {
    backup_reblock_graphql || printf 'production: recovery could not reblock GraphQL\n' >&2
    return 1
  }
  barrier_established=false
  backup_verify_recovered_workloads '["graphql"]' || {
    backup_reblock_graphql || true
    return 1
  }
  backup_state_write recovered recovered || {
    backup_reblock_graphql || true
    return 1
  }
}

backup_restore_maintenance() {
  local name replicas failed=false
  kube get deployments -o json > "$work/recovery-startup-deployments.json" || return 1
  backup_validate_startup_inventory "$work/recovery-startup-deployments.json" \
    "$(jq -er .source.artifact "$snapshot/backup-state.json")" || return 1
  backup_remove_copy_pods || return 1
  backup_remove_cleanup_job || return 1
  backup_scale_zero true || failed=true
  if ! $failed; then
    kube get deployments -o json > "$work/mode-deployments.json" || failed=true
  fi
  if ! $failed; then
    backup_resume_workloads || failed=true
  fi
  if $failed; then
    printf 'production: backend recovery failed; GraphQL remains blocked in backup mode\n' >&2
    return 1
  fi
  if ! backup_refresh_projections || ! backup_projection_route 4000; then
    printf 'production: projection recovery failed; GraphQL remains blocked in backup mode\n' >&2
    return 1
  fi
  if ! backup_revalidate_recovery_inventory; then
    printf 'production: recovered workload inventory changed; GraphQL remains blocked\n' >&2
    backup_reblock_graphql || true
    return 1
  fi
  if ! backup_verify_recovered_workloads "$(jq -c '[.[] | .name]' "$work/prior-workloads.json")" \
    backup "$work/preopen-deployments.json"; then
    printf 'production: preopen workload state or GraphQL barrier changed; retaining recovery state\n' >&2
    backup_reblock_graphql || true
    return 1
  fi
  replicas=$(jq -er '.[] | select(.name == "graphql") | .replicas' \
    "$work/prior-workloads.json") || return 1
  kube set env deployment/graphql MODE=maintenance --containers=graphql > /dev/null || return 1
  kube scale deployment/graphql "--replicas=$replicas" > /dev/null || return 1
  kube rollout status deployment/graphql --timeout="${timeout}s" || return 1
  backup_verify_recovered_workloads "$(jq -c '[.[] | .name]' "$work/prior-workloads.json")" maintenance
}

backup_preflight_replica_support() {
  jq -c 'select(.backupRole == "authoritative-read-only" or .backupRole == "cleanup-participant")' \
    "$work/projects.jsonl" > "$work/preflight-backup-participants.jsonl" || return 1
  kube get deployments -o json > "$work/preflight-backup-deployments.json" || return 1
  jq '[.items[] | select(.metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics") |
    {name:.metadata.name,replicas:(.spec.replicas // 1)}]' \
    "$work/preflight-backup-deployments.json" > "$work/preflight-backup-workloads.json" || return 1
  backup_require_active_participants "$work/preflight-backup-workloads.json" \
    "$work/preflight-backup-participants.jsonl" || return 1
  backup_validate_saved_replica_support "$work/preflight-backup-workloads.json"
}

backup_run() {
  local artifact=$1
  snapshot=$2
  local parent canonical_parent basename
  [[ $snapshot = /* && ! -e $snapshot && ! -L $snapshot ]] \
    || production_fail "snapshot path must be a new absolute directory"
  parent=$(dirname "$snapshot")
  basename=$(basename "$snapshot")
  [[ -d $parent && $basename =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$ ]] \
    || production_fail "snapshot parent must exist and directory name must be a safe DNS-like token"
  canonical_parent=$(realpath -e "$parent") || production_fail "snapshot parent is not accessible"
  [[ $canonical_parent = "$parent" ]] || production_fail "snapshot parent must not traverse symlinks"
  case "$snapshot/" in "$root/.secrets/"*) production_fail "snapshot output must not be inside .secrets" ;; esac
  pull_release "$artifact"
  render
  connect
  backup_preflight_replica_support || return 1
  backup_id="backup-$(date -u +%Y%m%d%H%M%S)-$$"
  lock_holder="$backup_id"
  cluster_operation_lock_acquire "$lock_holder" backup "$artifact"
  locked=true
  if [[ $target = pi ]]; then
    case "$snapshot/" in
      "$storage_data_root/"* | /var/lib/rancher/*) production_fail "snapshot destination must not be inside Pi runtime or production storage" ;;
    esac
    production_storage_preflight
  fi
  storage_class=$(jq -r .storageClass "$work/config.json")
  backup_role_inventory
  backup_capture_workloads "$artifact"
  backup_require_active_participants "$work/prior-workloads.json" "$work/backup-pvcs.jsonl" || return 1
  copy_image=$(jq -r '.infrastructure.maintenance' "$work/config.json")
  backup_check_capacity "$parent"
  mkdir -m 700 -- "$snapshot" || production_fail "could not create private snapshot directory"
  jq -n --arg id "$backup_id" --arg target "$target" --arg cluster "$cluster" \
    --arg context "$context" --arg namespace "$namespace" --arg artifact "$artifact" \
    --arg revision "$revision" --arg startedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --slurpfile workloads "$work/prior-workloads.json" \
    --slurpfile pvcs "$work/backup-pvcs.jsonl" \
    --slurpfile maintenance "$work/maintenance-workloads.json" \
    --arg configSha256 "$(sha256sum "$work/config.json" | cut -d ' ' -f 1)" \
    '{stateVersion:2,backupId:$id,status:"in-progress",phase:"prepared",startedAt:$startedAt,
      source:{target:$target,cluster:$cluster,context:$context,namespace:$namespace,
        artifact:$artifact,revision:$revision},
      configSha256:$configSha256,priorWorkloads:$workloads[0],
      maintenanceWorkloads:$maintenance[0],selectedPVCs:$pvcs}' > "$snapshot/backup-state.json" \
    || production_fail "could not persist recovery state"
  # Never let an EXIT/TERM trap release this Lease mid-transition.
  retain_lock=true
  if ! backup_run_locked "$artifact"; then
    local primary_error="backup capture failed before a complete archive inventory was published"
    if ! backup_restore_production || ! restore_open_public_ingress; then
      retain_lock=true
      backup_state_write recovery-required recovery-required || true
      cluster_operation_lock_update recovery-required || true
      printf 'production: %s; GraphQL barrier and cluster Lease are retained; recovery state: %s/backup-state.json\n' \
        "$primary_error" "$snapshot" >&2
      return 1
    fi
    retain_lock=false
    backup_state_write failed safely-recovered || true
    printf 'production: %s; production workloads were safely restored; no complete snapshot was published\n' \
      "$primary_error" >&2
    return 1
  fi
  if [[ $command = backup-enter ]]; then
    backup_state_write backup-mode maintenance-entered \
      && cluster_operation_lock_update maintenance-entered || return 1
    return 0
  fi
  if ! backup_restore_production || ! restore_open_public_ingress; then
    retain_lock=true
    backup_state_write recovery-required recovery-required || true
    cluster_operation_lock_update recovery-required || true
    printf 'production: snapshot copied but production recovery failed; GraphQL barrier and Lease are retained; recovery state: %s/backup-state.json\n' \
      "$snapshot" >&2
    return 1
  fi
  cluster_operation_lock_release "$lock_holder" || {
    printf 'production: recovery succeeded but the backup Lease could not be released; state is retained\n' >&2
    return 1
  }
  locked=false
  retain_lock=false
  backup_write_manifest || return 1
  rm -f -- "$snapshot/backup-state.json"
  printf 'production: complete PVC snapshot written to %s/manifest.json\n' "$snapshot"
}

maintenance_enter() {
  local artifact=$1 parent canonical_parent basename replicas started_at config_sha256
  snapshot=$2
  [[ $snapshot = /* && ! -e $snapshot && ! -L $snapshot ]] \
    || production_fail "maintenance state path must be a new absolute directory"
  parent=$(dirname "$snapshot")
  basename=$(basename "$snapshot")
  [[ -d $parent && $basename == maintenance ]] \
    || production_fail "maintenance state must use the dedicated maintenance directory"
  canonical_parent=$(realpath -e "$parent") || production_fail "maintenance state parent is not accessible"
  [[ $canonical_parent = "$parent" ]] || production_fail "maintenance state parent must not traverse symlinks"
  pull_release "$artifact"
  render
  connect
  backup_preflight_replica_support || return 1
  backup_id="backup-$(date -u +%Y%m%d%H%M%S)-$$"
  lock_holder=$backup_id
  cluster_operation_lock_acquire "$lock_holder" backup "$artifact"
  locked=true
  if [[ $target = pi ]]; then production_storage_preflight; fi
  application_project_metadata_to_jsonl "$release_root" "$work/projects.jsonl"
  backup_role_inventory
  backup_capture_workloads "$artifact"
  backup_check_capacity "$parent"
  mkdir -m 700 -- "$snapshot" || production_fail "could not create private maintenance state directory"
  started_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  config_sha256=$(sha256sum "$work/config.json")
  config_sha256=${config_sha256%% *}
  jq -n --arg id "$backup_id" --arg target "$target" --arg cluster "$cluster" \
    --arg context "$context" --arg namespace "$namespace" --arg artifact "$artifact" \
    --arg revision "$revision" --arg startedAt "$started_at" \
    --arg configSha256 "$config_sha256" \
    --slurpfile workloads "$work/preflight-backup-workloads.json" \
    --slurpfile projects "$work/projects.jsonl" '
    [$projects[] | select(.name != "graphql" and
      (has("startupGroup") or .category == "api" or .category == "backend"
        or .name == "browse" or .name == "mcp")) | .name] as $maintenance |
    {stateVersion:2,backupId:$id,status:"maintenance-mode",phase:"entry-barrier",
      startedAt:$startedAt,
      source:{target:$target,cluster:$cluster,context:$context,namespace:$namespace,
        artifact:$artifact,revision:$revision},
      configSha256:$configSha256,priorWorkloads:$workloads[0],
      maintenanceWorkloads:$maintenance,selectedPVCs:[]}
  ' > "$snapshot/backup-state.next" \
    || production_fail "could not persist maintenance recovery state"
  mv "$snapshot/backup-state.next" "$snapshot/backup-state.json" \
    || production_fail "could not persist maintenance recovery state"
  retain_lock=true
  cluster_operation_lock_update maintenance-entry-barrier || return 1
  restore_apply_public_ingress_barrier || return 1
  if ! jq --arg startedAt "$started_at" \
    --slurpfile workloads "$work/prior-workloads.json" \
    --slurpfile pvcs "$work/backup-pvcs.jsonl" \
    --slurpfile maintenance "$work/maintenance-workloads.json" '
    .status="maintenance-mode" | .phase="maintenance-entry-transition"
    | .startedAt=$startedAt | .priorWorkloads=$workloads[0]
    | .maintenanceWorkloads=$maintenance[0] | .selectedPVCs=$pvcs
  ' "$snapshot/backup-state.json" > "$snapshot/backup-state.next" \
    || ! mv "$snapshot/backup-state.next" "$snapshot/backup-state.json"; then
    production_fail "could not persist maintenance recovery state"
  fi
  cluster_operation_lock_update maintenance-entering || return 1
  backup_stop '["graphql"]' || return 1
  kube set env deployment/graphql MODE=maintenance --containers=graphql > /dev/null || return 1
  replicas=$(jq -er '.[] | select(.name == "graphql") | .replicas' "$work/prior-workloads.json") || return 1
  kube scale deployment/graphql "--replicas=$replicas" > /dev/null || return 1
  kube rollout status deployment/graphql --timeout="${timeout}s" || return 1
  kube get deployments -o json > "$work/maintenance-entry-deployments.json" || return 1
  backup_validate_workload_images "$work/maintenance-entry-deployments.json" || return 1
  jq -e --arg artifact "$artifact" --argjson prior "$(cat "$work/prior-workloads.json")" '
    . as $actual |
    all($prior[]; . as $wanted |
      any($actual.items[]; .metadata.name == $wanted.name
        and .spec.template.metadata.annotations["recipe-db/release"] == $artifact
        and (.spec.replicas // 0) == $wanted.replicas
        and (.status.readyReplicas // 0) == $wanted.replicas))
    and any($actual.items[]; .metadata.name == "graphql" and
      any(.spec.template.spec.containers[]; .name == "graphql"
        and any(.env[]?; .name == "MODE" and .value == "maintenance")))
  ' "$work/maintenance-entry-deployments.json" > /dev/null \
    || production_fail "read-only maintenance mode is not ready"
  backup_state_write maintenance-mode maintenance-entered || return 1
  cluster_operation_lock_update maintenance-entered || return 1
  restore_open_public_ingress || return 1
  printf 'production: read-only maintenance entered; holder=%s; recovery state=%s/backup-state.json\n' \
    "$backup_id" "$snapshot"
}

backup_write_manifest() {
  jq -n --arg id "$backup_id" --arg target "$target" --arg cluster "$cluster" \
    --arg context "$context" --arg namespace "$namespace" --arg artifact "$artifact" \
    --arg revision "$revision" --arg startedAt "$(jq -r .startedAt "$snapshot/backup-state.json")" \
    --arg capturedAt "$captured_at" \
    --arg completedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --slurpfile inventory "$work/archive-inventory.json" \
    '{format:"recipe-db-pvc-snapshot",formatVersion:1,backupId:$id,
      startedAt:$startedAt,capturedAt:$capturedAt,completedAt:$completedAt,
      source:{target:$target,cluster:$cluster,context:$context,namespace:$namespace,
        artifact:$artifact,revision:$revision},inventory:$inventory[0]}' \
    > "$snapshot/manifest.next" || return 1
  chmod 600 "$snapshot/manifest.next" \
    && mv "$snapshot/manifest.next" "$snapshot/manifest.json"
}

backup_validate_legacy_receipt() {
  local receipt=$1 entry name volume
  [[ $receipt = /* && -f $receipt && ! -L $receipt &&
    $(realpath -e "$receipt") = "$receipt" &&
    $(stat -c %u "$receipt") = "$EUID" ]] \
    || production_fail "legacy capture requires an absolute, private, operator-owned identity receipt"
  [[ $((8#$(stat -c %a "$receipt") & 077)) == 0 ]] \
    || production_fail "legacy identity receipt must not be accessible to group or others"
  case "$receipt" in "$snapshot"/*) production_fail "legacy identity receipt must be outside the snapshot" ;; esac
  cp -- "$receipt" "$work/legacy-receipt.json"
  kube get namespace kube-system -o json > "$work/legacy-system.json"
  kube get namespace "$namespace" -o json > "$work/legacy-namespace.json"
  jq -e --slurpfile state "$snapshot/backup-state.json" \
    --slurpfile system "$work/legacy-system.json" \
    --slurpfile application "$work/legacy-namespace.json" '
    . as $receipt | .format == "recipe-db-legacy-storage-identities" and .formatVersion == 1
    and .source == ($state[0].source | {target,cluster,context,namespace})
    and (.recordedAt | fromdateiso8601) < ($state[0].startedAt | fromdateiso8601)
    and (.namespaceUids.system | type == "string" and length > 0)
    and (.namespaceUids.application | type == "string" and length > 0)
    and .namespaceUids.system == $system[0].metadata.uid
    and .namespaceUids.application == $application[0].metadata.uid
    and (.pvcs | type == "array" and length > 0)
    and ([.pvcs[].name] | sort) == ([$state[0].selectedPVCs[].pvc] | sort)
    and ([.pvcs[].name] | unique | length) == (.pvcs | length)
    and all(.pvcs[]; all([.name,.uid,.volumeName,.volumeUid][];
      type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._-]*$")))
  ' "$work/legacy-receipt.json" > /dev/null \
    || production_fail "legacy identity receipt does not match the target or pre-maintenance time"
  while IFS= read -r entry; do
    name=$(jq -r .pvc <<< "$entry")
    volume=$(jq -r .storage.volumeName <<< "$entry")
    kube get pv "$volume" -o json > "$work/legacy-pv.json"
    jq -e --arg name "$name" --arg ns "$namespace" --argjson inventory "$entry" \
      --slurpfile pv "$work/legacy-pv.json" '
      [.pvcs[] | select(.name == $name)] as $saved |
      ($saved | length) == 1
      and $saved[0].uid == $inventory.storage.uid
      and $saved[0].volumeName == $inventory.storage.volumeName
      and $saved[0].volumeUid == $pv[0].metadata.uid
      and $pv[0].metadata.name == $saved[0].volumeName
      and $pv[0].status.phase == "Bound"
      and $pv[0].spec.claimRef.name == $name
      and $pv[0].spec.claimRef.namespace == $ns
      and $pv[0].spec.claimRef.uid == $saved[0].uid
    ' "$work/legacy-receipt.json" > /dev/null \
      || production_fail "legacy PVC or PV identity changed since the pre-maintenance receipt"
  done < "$work/backup-pvcs.jsonl"
}

backup_capture_maintenance() {
  local current release artifact legacy_state=false legacy_receipt=${2:-} readonly_maintenance=false
  snapshot=$1
  [[ $snapshot = /* && -d $snapshot && $(realpath -e "$snapshot") = "$snapshot" &&
  -f $snapshot/backup-state.json && ! -L $snapshot/backup-state.json ]] \
    || production_fail "backup-capture requires the original absolute maintenance state directory"
  release=$(jq -er .source.artifact "$snapshot/backup-state.json") \
    || production_fail "maintenance recovery state has no immutable release"
  artifact=$release
  pull_release "$release"
  [[ $revision = "$(jq -r .source.revision "$snapshot/backup-state.json")" ]] \
    || production_fail "maintenance release revision changed"
  render
  backup_load_state "$snapshot"
  copy_image=$(jq -r '.infrastructure.maintenance' "$work/config.json")
  if [[ $release_sources_from_git == true &&
    $revision == a7e14347b604a35875ed0716c645d7b2436b6aac ]] \
    && jq -e 'has("stateVersion") | not' "$snapshot/backup-state.json" > /dev/null; then
    legacy_state=true
  fi
  jq -e --argjson legacy "$legacy_state" '
    (.stateVersion == 2 or ($legacy and (has("stateVersion") | not)))
    and ((.status == "backup-mode" and .phase == "maintenance-entered")
      or (.status == "maintenance-mode" and .phase == "maintenance-entered"))' \
    "$snapshot/backup-state.json" > /dev/null \
    || production_fail "maintenance state is not ready for its first capture"
  backup_require_active_participants "$work/prior-workloads.json" "$work/backup-pvcs.jsonl" || return 1
  backup_validate_saved_replica_support || return 1
  [[ $(jq -r '.status' "$snapshot/backup-state.json") != maintenance-mode ]] \
    || readonly_maintenance=true
  if $legacy_state; then
    [[ -n $legacy_receipt ]] || production_fail "legacy capture requires a pre-maintenance identity receipt"
  else
    [[ -z $legacy_receipt ]] || production_fail "identity receipts are only supported for the exact legacy maintenance state"
  fi
  [[ ! -e $snapshot/manifest.json && ! -L $snapshot/manifest.json ]] \
    || production_fail "maintenance snapshot was already captured"
  connect
  backup_validate_saved_frontend_modes || return 1
  current=$(cluster_operation_lock_status) || production_fail "cannot inspect maintenance Lease"
  jq -e --arg holder "$backup_id" --arg release "$release" '
    .spec.holderIdentity == $holder
    and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and .metadata.annotations["recipe-db/operation"] == "backup"
    and .metadata.annotations["recipe-db/release"] == $release
  ' <<< "$current" > /dev/null || production_fail "maintenance Lease does not match saved state"
  cluster_operation_lock_holder=$backup_id
  lock_holder=$backup_id
  locked=true
  retain_lock=true
  if [[ $target = pi ]]; then production_storage_preflight; fi
  kube get deployments -o json > "$work/maintenance-current-workloads.json" || return 1
  backup_validate_workload_images "$work/maintenance-current-workloads.json" || return 1
  backup_validate_startup_inventory "$work/maintenance-current-workloads.json" "$release" || return 1
  jq -e --argjson prior "$(cat "$work/prior-workloads.json")" \
    --argjson readonly "$readonly_maintenance" '
    . as $actual |
    all($prior[]; . as $wanted |
      any($actual.items[]; .metadata.name == $wanted.name and
        .spec.template.metadata.annotations["recipe-db/release"] == $wanted.release
        and (if $readonly then
          (.spec.replicas // 0) == $wanted.replicas
          and (.status.readyReplicas // 0) == $wanted.replicas
        else true end)))
    and (if $readonly then
      any($actual.items[]; .metadata.name == "graphql"
        and any(.spec.template.spec.containers[]; .name == "graphql"
          and any(.env[]?; .name == "MODE" and .value == "maintenance")))
      else true end)
  ' "$work/maintenance-current-workloads.json" > /dev/null || {
    printf 'production: maintenance workloads changed releases; retain the barrier and investigate\n' >&2
    return 1
  }
  if $legacy_state; then
    storage_class=$(jq -r .storageClass "$work/config.json")
    backup_role_inventory
    jq -s 'map(del(.storage)) | sort_by(.name)' "$work/backup-pvcs.jsonl" \
      > "$work/legacy-inventory.json"
    jq -e --slurpfile inventory "$work/legacy-inventory.json" '
      (.selectedPVCs | sort_by(.name)) == $inventory[0]
    ' "$snapshot/backup-state.json" > /dev/null \
      || production_fail "legacy maintenance PVC inventory does not match the immutable release"
    backup_validate_legacy_receipt "$legacy_receipt"
    jq --slurpfile pvcs "$work/backup-pvcs.jsonl" \
      '.stateVersion=2 | .selectedPVCs=$pvcs' "$snapshot/backup-state.json" \
      > "$snapshot/backup-state.next" \
      && mv "$snapshot/backup-state.next" "$snapshot/backup-state.json" || return 1
  fi
  barrier_touched=true
  cp "$work/maintenance-current-workloads.json" "$work/backup-transition-anchor.json" || return 1
  backup_establish_barrier || return 1
  if $readonly_maintenance; then
    cluster_operation_lock_update backend-transition || return 1
    backup_start_modes || return 1
    backup_state_write backup-mode backend-backup-mode || return 1
    backup_cleanup_job || return 1
    backup_state_write cleanup-complete cleanup-complete || return 1
  fi
  backup_scale_zero || return 1
  backup_state_write backup-mode writers-stopped || return 1
  if $readonly_maintenance; then
    backup_capture pending || return 1
  else
    backup_capture backup-only || return 1
  fi
  backup_write_manifest || return 1
  if $readonly_maintenance; then
    backup_state_write backup-mode upload-pending || return 1
    cluster_operation_lock_update upload-pending || return 1
  else
    cluster_operation_lock_update captured || return 1
  fi
  printf 'production: maintenance snapshot captured at %s/manifest.json; holder=%s\n' \
    "$snapshot" "$backup_id"
}

maintenance_restore() {
  local release current status_file
  backup_load_state "$1"
  jq -e '.stateVersion == 2 and .status == "backup-mode"
    and (.phase == "upload-pending" or .phase == "restoration-pending")' \
    "$snapshot/backup-state.json" > /dev/null \
    || production_fail "maintenance restoration requires a pending verified snapshot"
  status_file="$(dirname "$snapshot")/status.json"
  [[ -f $status_file && ! -L $status_file ]] \
    || production_fail "maintenance restoration requires verified upload status"
  jq -e --arg id "$backup_id" '.backupId == $id
    and (.status == "verified-upload" or .status == "verified-unchanged")' \
    "$status_file" > /dev/null \
    || production_fail "maintenance upload verification does not match the retained backup"
  release=$(jq -er .source.artifact "$snapshot/backup-state.json")
  pull_release "$release"
  [[ $revision = "$(jq -r .source.revision "$snapshot/backup-state.json")" ]] \
    || production_fail "maintenance release revision changed"
  render
  backup_validate_saved_replica_support || return 1
  connect
  backup_validate_saved_frontend_modes || return 1
  current=$(cluster_operation_lock_status) || production_fail "cannot inspect maintenance Lease"
  jq -e --arg holder "$backup_id" --arg release "$release" '
    .spec.holderIdentity == $holder
    and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and .metadata.annotations["recipe-db/operation"] == "backup"
    and .metadata.annotations["recipe-db/release"] == $release
  ' <<< "$current" > /dev/null || production_fail "maintenance Lease does not match saved state"
  cluster_operation_lock_holder=$backup_id
  lock_holder=$backup_id
  locked=true
  retain_lock=true
  if [[ $target = pi ]]; then production_storage_preflight; fi
  kube get deployments -o json > "$work/maintenance-restore-workloads.json" || return 1
  backup_validate_workload_images "$work/maintenance-restore-workloads.json" || return 1
  backup_validate_startup_inventory "$work/maintenance-restore-workloads.json" "$release" || return 1
  jq -e --slurpfile prior "$work/prior-workloads.json" '
    . as $actual | all($prior[0][]; . as $wanted |
      any($actual.items[]; .metadata.name == $wanted.name and
        .spec.template.metadata.annotations["recipe-db/release"] == $wanted.release))
  ' "$work/maintenance-restore-workloads.json" > /dev/null \
    || production_fail "maintenance workloads changed releases; retain the barrier and investigate"
  backup_state_write backup-mode restoration-pending || return 1
  cluster_operation_lock_update restoration-pending || return 1
  barrier_touched=true
  if ! backup_establish_barrier || ! backup_restore_maintenance; then
    backup_reblock_graphql || true
    printf 'production: read-only maintenance restoration failed; retry the retained operation\n' >&2
    return 1
  fi
  restore_open_public_ingress || return 1
  cluster_operation_lock_update captured || return 1
  backup_state_write captured captured || return 1
  printf 'production: verified maintenance snapshot restored read-only service; holder=%s\n' "$backup_id"
}

restore_backup_verify_pending_reads() {
  local config_file=$1 expected_lease_phase=$2 status_file=$3 verifier_rc
  restore_state=$work/restore-backup-state
  mkdir -p "$restore_state" || return 1
  jq -er '.data["restore-state.json"]' "$work/restore-backup-configmap.json" \
    > "$restore_state/restore-state.json" || return 1
  restore_stop_forwards
  if [[ ${release_sources_from_git:-false} == true ]]; then
    bash "$root/.scripts/production-k3d.sh" --release-sources-from-git \
      restore-status "$config_file" "$restore_state" > "$status_file" \
      || return 1
  else
    bash "$root/.scripts/production-k3d.sh" \
      restore-status "$config_file" "$restore_state" > "$status_file" \
      || return 1
  fi
  jq -e --arg id "$restore_backup_restore_id" --arg phase "$expected_lease_phase" '
    .savedProgress.backupId == $id
    and .savedProgress.status == "awaiting-signoff"
    and .savedProgress.phase == "pending-signoff"
    and .savedProgress.import.status == "complete"
    and (.savedProgress.readChecks.status == "passed"
      or .savedProgress.readChecks.status == "unavailable")
    and .lease.ownedByRestore
    and .lease.phase == $phase
    and .observed.graphql.mode == "maintenance"
    and .observed.graphql.maintenanceQuery == true
    and .observed.publicRoutes.normalRoutesObserved
    and .savedStateMatchesCluster
    and (.writesMayHaveOpened | not)
  ' "$status_file" > /dev/null || return 1
  if restore_verify_reads; then
    return 0
  else
    verifier_rc=$?
  fi
  ((verifier_rc == 2)) && [[ $(jq -r '.savedProgress.readChecks.status' "$status_file") == unavailable ]]
}

restore_backup_prepare_snapshot() {
  local started_at
  application_project_metadata_to_jsonl "$release_root" "$work/projects.jsonl"
  backup_role_inventory
  backup_capture_workloads "$artifact" true
  backup_require_active_participants "$work/prior-workloads.json" "$work/backup-pvcs.jsonl" \
    || production_fail "restore-owned backup cannot start its saved participants"
  backup_check_capacity "$restore_backup_state_directory"
  [[ ! -e $restore_backup_snapshot && ! -L $restore_backup_snapshot ]] \
    || production_fail "restore-owned capture refuses to recapture an existing or uncertain snapshot"
  mkdir -m 700 "$restore_backup_snapshot" \
    || production_fail "could not create private restore-owned snapshot directory"
  backup_id="backup-$(date -u +%Y%m%d%H%M%S)-$$"
  [[ $backup_id != "$restore_backup_restore_id" ]] \
    || backup_id="$backup_id-1"
  started_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  jq -n --arg id "$backup_id" --arg target "$target" --arg cluster "$cluster" \
    --arg context "$context" --arg namespace "$namespace" --arg artifact "$artifact" \
    --arg revision "$revision" --arg startedAt "$started_at" \
    --arg restoreBackupId "$restore_backup_restore_id" \
    --arg restoreHolder "$restore_backup_holder" --arg restoreLeaseUid "$restore_backup_lease_uid" \
    --slurpfile workloads "$work/prior-workloads.json" \
    --slurpfile pvcs "$work/backup-pvcs.jsonl" \
    --slurpfile maintenance "$work/maintenance-workloads.json" \
    --arg configSha256 "$(sha256sum "$work/config.json" | cut -d ' ' -f 1)" \
    '{stateVersion:2,backupId:$id,status:"in-progress",phase:"prepared",startedAt:$startedAt,
      source:{target:$target,cluster:$cluster,context:$context,namespace:$namespace,
        artifact:$artifact,revision:$revision},
      restoreOperation:{backupId:$restoreBackupId,holder:$restoreHolder,leaseUid:$restoreLeaseUid},
      configSha256:$configSha256,priorWorkloads:$workloads[0],
      maintenanceWorkloads:$maintenance[0],selectedPVCs:$pvcs}' \
    > "$restore_backup_snapshot/backup-state.json" \
    || production_fail "could not persist restore-owned capture progress"
  snapshot=$restore_backup_snapshot
  restore_backup_started=true
  restore_backup_progress in-progress capture "$backup_id"
}

restore_backup_publish_snapshot() {
  local config_file=$1
  RECIPE_DB_RESTORE_CAPTURE_ACTIVE=1 python3 "$root/provisioning/files/backup-upload.py" \
    restore-publish --config "$config_file" --snapshot "$snapshot" \
    > "$work/restore-backup-publish.log" 2>&1
}

restore_backup_verify_upload() {
  local state_directory=$1
  jq -e --arg id "$backup_id" '.format == "recipe-db-backup-status"
    and .status == "verified-upload" and .backupId == $id' \
    "$state_directory/status.json" > /dev/null \
    || production_fail "restore-owned backup lacks verified remote readback for its exact backup ID"
  jq -e --arg id "$backup_id" --arg target "$target" --arg cluster "$cluster" \
    --arg context "$context" --arg namespace "$namespace" \
    --arg artifact "$restore_backup_artifact" \
    --arg revision "$restore_backup_revision" '
    .backupId == $id and .source.target == "pi"
    and .source.target == $target and .source.cluster == $cluster
    and .source.context == $context and .source.namespace == $namespace
    and .source.artifact == $artifact and .source.revision == $revision
  ' "$snapshot/manifest.json" > /dev/null \
    || production_fail "verified upload does not identify this Pi backup and restored release"
}

restore_backup_record_completion() {
  local state_directory=$1
  if ! jq --arg artifact "$restore_backup_artifact" --arg revision "$restore_backup_revision" \
    --arg uploadStatus verified-upload --arg verifiedAt "$(jq -er .lastCheck \
      "$state_directory/status.json")" \
    '.artifact=$artifact | .revision=$revision | .uploadStatus=$uploadStatus
      | .verifiedUploadAt=$verifiedAt' \
    "$restore_backup_state_path" > "$restore_backup_state_path.next"; then
    production_fail "could not persist verified Pi backup evidence"
  fi
  mv "$restore_backup_state_path.next" "$restore_backup_state_path" \
    || production_fail "could not persist verified Pi backup evidence"
  restore_backup_progress complete maintenance "$backup_id" \
    || production_fail "could not persist restore-owned capture completion evidence"
}

backup_load_state() {
  snapshot=$1
  [[ $snapshot = /* && -d $snapshot && $(realpath -e "$snapshot") = "$snapshot" &&
  -f $snapshot/backup-state.json && ! -L $snapshot/backup-state.json ]] \
    || production_fail "recovery requires the original absolute, non-symlink state directory"
  jq -e --arg target "$target" --arg cluster "$cluster" --arg context "$context" \
    --arg namespace "$namespace" --arg config "$(sha256sum "$work/config.json" | cut -d ' ' -f 1)" '
    .source.target == $target and .source.cluster == $cluster and .source.context == $context
    and .source.namespace == $namespace and .configSha256 == $config
    and (.backupId | test("^backup-[0-9]+-[0-9]+$"))
    and (.priorWorkloads | type == "array" and length > 0)
    and all(.priorWorkloads[]; (.name | test("^[a-z][a-z0-9-]+$")) and
      (.replicas | type == "number" and . >= 0 and floor == .))
    and (.maintenanceWorkloads | type == "array" and length > 0)
    and (. as $state | all(.maintenanceWorkloads[]; . as $name |
      any($state.priorWorkloads[]; .name == $name)))
  ' "$snapshot/backup-state.json" > /dev/null \
    || production_fail "recovery state does not match the explicit target and original values"
  backup_id=$(jq -r .backupId "$snapshot/backup-state.json")
  jq -c .priorWorkloads "$snapshot/backup-state.json" > "$work/prior-workloads.json"
  jq -c .maintenanceWorkloads "$snapshot/backup-state.json" > "$work/maintenance-workloads.json"
  jq -c '.selectedPVCs[]' "$snapshot/backup-state.json" > "$work/backup-pvcs.jsonl"
}

backup_abort_maintenance_entry() {
  local release=$1 replicas
  backup_state_write recovery-required maintenance-entry-aborting || return 1
  cluster_operation_lock_update maintenance-entry-aborting || return 1
  kube get deployments -o json > "$work/recovery-workloads.json" || return 1
  backup_validate_workload_images "$work/recovery-workloads.json" || return 1
  jq -e --arg release "$release" --slurpfile prior "$work/prior-workloads.json" '
    .items as $items |
    ([$items[] | select(.metadata.name == "graphql")
      | [.spec.template.spec.containers[] | select(.name == "graphql")
        | .env[]? | select(.name == "MODE") | .value]] | flatten) as $modes |
    ([$items[] | select(.metadata.name != "prometheus" and .metadata.name != "grafana"
      and .metadata.name != "kube-state-metrics")
      | {name:.metadata.name,replicas:(.spec.replicas // 1)}] | sort_by(.name))
      == ($prior[0] | map({name,replicas}) | sort_by(.name))
    and all($prior[0][]; . as $wanted |
      any($items[]; .metadata.name == $wanted.name
        and .spec.template.metadata.annotations["recipe-db/release"] == $release))
    and ($modes == [] or $modes == ["production"] or $modes == ["maintenance"])
  ' "$work/recovery-workloads.json" > /dev/null || {
    printf 'production: maintenance entry changed workloads beyond the recoverable GraphQL transition; retain barrier and investigate\n' >&2
    return 1
  }
  replicas=$(jq -er '.[] | select(.name == "graphql") | .replicas' \
    "$work/prior-workloads.json") || return 1
  restore_apply_public_ingress_barrier || return 1
  kube set env deployment/graphql MODE=production --containers=graphql > /dev/null || return 1
  kube scale deployment/graphql "--replicas=$replicas" > /dev/null || return 1
  kube rollout status deployment/graphql --timeout="${timeout}s" || return 1
  backup_capture_workloads "$release" || return 1
  restore_open_public_ingress || return 1
  backup_state_write recovered maintenance-entry-aborted || return 1
  cluster_operation_lock_update maintenance-entry-aborted || return 1
  if ! cluster_operation_lock_release "$backup_id"; then
    backup_state_write recovery-required maintenance-entry-aborting \
      || printf 'production: could not persist maintenance-entry rollback state\n' >&2
    cluster_operation_lock_update recovery-required \
      || printf 'production: could not retain the maintenance-entry recovery Lease\n' >&2
    return 1
  fi
  retain_lock=false
  locked=false
  printf 'production: interrupted maintenance entry safely rolled back; recovery state retained at %s/backup-state.json\n' \
    "$snapshot"
}

backup_exit() {
  local expected=$2 confirmation=$3 current release entry_recovery=false
  backup_load_state "$1"
  jq -e '((.status == "backup-mode" or .status == "maintenance-mode")
      and .phase == "maintenance-entered")
    or (.status == "captured" and .phase == "captured")
    or (.status == "recovered" and .phase == "maintenance-entry-aborted")
    or ((.status == "maintenance-mode" and
      (.phase == "entry-barrier" or .phase == "maintenance-entry-transition"))
      or (.status == "recovery-required" and
        (.phase == "maintenance-entry-interrupted" or .phase == "maintenance-entry-aborting")))' \
    "$snapshot/backup-state.json" > /dev/null \
    || production_fail "backup-exit only recovers the original release; candidate lifecycle state must not use it"
  [[ $expected = "$backup_id" && $confirmation = "EXIT-$expected" ]] \
    || production_fail "backup-exit requires the exact saved holder and EXIT-<holder> confirmation"
  release=$(jq -er .source.artifact "$snapshot/backup-state.json")
  pull_release "$release"
  [[ $revision = "$(jq -r .source.revision "$snapshot/backup-state.json")" ]] \
    || production_fail "recovery release revision changed"
  render
  backup_validate_saved_replica_support || return 1
  connect
  backup_validate_saved_frontend_modes || return 1
  current=$(cluster_operation_lock_status) || production_fail "cannot inspect recovery Lease"
  jq -e --arg holder "$expected" --arg release "$release" '
    .spec.holderIdentity == $holder and
    .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db" and
    .metadata.annotations["recipe-db/operation"] == "backup" and
    .metadata.annotations["recipe-db/release"] == $release
  ' <<< "$current" > /dev/null || production_fail "recovery Lease does not match this backup"
  cluster_operation_lock_holder=$expected
  lock_holder=$expected
  locked=true
  retain_lock=true
  if jq -e '(.status == "maintenance-mode" and
    (.phase == "entry-barrier" or .phase == "maintenance-entry-transition"))
    or (.status == "recovery-required" and
      (.phase == "maintenance-entry-interrupted" or .phase == "maintenance-entry-aborting"))
    or (.status == "recovered" and .phase == "maintenance-entry-aborted")' \
    "$snapshot/backup-state.json" > /dev/null; then
    entry_recovery=true
  fi
  if $entry_recovery; then
    backup_abort_maintenance_entry "$release"
    return
  fi
  if [[ $target = pi ]]; then production_storage_preflight; fi
  kube get deployments -o json > "$work/recovery-workloads.json" || return 1
  backup_validate_workload_images "$work/recovery-workloads.json" || return 1
  backup_validate_startup_inventory "$work/recovery-workloads.json" "$release" || return 1
  jq -e --slurpfile prior "$work/prior-workloads.json" '
    . as $actual | all($prior[0][]; . as $wanted |
      any($actual.items[]; .metadata.name == $wanted.name and
        .spec.template.metadata.annotations["recipe-db/release"] == $wanted.release))
  ' "$work/recovery-workloads.json" > /dev/null || {
    printf 'production: recovery workloads have changed releases; retain the barrier and investigate\n' >&2
    return 1
  }
  backup_establish_barrier || return 1
  rm -f -- "$snapshot.previous-runtime-secret.json" "$snapshot.previous-runtime-secret.next" || return 1
  if ! backup_restore_production; then
    backup_state_write recovery-required recovery-required \
      || printf 'production: could not persist recovery failure\n' >&2
    printf 'production: backup-exit failed; clients remain blocked and the Lease is retained\n' >&2
    return 1
  fi
  restore_open_public_ingress || return 1
  retain_lock=false
  backup_state_write recovered safely-recovered || return 1
  printf 'production: production restored; recovery state retained at %s/backup-state.json\n' "$snapshot"
}

release_state_write() {
  local status=$1 phase=$2 fields=$3
  jq --arg status "$status" --arg phase "$phase" \
    --arg updatedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson fields "$fields" \
    '. as $current
     | . + ($fields | del(.migrationExecution))
     | if ($fields | has("migrationExecution")) then
         .migrationExecution =
           (if ($fields.migrationExecution | type) == "object"
            then (($current.migrationExecution // {}) + $fields.migrationExecution)
            else $fields.migrationExecution end)
       else . end
     | if ($fields | has("migrationRecovery")) then
         .migrationRecovery =
           (if ($fields.migrationRecovery | type) == "object"
            then (($current.migrationRecovery // {}) + $fields.migrationRecovery)
            else $fields.migrationRecovery end)
       else . end
     | .status=$status | .phase=$phase | .updatedAt=$updatedAt' \
    "$snapshot/backup-state.json" > "$snapshot/backup-state.next" \
    && mv "$snapshot/backup-state.next" "$snapshot/backup-state.json" \
    && release_private_file checkpoint
}

release_recovery_state_write() {
  local status=$1 phase=$2 fields=$3 lease_phase=${4:-$2} current
  current=$(cluster_operation_lock_status) || return 1
  jq -e --arg holder "$backup_id" --slurpfile state "$snapshot/backup-state.json" '
    .spec.holderIdentity == $holder
    and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and .metadata.annotations["recipe-db/operation"] == "backup"
    and .metadata.annotations["recipe-db/release"] == $state[0].source.artifact
  ' <<< "$current" > /dev/null || return 1
  fields=$(jq -c --arg from "$(jq -er '.metadata.annotations["recipe-db/phase"]' <<< "$current")" \
    --arg to "$lease_phase" '
    .migrationRecovery.leaseTransition = {from:$from,to:$to}' <<< "$fields") || return 1
  release_state_write "$status" "$phase" "$fields" || return 1
  cluster_operation_lock_update "$lease_phase"
}

release_require_recovery_lease_phase() {
  local state_phase transition_from transition_to
  state_phase=$(jq -er .phase "$snapshot/backup-state.json") || return 1
  case "$state_phase" in
    migration-recovery-* | migration-recovered | migration-reopen-failed | migration-reopening) ;;
    *)
      release_require_lease_phase "$@"
      return
      ;;
  esac
  transition_from=$(jq -r '.migrationRecovery.leaseTransition.from // empty' "$snapshot/backup-state.json")
  transition_to=$(jq -r '.migrationRecovery.leaseTransition.to // empty' "$snapshot/backup-state.json")
  if [[ -n $transition_from && $release_lease_phase == "$transition_from" ]]; then
    local accepted
    for accepted in "$@"; do
      if [[ $accepted == "$transition_to" ]]; then
        printf 'production: interrupted recovery phase update: saved=%s, Lease=%s; no completion is inferred\n' \
          "$state_phase" "$release_lease_phase" >&2
        return 0
      fi
    done
  fi
  release_require_lease_phase "$@"
}

release_assert_pre_reopen_recovery() {
  jq -e '.accessOpenedAt == null and .publicAccessMayHaveOpenedAt == null
    and .websiteCheck == null
    and all(.candidateHistory[]?;
      .postCheckDisposition == null
      or .postCheckDisposition.reason == "approved-marker-only-fallback")' \
    "$snapshot/backup-state.json" > /dev/null \
    || production_fail "complete migration recovery is forbidden after any public reopening in this operation"
}

release_require_reopen_lease_phase() {
  case "$(jq -er .phase "$snapshot/backup-state.json")" in
    migration-recovered) release_require_lease_phase migration-recovered ;;
    migration-reopen-failed) release_require_lease_phase migration-recovery-failed ;;
    *) production_fail "saved recovery state cannot authorize reopening" ;;
  esac
}

release_assert_tooling() {
  if jq -e '.toolingRevision != null' "$snapshot/backup-state.json" > /dev/null; then
    [[ $release_sources_from_git == true &&
      $tooling_revision == "$(jq -r .toolingRevision "$snapshot/backup-state.json")" ]] \
      || production_fail "retained release requires its pinned tooling revision and Git release sources"
  fi
}

release_load_operation() {
  local current old_release terminal_closeout=${3:-false}
  snapshot=$1
  artifact=$2
  backup_load_state "$snapshot"
  release_assert_tooling
  old_release=$(jq -er .source.artifact "$snapshot/backup-state.json") \
    || production_fail "release state has no original immutable release"
  pull_release "$old_release"
  [[ $revision = "$(jq -r .source.revision "$snapshot/backup-state.json")" ]] \
    || production_fail "original release revision changed"
  connect
  current=$(cluster_operation_lock_status) || production_fail "cannot inspect release Lease"
  if [[ $terminal_closeout == true ]] && release_recovery_is_reopened; then
    if [[ -z $current ]]; then
      release_lease_phase=
      locked=false
      retain_lock=true
      if [[ $target = pi ]]; then production_storage_preflight; fi
      return
    fi
    [[ $(jq -r '.metadata.annotations["recipe-db/phase"]' <<< "$current") == migration-reopened ]] \
      || production_fail "terminal recovery closeout refuses another Lease phase"
  fi
  jq -e --arg holder "$backup_id" --arg release "$old_release" '
    .spec.holderIdentity == $holder
    and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and .metadata.annotations["recipe-db/operation"] == "backup"
    and .metadata.annotations["recipe-db/release"] == $release
  ' <<< "$current" > /dev/null || production_fail "release Lease does not match saved recovery state"
  release_lease_phase=$(jq -r '.metadata.annotations["recipe-db/phase"] // ""' <<< "$current")
  [[ -n $release_lease_phase ]] || production_fail "release Lease has no lifecycle phase"
  cluster_operation_lock_holder=$backup_id
  lock_holder=$backup_id
  locked=true
  retain_lock=true
  if [[ $target = pi ]]; then production_storage_preflight; fi
}

release_require_lease_phase() {
  local accepted
  for accepted in "$@"; do
    [[ $release_lease_phase != "$accepted" ]] || return 0
  done
  production_fail "release Lease phase does not match the saved lifecycle state"
}

release_pull_candidate() {
  local candidate=$1 allow_new=${2:-false} fallback_from=${3:-}
  local expected_revision checkout_revision expected_checkout untracked
  pull_release "$candidate"
  expected_revision=$(jq -r '.candidate.revision // ""' "$snapshot/backup-state.json")
  if [[ -n $fallback_from ]]; then
    [[ $candidate == "$(jq -r .source.artifact "$snapshot/backup-state.json")" &&
    $revision == "$(jq -r .source.revision "$snapshot/backup-state.json")" &&
    $fallback_from == "$(jq -r '.candidate.artifact // ""' "$snapshot/backup-state.json")" ]] \
      || production_fail "fallback release does not match the retained original release"
    expected_checkout=$expected_revision
  elif [[ -n $expected_revision && $candidate == "$(jq -r '.candidate.artifact // ""' "$snapshot/backup-state.json")" ]]; then
    [[ $revision = "$expected_revision" ]] || production_fail "candidate revision changed"
    expected_checkout=$revision
  elif [[ -n $expected_revision && $allow_new != true ]]; then
    production_fail "candidate does not match the retained staged release"
  else
    expected_checkout=$revision
  fi
  if [[ $release_sources_from_git == true ]]; then
    return 0
  fi
  checkout_revision=$(git -C "$root" rev-parse HEAD 2> /dev/null) \
    || production_fail "candidate source checkout has no verifiable revision"
  [[ $checkout_revision = "$expected_checkout" ]] \
    || production_fail "checkout must match the immutable release revision required for this handoff"
  git -C "$root" diff --quiet HEAD -- \
    || production_fail "candidate source checkout has modified tracked files"
  untracked=$(git -C "$root" status --porcelain --untracked-files=all -- \
    .scripts/templates ':(glob)**/.project.yaml') \
    || production_fail "candidate source checkout metadata cannot be verified"
  [[ -z $untracked ]] || production_fail "candidate source checkout has untracked release metadata"
}

release_assert_candidate() {
  local candidate=$1
  jq -e --arg artifact "$candidate" '
    .candidate.artifact == $artifact
    and (.candidate.revision | test("^[0-9a-f]{40}$"))
    and (.candidate.workloads | type == "array" and length > 0)
  ' "$snapshot/backup-state.json" > /dev/null \
    || production_fail "candidate does not match the retained staged release"
  release_pull_candidate "$candidate"
}

release_assert_staged_workloads() {
  local allow_backup_graphql=${1:-false}
  kube get deployments -o json > "$work/release-deployments.json" \
    || production_fail "cannot inspect staged candidate workloads"
  jq -e --argjson allowBackupGraphql "$allow_backup_graphql" \
    --slurpfile candidate "$snapshot/backup-state.json" '
    . as $actual |
    all($candidate[0].candidate.workloads[] | select(.name != "prometheus" and .name != "grafana" and .name != "kube-state-metrics");
      . as $wanted |
      any($actual.items[];
        .metadata.name == $wanted.name and
        .spec.template.metadata.annotations["recipe-db/release"] == $candidate[0].candidate.artifact and
        (.spec.replicas == 0 or ($allowBackupGraphql and .metadata.name == "graphql"
          and .spec.replicas == $wanted.replicas))))
    and all($actual.items[] | select(.metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics"); .spec.replicas == 0
      or ($allowBackupGraphql and .metadata.name == "graphql"))
  ' "$work/release-deployments.json" > /dev/null \
    || production_fail "candidate is not fully staged with every workload stopped"
  backup_validate_workload_images "$work/release-deployments.json"
  if [[ $allow_backup_graphql == true ]] && jq -e 'any(.items[];
    .metadata.name == "graphql" and .spec.replicas > 0)' "$work/release-deployments.json" > /dev/null; then
    render
    restore_expected_graphql
    kube get deployments,replicasets,pods -o json > "$work/restore-existing.json"
    restore_backup_graphql_chain
    jq -e 'any(.items[]; .kind == "Deployment" and .metadata.name == "graphql")' \
      "$work/restore-backup-graphql-chain.json" > /dev/null \
      || production_fail "candidate GraphQL is not the verified controlled backup barrier"
  fi
}

release_assert_maintenance_barrier() {
  local deployments=$1 expected_release=$2 all_stopped=${3:-false}
  jq -e --arg release "$expected_release" \
    '    all(.items[] | select(.metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics");
      .spec.template.metadata.annotations["recipe-db/release"] == $release)' \
    "$deployments" > /dev/null \
    || {
      jq -r --arg release "$expected_release" '
        .items[] | select(.spec.template.metadata.annotations["recipe-db/release"] != $release)
        | "workload " + .metadata.name + " uses " +
          (.spec.template.metadata.annotations["recipe-db/release"] // "<missing>")
      ' "$deployments" >&2
      production_fail "workloads no longer match the expected release"
    }
  if [[ $all_stopped == true ]]; then
    jq -e --slurpfile state "$snapshot/backup-state.json" '
      . as $actual | all($state[0].maintenanceWorkloads[];
        . as $name |
        any($actual.items[];
          .metadata.name == $name
          and (.spec.replicas // 0) == 0
          and (.status.readyReplicas // 0) == 0))
    ' "$deployments" > /dev/null \
      || production_fail "storage workloads restarted after the temporary-fix handoff"
    jq -e 'any(.items[]; .metadata.name == "graphql"
      and any(.spec.template.spec.containers[]; .name == "graphql"
        and any(.env[]?; .name == "MODE" and .value == "backup")))
      and all(.items[] | select(.metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics");
        .metadata.name == "graphql" or (.spec.replicas // 0) == 0)' \
      "$deployments" > /dev/null \
      || production_fail "application workloads restarted during temporary-fix handoff"
  else
    jq -e --slurpfile state "$snapshot/backup-state.json" '
      . as $actual |
      all($state[0].priorWorkloads[] | select(.name != "prometheus" and .name != "grafana" and .name != "kube-state-metrics");
        . as $wanted |
        any($actual.items[];
          .metadata.name == $wanted.name
          and .spec.template.metadata.annotations["recipe-db/release"] == $wanted.release
          and (.spec.replicas // 0) == $wanted.replicas
          and (.status.readyReplicas // 0) == $wanted.replicas))
      and all($state[0].selectedPVCs[];
        .name as $name |
        any($actual.items[]; .metadata.name == $name
          and any(.spec.template.spec.containers[]; .name == $name
            and ([.env[]? | select(.name == "MODE") | .value] == ["production"]))))
      and any($actual.items[]; .metadata.name == "graphql"
        and any(.spec.template.spec.containers[]; .name == "graphql"
          and any(.env[]?; .name == "MODE" and .value == "maintenance")))
    ' "$deployments" > /dev/null \
      || production_fail "previous release is not serving reads behind the GraphQL maintenance barrier"
  fi
}

release_stage_migration_jobs() {
  local job name existing desired defaulting_input defaulted defaulting_name
  while IFS= read -r job; do
    name=$(jq -er '.metadata.name' <<< "$job") || return 1
    desired="$work/migration-$name.json"
    existing="$work/existing-migration-$name.json"
    defaulting_input="$work/defaulting-migration-$name.json"
    defaulted="$work/defaulted-migration-$name.json"
    jq '.' <<< "$job" > "$desired" || return 1
    kube get job "$name" --ignore-not-found -o json > "$existing" \
      || production_fail "cannot inspect existing migrator Job $name"
    if [[ -s $existing ]]; then
      defaulting_name="migration-template-validation-$$-$RANDOM"
      jq --arg name "$defaulting_name" '.metadata.name = $name' "$desired" > "$defaulting_input"
      kube create --dry-run=server -f "$defaulting_input" -o json > "$defaulted" \
        || production_fail "cannot validate existing migrator Job defaults for $name"
      jq -e --slurpfile desired "$desired" --slurpfile defaulted "$defaulted" '
        def selector_is_generated:
          . as $job
          | ($job.spec.selector // null) as $selector
          | if $selector == null then
              ([ "batch.kubernetes.io/controller-uid", "batch.kubernetes.io/job-name",
                 "controller-uid", "job-name" ]
                | all(. as $label | $job.spec.template.metadata.labels // {} | has($label) | not))
            elif ($selector | keys) != ["matchLabels"] then
              false
            else
              ($selector.matchLabels // {}) as $match
              | ($job.spec.template.metadata.labels // {}) as $template_labels
              | ($match | keys) as $labels
              | ($labels | length > 0)
                and ($labels | any(. as $label |
                  ["batch.kubernetes.io/controller-uid", "controller-uid"] | index($label) != null))
                and ($labels | all(. as $label |
                  ["batch.kubernetes.io/controller-uid", "batch.kubernetes.io/job-name",
                   "controller-uid", "job-name"] | index($label) != null))
                and ($labels | all(. as $label |
                  if $label == "batch.kubernetes.io/controller-uid" or $label == "controller-uid" then
                    $match[$label] == $job.metadata.uid
                  else
                    $match[$label] == $job.metadata.name
                  end))
                and ($labels | all(. as $label | $template_labels[$label] == $match[$label]))
                and (all(["batch.kubernetes.io/controller-uid", "controller-uid"][];
                  ($template_labels[.] // $job.metadata.uid) == $job.metadata.uid))
                and (all(["batch.kubernetes.io/job-name", "job-name"][];
                  ($template_labels[.] // $job.metadata.name) == $job.metadata.name))
            end;
        def normalized_job_spec:
          del(.suspend, .selector)
          | .template.metadata.labels |= del(
              ."batch.kubernetes.io/controller-uid",
              ."batch.kubernetes.io/job-name",
              ."controller-uid",
              ."job-name"
            );
        . as $job
        | $defaulted[0] as $expected
        | $job.metadata.name == $desired[0].metadata.name
        and .metadata.namespace == $desired[0].metadata.namespace
        and (.metadata.labels // {}) == ($desired[0].metadata.labels // {})
        and (.metadata.annotations // {}) == ($desired[0].metadata.annotations // {})
        and ($job | selector_is_generated)
        and ($expected | selector_is_generated)
        and ($job.spec | normalized_job_spec) == ($expected.spec | normalized_job_spec)
      ' "$existing" > /dev/null \
        || production_fail "existing migrator Job $name does not match this immutable release"
      continue
    fi
    kube create -f "$desired" > /dev/null \
      || production_fail "could not stage suspended migrator Job $name"
  done < <(jq -c '.[]' "$work/candidate-migration-jobs.json")
}

release_stage() {
  local candidate=$2 backup_status=$3 verification=$4 current_release previous_candidate
  local candidate_workloads nats_init_job candidate_migration_jobs verified_at retry=false retained_tmp parent
  local -a secret_args=()
  release_load_operation "$1" "$candidate"
  case "$(jq -r '.status + "/" + .phase' "$snapshot/backup-state.json")" in
    captured/captured)
      release_require_lease_phase captured
      current_release=$(jq -r .source.artifact "$snapshot/backup-state.json")
      ;;
    post-check-disposition/temporary-fix)
      release_require_lease_phase post-check-temporary-fix
      retry=true
      previous_candidate=$(jq -er .candidate.artifact "$snapshot/backup-state.json") \
        || production_fail "temporary-fix handoff has no current candidate"
      [[ $candidate != "$previous_candidate" ]] \
        || production_fail "temporary-fix release requires a new immutable candidate"
      release_pull_candidate "$previous_candidate"
      current_release=$previous_candidate
      ;;
    *)
      production_fail "release staging requires a captured backup or guarded temporary-fix handoff"
      ;;
  esac
  [[ $backup_status == verified-upload || $backup_status == verified-unchanged ]] \
    || production_fail "release staging requires verified-upload or verified-unchanged remote backup status"
  [[ $verification == "VERIFIED-$backup_id-$backup_status" ]] \
    || production_fail "release staging requires VERIFIED-<backup-id>-<status> confirmation"
  verified_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  [[ -f $snapshot/manifest.json && ! -L $snapshot/manifest.json ]] \
    || production_fail "release staging requires the retained complete backup manifest"
  jq -e --arg id "$backup_id" --arg release "$(jq -r .source.artifact "$snapshot/backup-state.json")" '
    .format == "recipe-db-pvc-snapshot" and .formatVersion == 1
    and .backupId == $id and .source.artifact == $release
  ' "$snapshot/manifest.json" > /dev/null \
    || production_fail "backup manifest does not match retained release state"
  kube get deployments -o json > "$work/original-deployments.json" \
    || production_fail "cannot inspect original workloads before staging"
  backup_validate_workload_images "$work/original-deployments.json" \
    || production_fail "workloads no longer match the expected release"
  release_assert_maintenance_barrier "$work/original-deployments.json" "$current_release" "$retry"
  parent=$(dirname "$snapshot")
  [[ $(stat -c %u "$parent") == "$EUID" &&
  $((8#$(stat -c %a "$parent") & 022)) == 0 ]] \
    || production_fail "retained credential parent must be owned by the operator and not writable by other users"
  if [[ ! -e $snapshot.previous-runtime-secret.json && ! -L $snapshot.previous-runtime-secret.json ]]; then
    [[ $retry == false ]] \
      || production_fail "previous-release credentials were not retained before candidate staging"
    kube get secret recipe-db-runtime -o json > "$work/previous-runtime-secret.json" \
      || production_fail "cannot retain previous-release credentials before candidate staging"
    jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
      and (.data | type == "object" and length > 0)' \
      "$work/previous-runtime-secret.json" > /dev/null \
      || production_fail "previous-release runtime Secret is absent or unowned"
    retained_tmp=$(mktemp "$work/retained-runtime-secret.XXXXXXXX") \
      || production_fail "could not create a private retained credential file"
    if ! jq -n --slurpfile state "$snapshot/backup-state.json" \
      --slurpfile secret "$work/previous-runtime-secret.json" \
      '{backupId:$state[0].backupId,source:$state[0].source,data:$secret[0].data}' \
      > "$retained_tmp"; then
      production_fail "could not securely retain previous-release credentials"
    fi
    mv -T -- "$retained_tmp" "$snapshot.previous-runtime-secret.json" \
      || production_fail "could not persist securely retained previous-release credentials"
    release_private_file retain \
      || production_fail "could not retain previous-release credentials on the Pi before staging"
  fi
  restore_validate_retained_runtime_secret
  cp "$work/pulled/release.json" "$work/original-release.json"
  if [[ $release_fallback_mode == true ]]; then
    release_pull_candidate "$candidate" true "$previous_candidate"
  else
    release_pull_candidate "$candidate" true
  fi
  cp "$work/pulled/release.json" "$work/candidate-release.json"
  render
  production_secrets
  guard_helm_config
  guard_acme_claim
  production_ephemeral_secrets
  preserve_grafana_admin_password
  routes
  annotate_credentials
  yq 'select(.metadata.namespace == "kube-system" and .kind != "Job" and .kind != "CronJob")' \
    "$work/rendered.yml" > "$work/infrastructure.yml"
  yq 'select(.metadata.namespace != "kube-system" and .kind != "Job" and .kind != "CronJob") |
    select(.kind != "Deployment" or (.metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics")) |
    if .kind == "Deployment" then .spec.replicas=0 else . end' \
    "$work/rendered.yml" > "$work/staged-application.yml"
  candidate_workloads=$(yq -o=json -I=0 'select(.kind == "Deployment" and
    .metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics")' "$work/rendered.yml" \
    | jq -s '[.[] | {name:.metadata.name,replicas:(.spec.replicas // 1)}]') \
    || production_fail "could not record candidate workload inventory"
  nats_init_job=$(yq -o=json -I=0 \
    'select(.kind == "Job" and .metadata.name == "nats-init")' "$work/rendered.yml" \
    | jq -se 'if length == 1 then .[0] else error("expected exactly one nats-init Job") end') \
    || production_fail "candidate lacks the expected NATS initialization Job"
  jq -e --arg image "$(jq -r '.images.graphql' "$work/candidate-release.json")" '
    .kind == "Job" and .metadata.name == "nats-init"
    and any(.spec.template.spec.containers[];
      .image == $image and .args == ["provision-events"])
    and all(.spec.template.spec.volumes[]?; .persistentVolumeClaim == null)
  ' <<< "$nats_init_job" > /dev/null \
    || production_fail "candidate NATS initialization Job is unsafe or mismatched"
  candidate_migration_jobs=$(yq -o=json -I=0 '.' "$work/rendered.yml" \
    | jq -s '[.[] | select(.kind == "Job" and .metadata.labels["recipe-db/migration"] == "staged")]') \
    || production_fail "could not collect candidate migrator Jobs"
  jq -e --arg revision "$revision" --arg artifact "$candidate" --arg namespace "$namespace" \
    --argjson migrations "$(jq -c '.migrations // []' "$work/candidate-release.json")" \
    --argjson jobs "$candidate_migration_jobs" --argjson resources "$(jq -c '.resources' "$work/config.json")" '
      ($jobs | length) == ($migrations | length)
      and all($migrations[]; . as $migration |
        ("migration-" + $revision[0:12] + "-" + $migration.image[-40:]) as $name |
        [$jobs[] | select(.metadata.name == $name)] as $matching_jobs |
        ($matching_jobs | length) == 1
        and ($matching_jobs[0] as $job |
        $job.kind == "Job"
        and $job.metadata.name == $name
        and $job.metadata.namespace == $namespace
        and $job.metadata.labels["recipe-db/migration"] == "staged"
        and $job.metadata.annotations["recipe-db/release"] == $artifact
        and $job.metadata.annotations["recipe-db/revision"] == $revision
        and $job.metadata.annotations["recipe-db/migration-service"] == $migration.service
        and $job.metadata.annotations["recipe-db/migration-from-version"] == ($migration.fromVersion | tostring)
        and $job.metadata.annotations["recipe-db/migration-to-version"] == ($migration.toVersion | tostring)
        and $job.spec.suspend == true
        and $job.spec.activeDeadlineSeconds == $migration.timeoutSeconds
        and $job.spec.backoffLimit == 0
        and ($job.spec | keys | sort) == ["activeDeadlineSeconds", "backoffLimit", "suspend", "template"]
        and $job.spec.template.spec.restartPolicy == "Never"
        and $job.spec.template.spec.automountServiceAccountToken == false
        and ($job.spec.template.spec | has("serviceAccountName") | not)
        and $job.spec.template.spec.containers == [{
          "name": "migration", "image": $migration.image, "resources": $resources,
          "volumeMounts": [{"name": "data", "mountPath": "/data"}]
        }]
        and $job.spec.template.spec.volumes == [{
          "name": "data", "persistentVolumeClaim": {"claimName": $migration.service}
        }]
        )
      )
    ' > /dev/null <<< "$candidate_migration_jobs" \
    || production_fail "candidate migrator Jobs do not match the immutable release inventory"
  printf '%s\n' "$candidate_migration_jobs" > "$work/candidate-migration-jobs.json"
  jq -e 'any(.[]; .name == "graphql" and .replicas > 0)' \
    <<< "$candidate_workloads" > /dev/null \
    || production_fail "candidate lacks a ready GraphQL barrier workload"
  release_mutation_started=true
  backup_establish_barrier \
    || production_fail "GraphQL could not enter backup mode before candidate staging"
  jq -c '[.items[].metadata.name | select(. != "prometheus" and . != "grafana" and . != "kube-state-metrics")]' "$work/original-deployments.json" \
    > "$work/release-stop-names.json" || return 1
  backup_stop "$(< "$work/release-stop-names.json")" || return 1
  backup_wait_selected_pvcs_unmounted || return 1
  if [[ $target = pi ]]; then production_storage_prepare_claims "$work/rendered.yml"; fi
  ensure_namespace
  apply_acme_contact
  for key in "${secret_keys[@]}"; do
    secret_args+=("--from-file=$key=$work/$key")
  done
  if ! {
    kube create secret generic recipe-db-runtime "${secret_args[@]}" --dry-run=client -o json \
      | jq '.metadata.labels["app.kubernetes.io/part-of"] = "recipe-db"' \
      | kube apply -f - > /dev/null
  } 2> "$work/runtime-secret-error"; then
    production_fail "runtime Secret could not be staged (details suppressed to protect secrets)"
  fi
  if ! {
    kube --namespace kube-system create secret generic recipe-db-routes \
      "--from-file=routes.yml=$work/routes.yml" --dry-run=client -o json \
      | kube --namespace kube-system apply -f - > /dev/null
  } 2> "$work/route-secret-error"; then
    production_fail "route Secret could not be staged (details suppressed to protect secrets)"
  fi
  kube --namespace kube-system apply -f "$work/infrastructure.yml" > /dev/null || return 1
  kube apply -f "$work/staged-application.yml" > /dev/null || return 1
  apply_kubernetes_routes || return 1
  release_stage_migration_jobs || return 1
  release_state_write candidate-staged candidate-staged \
    "$(jq -cn --slurpfile prior "$snapshot/backup-state.json" \
      --arg artifact "$candidate" --arg revision "$(jq -r .revision "$work/candidate-release.json")" \
      --arg configSha256 "$(sha256sum "$work/config.json" | cut -d ' ' -f1)" \
      --arg backupId "$backup_id" --arg backupStatus "$backup_status" --arg verifiedAt "$verified_at" \
      --argjson workloads "$candidate_workloads" --argjson natsInitJob "$nats_init_job" \
      --arg toolingRevision "${tooling_revision:-}" \
      '{candidateHistory:(($prior[0].candidateHistory // []) +
          (if $prior[0].candidate then [{candidate:$prior[0].candidate,
            migrationResult:($prior[0].migrationResult // null),
            readOnlyCheck:($prior[0].readOnlyCheck // null),
            readOnlyCheckHistory:($prior[0].readOnlyCheckHistory // []),
            postCheckDisposition:($prior[0].postCheckDisposition // null)}] else [] end)),
        candidate:{artifact:$artifact,revision:$revision,configSha256:$configSha256,workloads:$workloads},
        migrationResult:null,migrationExecution:null,readOnlyCheck:null,readOnlyCheckHistory:[],postCheckDisposition:null,
        backupVerification:{backupId:$backupId,status:$backupStatus,acknowledgedAt:$verifiedAt}}
      | .candidate.natsInitJob=$natsInitJob
      | if $toolingRevision != "" then .toolingRevision=$toolingRevision else . end')" \
    || return 1
  cluster_operation_lock_update candidate-staged || return 1
  release_assert_staged_workloads
  printf 'production: candidate staged with workloads stopped; holder=%s; recovery state=%s/backup-state.json\n' \
    "$backup_id" "$snapshot"
}

release_fallback_stage() {
  local failed_candidate=$2 original_release backup_status confirmation
  confirmation=$3
  release_load_operation "$1" "$failed_candidate"
  jq -e --arg candidate "$failed_candidate" '
    .status == "recovery-required" and .phase == "interrupted"
    and .candidate.artifact == $candidate
    and .migrationResult.outcome == "no-migration-required"
    and .postCheckDisposition == null
    and .postReleaseBackup == null
    and (.backupVerification.status == "verified-upload"
      or .backupVerification.status == "verified-unchanged")
  ' "$snapshot/backup-state.json" > /dev/null \
    || production_fail "fallback is limited to an interrupted, no-migration candidate start before reopening"
  release_require_lease_phase recovery-required
  [[ $failed_candidate != "$(jq -r .source.artifact "$snapshot/backup-state.json")" ]] \
    || production_fail "failed candidate must differ from the original release"
  [[ $confirmation == "FALLBACK-$backup_id-MARKERS-1-UNCHANGED-FORMAT" ]] \
    || production_fail "fallback requires FALLBACK-<holder>-MARKERS-1-UNCHANGED-FORMAT confirmation"
  release_mutation_started=true
  backup_reblock_graphql \
    || production_fail "GraphQL access could not be verified closed; recovery state and Lease remain"
  release_assert_candidate "$failed_candidate"
  kube get deployments -o json > "$work/fallback-deployments.json" \
    || production_fail "cannot inspect failed candidate workloads"
  backup_validate_workload_images "$work/fallback-deployments.json" \
    || production_fail "failed candidate workloads do not match the retained artifact"
  jq -e --arg candidate "$failed_candidate" --slurpfile state "$snapshot/backup-state.json" '
    . as $actual |
    ([$actual.items[] | select(.metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics")] | length)
      == ($state[0].candidate.workloads | length)
    and all($state[0].candidate.workloads[]; . as $wanted |
      any($actual.items[]; .metadata.name == $wanted.name
        and .spec.template.metadata.annotations["recipe-db/release"] == $candidate))
  ' "$work/fallback-deployments.json" > /dev/null \
    || production_fail "failed candidate workloads do not match the retained artifact; keep access blocked and inspect"

  jq -e 'any(.items[]; .metadata.name == "graphql"
    and .spec.replicas > 0 and (.status.readyReplicas // 0) == .spec.replicas
    and any(.spec.template.spec.containers[]; .name == "graphql"
      and any(.env[]?; .name == "MODE" and .value == "backup")))' \
    "$work/fallback-deployments.json" > /dev/null \
    || production_fail "GraphQL is not ready behind the maintenance barrier; keep access blocked and inspect"
  jq -c '[.items[].metadata.name | select(. != "graphql" and . != "prometheus" and . != "grafana" and . != "kube-state-metrics")]' \
    "$work/fallback-deployments.json" > "$work/fallback-workloads.json" \
    || return 1
  backup_stop "$(< "$work/fallback-workloads.json")" || return 1
  backup_wait_selected_pvcs_unmounted || return 1

  original_release=$(jq -er .source.artifact "$snapshot/backup-state.json")
  backup_status=$(jq -er .backupVerification.status "$snapshot/backup-state.json")
  release_state_write post-check-disposition temporary-fix \
    "$(jq -cn --arg old "$original_release" --arg failed "$failed_candidate" \
      --arg recordedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{postCheckDisposition:{choice:"temporary-fix",reason:"approved-marker-only-fallback",
          originalRelease:$old,failedCandidate:$failed,recordedAt:$recordedAt},
        fallback:{kind:"marker-only-version-1",originalRelease:$old,
          failedCandidate:$failed,recordedAt:$recordedAt}}')" \
    || return 1
  cluster_operation_lock_update post-check-temporary-fix || return 1
  release_fallback_mode=true
  release_stage "$snapshot" "$original_release" "$backup_status" \
    "VERIFIED-$backup_id-$backup_status"
  printf 'production: previous release staged on unchanged storage; stop here for the checkout handoff and explicit operator approval\n'
}

release_migration_shell_quote() {
  local value=$1
  printf "'"
  printf '%s' "$value" | sed "s/'/'\\\\''/g"
  printf "'"
}

release_migration_next_command() {
  printf 'Next: '
  release_migration_cli "$1" "$artifact"
}

release_migration_cli() {
  local action=$1 source_flag='' argument
  shift
  if [[ ${RECIPE_DB_PI_RECOVERY:-} == true ]]; then
    printf 'sudo /usr/local/sbin/recipe-db-backup-capture recovery %s %s' \
      "$action" "$(release_migration_shell_quote "$snapshot")"
  else
    $release_sources_from_git && source_flag="--release-sources-from-git "
    printf 'mise run production-k3d %s%s %s %s' \
      "$source_flag" "$action" "$(release_migration_shell_quote "$values")" \
      "$(release_migration_shell_quote "$snapshot")"
  fi
  for argument in "$@"; do
    printf ' %s' "$(release_migration_shell_quote "$argument")"
  done
  printf '\n'
}

release_migration_claim_recovery_command() {
  local holder=$1
  printf 'Only after confirming the prior command stopped, recover this claim with:\n'
  printf '  '
  release_migration_cli release-migration-recover-claim "$artifact" "$holder" "RECOVER-$holder"
}

release_migration_start_command() {
  printf 'Next: '
  release_migration_cli release-start "$artifact"
}

release_migration_recovery_scope() {
  local scope
  scope=$(jq -ce --slurpfile config "$work/config.json" '
    select(.backupVerification.backupId == .backupId
      and all(.selectedPVCs[]; .pvc as $pvc | $config[0].volumes | has($pvc))
      and all(.selectedPVCs[];
        all([.pvc,.storage.uid,.storage.volumeName][]; type == "string" and length > 0)))
    | {target:.source.target,cluster:.source.cluster,context:.source.context,
      namespace:.source.namespace,backupId:.backupId,
      previousRelease:.source.artifact,previousRevision:.source.revision,
      storage:[($config[0].volumes | keys[]) as $pvc |
        [.selectedPVCs[] | select(.pvc == $pvc)] as $captured |
        {pvc:$pvc,root:"/data"} + (if ($captured | length) == 1 then
          {uid:$captured[0].storage.uid,pv:$captured[0].storage.volumeName} else {} end)]}
  ' "$snapshot/backup-state.json") \
    || production_fail "cannot describe the complete retained recovery storage scope"
  printf 'Recovery approval scope: %s\n' "$scope"
}

release_migration_recovery_next_command() {
  local manifest archive candidate revision backup attempt confirmation
  if ! jq -e '(.status == "recovery-required" and .phase == "migration-recovery-failed"
      and .migrationRecovery.status == "failed" and (.migrationRecovery.safeToRetry | type) == "boolean")
    or (.status == "recovered" and .phase == "migration-recovered"
      and .migrationRecovery.status == "verified")
    or (.status == "recovery-required"
      and (.phase | startswith("migration-recovery-"))
      and .phase != "migration-recovery-failed"
      and (.migrationRecovery.status == "approved"
        or .migrationRecovery.status == "in-progress"))' \
    "$snapshot/backup-state.json" > /dev/null; then
    printf 'A retry is not recommended: first stop every storage worker and restore the access barrier, then inspect state and Lease ownership.\n'
    return 0
  fi
  manifest=$(jq -er '.migrationRecovery.manifest |
    select(type == "string" and startswith("/"))' "$snapshot/backup-state.json") || {
    printf 'No recovery package paths were retained; locate and revalidate the complete backup before requesting another explicit recovery.\n'
    return 0
  }
  archive=$(jq -er '.migrationRecovery.archive |
    select(type == "string" and startswith("/"))' "$snapshot/backup-state.json") || {
    printf 'No recovery package paths were retained; locate and revalidate the complete backup before requesting another explicit recovery.\n'
    return 0
  }
  if ! (release_migration_recovery_retry_ready "$manifest" "$archive"); then
    printf 'A retry is not recommended: current ownership, complete package, stopped workers or access barrier could not be verified.\n'
    return 0
  fi
  candidate=$(jq -er '.candidate.artifact' "$snapshot/backup-state.json")
  revision=$(jq -er '.candidate.revision' "$snapshot/backup-state.json")
  backup=$(jq -er '.backupVerification.backupId' "$snapshot/backup-state.json")
  attempt=$(release_migration_recovery_next_attempt "$snapshot/backup-state.json") || {
    printf 'Recovery attempt history is invalid; inspect the retained state before proceeding.\n'
    return 0
  }
  confirmation="CLEAR-AND-RESTORE-$backup-$revision-ATTEMPT-$attempt"
  release_migration_recovery_scope
  printf 'Only after verifying all storage workers are stopped, revalidating this complete backup, and explicitly approving another full clear-and-restore:\n'
  printf '  '
  release_migration_cli release-migration-recover "$candidate" "$manifest" "$archive" "$backup" "$confirmation"
}

release_migration_recovery_retry_ready() {
  local input current
  release_assert_pre_reopen_recovery
  for input in "$1" "$2"; do
    [[ $input == /* && -f $input && ! -L $input && $(realpath -e "$input") == "$input" &&
    $(stat -c %u "$input") == "$EUID" && $((8#$(stat -c %a "$input") & 077)) == 0 ]] || return 1
  done
  application_project_metadata_to_jsonl "$release_root" "$work/retry-projects.jsonl" || return 1
  python3 "$root/.scripts/validate-backup-package.py" "$1" "$2" \
    "$work/retry-validated" "$work/retry-projects.jsonl" "$backup_id" \
    > "$work/retry-manifest.json" || return 1
  jq -e --slurpfile original "$snapshot/manifest.json" \
    --slurpfile state "$snapshot/backup-state.json" \
    '. == $original[0] and .source == $state[0].source' \
    "$work/retry-manifest.json" > /dev/null || return 1
  restore_migration_target true
  kube get pods -o json > "$work/retry-pods.json" || return 1
  restore_workers_terminated "$work/retry-pods.json" "$restore_expired_guard_uid" || return 1
  kube get deployments -o json > "$work/retry-deployments.json" || return 1
  jq -e '  all(.items[] | select(.metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics");
      .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
      and (.spec.replicas // 0) == 0 and (.status.replicas // 0) == 0)
    and any(.items[]; .metadata.name == "graphql"
      and any(.spec.template.spec.containers[]; .name == "graphql"
        and [.env[]? | select(.name == "MODE") | .value] == ["backup"]))' \
    "$work/retry-deployments.json" > /dev/null || return 1
  restore_verify_installed_public_barrier
  current=$(cluster_operation_lock_status) || return 1
  jq -e --arg holder "$backup_id" --arg phase "$release_lease_phase" \
    --slurpfile state "$snapshot/backup-state.json" '
    .spec.holderIdentity == $holder
    and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and .metadata.annotations["recipe-db/operation"] == "backup"
    and .metadata.annotations["recipe-db/release"] == $state[0].source.artifact
    and .metadata.annotations["recipe-db/phase"] == $phase' <<< "$current" > /dev/null
}

release_migration_recovery_next_attempt() {
  jq -er '
    (.migrationRecovery.attempts // []) as $attempts
    | if ($attempts | type) != "array"
      or any($attempts[]; (.number | type != "number" or . < 1 or . != floor))
      then error("invalid migration recovery attempts")
      elif ($attempts | length) == 0 then 1
      else ([$attempts[].number] | max) + 1 end
  ' "$1"
}

release_migration_safe_inspection() {
  local job=${1:-}
  printf 'Safe inspection only; do not retry, restore, start workloads, or remove the access barrier.\n' >&2
  printf '  kubectl --context %s --namespace kube-system get lease recipe-db-deploy -o yaml\n' \
    "$(release_migration_shell_quote "$context")" >&2
  printf '  kubectl --context %s --namespace kube-system get lease recipe-db-migration -o yaml\n' \
    "$(release_migration_shell_quote "$context")" >&2
  if [[ -n $job ]]; then
    printf '  kubectl --context %s --namespace %s describe job %s\n' \
      "$(release_migration_shell_quote "$context")" \
      "$(release_migration_shell_quote "$namespace")" \
      "$(release_migration_shell_quote "$job")" >&2
    printf '  kubectl --context %s --namespace %s get pods -l job-name=%s -o wide\n' \
      "$(release_migration_shell_quote "$context")" \
      "$(release_migration_shell_quote "$namespace")" \
      "$(release_migration_shell_quote "$job")" >&2
    printf '  kubectl --context %s --namespace %s logs job/%s\n' \
      "$(release_migration_shell_quote "$context")" \
      "$(release_migration_shell_quote "$namespace")" \
      "$(release_migration_shell_quote "$job")" >&2
  fi
}

release_migration_claim_acquire() {
  local current holder
  release_migration_claim_artifact=$artifact
  release_migration_claim_holder="$backup_id-$BASHPID-$RANDOM"
  jq -n --arg holder "$release_migration_claim_holder" --arg candidate "$artifact" \
    '{apiVersion:"coordination.k8s.io/v1",kind:"Lease",
      metadata:{name:"recipe-db-migration",namespace:"kube-system",
        labels:{"app.kubernetes.io/part-of":"recipe-db"},
        annotations:{"recipe-db/release":$candidate}},
      spec:{holderIdentity:$holder}}' > "$work/migration-claim.json"
  if ! cluster_operation_lock_kubectl create -f "$work/migration-claim.json" > /dev/null 2>&1; then
    printf 'production: another migration command owns the atomic cluster claim\n' >&2
    if current=$(cluster_operation_lock_kubectl get lease recipe-db-migration --ignore-not-found -o json) \
      && [[ -n $current ]] \
      && jq -e --arg candidate "$artifact" '
        .metadata.namespace == "kube-system" and .metadata.name == "recipe-db-migration"
        and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
        and .metadata.annotations["recipe-db/release"] == $candidate
        and (.spec.holderIdentity | type == "string" and length > 0)
      ' <<< "$current" > /dev/null; then
      holder=$(jq -r '.spec.holderIdentity' <<< "$current")
      printf 'The claim may be recovered only after confirming its command process has stopped.\n' >&2
      release_migration_claim_recovery_command "$holder" >&2
    fi
    release_migration_safe_inspection
    production_fail "inspect the recipe-db-migration Lease; do not recover it while its command process is active"
  fi
  release_migration_claimed=true
}

release_migration_release_claim() {
  local expected=${1:-$release_migration_claim_holder}
  local expected_uid=${2:-} expected_resource_version=${3:-} current
  current=$(cluster_operation_lock_kubectl get lease recipe-db-migration --ignore-not-found -o json) \
    || return 1
  if [[ -z $current ]]; then
    release_migration_claimed=false
    return 0
  fi
  jq -e --arg holder "$expected" --arg artifact "${release_migration_claim_artifact:-$artifact}" \
    --arg expectedUid "$expected_uid" --arg expectedResourceVersion "$expected_resource_version" '
    .metadata.namespace == "kube-system" and .metadata.name == "recipe-db-migration"
    and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and .metadata.annotations["recipe-db/release"] == $artifact
    and .spec.holderIdentity == $holder
    and ($expectedUid == "" or .metadata.uid == $expectedUid)
    and ($expectedResourceVersion == "" or .metadata.resourceVersion == $expectedResourceVersion)
    and (.metadata.uid | type == "string" and length > 0)
    and (.metadata.resourceVersion | type == "string" and length > 0)
  ' <<< "$current" > /dev/null || return 1
  jq '{apiVersion:"v1",kind:"DeleteOptions",
    preconditions:{uid:.metadata.uid,resourceVersion:.metadata.resourceVersion}}' \
    <<< "$current" > "$work/migration-claim-delete.json" || return 1
  cluster_operation_lock_kubectl delete \
    --raw /apis/coordination.k8s.io/v1/namespaces/kube-system/leases/recipe-db-migration \
    -f "$work/migration-claim-delete.json" > /dev/null || return 1
  release_migration_claimed=false
}

release_migration_recover_claim() {
  local candidate=$2 expected_holder=$3 confirmation=$4 current state_phase
  [[ -n $expected_holder && $confirmation == "RECOVER-$expected_holder" ]] \
    || production_fail "migration claim recovery requires the exact holder and RECOVER-<holder> confirmation"
  release_load_operation "$1" "$candidate" true
  if release_recovery_is_reopened; then
    [[ $candidate == "$(jq -er .source.artifact "$snapshot/backup-state.json")" ]] \
      || production_fail "terminal recovery claim must identify the previous release"
    release_recovery_validate_closeout
  elif jq -e '(.status == "recovery-required" and
      ((.phase == "migration-recovery-failed" and .migrationRecovery.status == "failed")
        or .phase == "migration-reopen-failed"))
    or (.status == "recovered" and .phase == "migration-recovered")' \
    "$snapshot/backup-state.json" > /dev/null; then
    if [[ $candidate == "$(jq -er .source.artifact "$snapshot/backup-state.json")" &&
    $(jq -r '.migrationRecovery.status' "$snapshot/backup-state.json") == verified ]]; then
      :
    else
      release_assert_candidate "$candidate"
    fi
    release_require_recovery_lease_phase migration-recovery-failed migration-recovered
  elif jq -e '.status == "recovery-required"
    and (.phase | startswith("migration-recovery-"))
    and .phase != "migration-recovery-failed"
    and (.migrationRecovery.status == "approved"
      or .migrationRecovery.status == "in-progress")' \
    "$snapshot/backup-state.json" > /dev/null; then
    release_assert_candidate "$candidate"
    state_phase=$(jq -er .phase "$snapshot/backup-state.json")
    release_require_recovery_lease_phase "$state_phase"
  else
    release_migration_require_staged "$candidate" true
  fi
  current=$(cluster_operation_lock_kubectl get lease recipe-db-migration --ignore-not-found -o json) \
    || production_fail "cannot inspect the migration command claim"
  [[ -n $current ]] || production_fail "no migration command claim exists"
  jq -e --arg holder "$expected_holder" --arg candidate "$candidate" '
    .metadata.namespace == "kube-system" and .metadata.name == "recipe-db-migration"
    and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and .metadata.annotations["recipe-db/release"] == $candidate
    and .spec.holderIdentity == $holder
    and (.metadata.uid | type == "string" and length > 0)
    and (.metadata.resourceVersion | type == "string" and length > 0)
  ' <<< "$current" > /dev/null \
    || production_fail "migration command claim identity does not match the confirmed holder and candidate"
  release_migration_claim_holder=$expected_holder
  release_migration_claim_artifact=$candidate
  release_migration_release_claim "$expected_holder" \
    "$(jq -r '.metadata.uid' <<< "$current")" \
    "$(jq -r '.metadata.resourceVersion' <<< "$current")" \
    || production_fail "could not safely recover the migration command claim"
  printf 'production: abandoned migration command claim recovered; no migration state or Job was changed\n'
  release_migration_next_command release-migration-status
}

release_migration_recover() {
  local candidate=$2 expected=$5 confirmation=$6 candidate_revision current job state_phase attempt
  release_load_operation "$1" "$candidate"
  release_assert_pre_reopen_recovery
  if jq -e '.status == "recovered" and .phase == "migration-recovered"
    and .migrationRecovery.status == "verified"' "$snapshot/backup-state.json" > /dev/null; then
    release_assert_candidate "$candidate"
    release_require_recovery_lease_phase migration-recovered
  elif jq -e '
    .status == "recovery-required" and .phase == "migration-recovery-failed"
    and .migrationRecovery.status == "failed" and (.migrationRecovery.safeToRetry | type) == "boolean"
  ' "$snapshot/backup-state.json" > /dev/null; then
    release_assert_candidate "$candidate"
    release_require_recovery_lease_phase migration-recovery-failed
  elif jq -e '
    .status == "recovery-required"
    and (.phase | startswith("migration-recovery-"))
    and .phase != "migration-recovery-failed"
    and (.migrationRecovery.status == "approved"
      or .migrationRecovery.status == "in-progress")
  ' "$snapshot/backup-state.json" > /dev/null; then
    release_assert_candidate "$candidate"
    state_phase=$(jq -er .phase "$snapshot/backup-state.json")
    release_require_recovery_lease_phase "$state_phase"
  else
    release_migration_require_staged "$candidate" true
  fi
  state_phase=$(jq -er .phase "$snapshot/backup-state.json")
  attempt=$(release_migration_recovery_next_attempt "$snapshot/backup-state.json") \
    || production_fail "migration recovery attempt history is invalid"
  candidate_revision=$(jq -er '.candidate.revision |
    select(type == "string" and test("^[0-9a-f]{40}$"))' "$snapshot/backup-state.json") \
    || production_fail "failed migration state has no exact candidate revision"
  [[ $confirmation == "CLEAR-AND-RESTORE-$expected-$candidate_revision-ATTEMPT-$attempt" ]] \
    || production_fail "recovery requires fresh CLEAR-AND-RESTORE-<backup-id>-<candidate-revision>-ATTEMPT-<number> confirmation"
  jq -e --arg candidate "$candidate" --arg expected "$expected" '
    (.status == "recovery-required" or (.status == "recovered" and .phase == "migration-recovered"))
    and (.phase == "migration-failed" or .phase == "migration-uncertain"
      or (.phase | startswith("migration-recovery-")) or .phase == "migration-recovered")
    and .candidate.artifact == $candidate
    and (.migrationExecution.status == "failed" or .migrationExecution.status == "uncertain")
    and (.migrationExecution.transitions | type == "array" and length > 0)
    and .migrationExecution.currentIndex < (.migrationExecution.transitions | length)
    and (.migrationResult == null)
    and (.postCheckDisposition == null)
    and ((.phase == "migration-recovery-failed"
      and .migrationRecovery.status == "failed" and (.migrationRecovery.safeToRetry | type) == "boolean")
      or ((.phase | startswith("migration-recovery-"))
        and .phase != "migration-recovery-failed"
        and (.migrationRecovery.status == "approved"
          or .migrationRecovery.status == "in-progress"))
      or .phase == "migration-failed" or .phase == "migration-uncertain"
      or (.phase == "migration-recovered" and .migrationRecovery.status == "verified"))
    and .backupVerification.backupId == $expected
    and (.backupVerification.status == "verified-upload"
      or .backupVerification.status == "verified-unchanged")
  ' "$snapshot/backup-state.json" > /dev/null \
    || production_fail "recovery is limited to this failed step-6 attempt before reopening and requires its verified complete backup"
  if [[ $state_phase == migration-recovered ]]; then
    release_require_recovery_lease_phase migration-recovered
  elif [[ $state_phase == migration-recovery-failed ]]; then
    release_require_recovery_lease_phase migration-recovery-failed
  elif [[ $state_phase == migration-recovery-* ]]; then
    release_require_recovery_lease_phase "$state_phase"
  else
    release_require_lease_phase migration-failed migration-uncertain
  fi
  release_migration_claim_acquire
  release_migration_load_metadata "$candidate"
  release_migration_load_jobs true
  jq -e '
    all(.items[];
      if .spec.suspend == true then (.status.active // 0) == 0
      else
        (.status.active // 0) == 0
        and any(.status.conditions[]?;
          (.type == "Failed" or .type == "Complete") and .status == "True")
      end)
  ' "$work/migration-jobs.json" > /dev/null \
    || production_fail "migration Jobs must be suspended or terminal with no active workers before recovery"
  release_migration_assert_no_storage_pods
  if [[ $state_phase == migration-recovery-failed ]]; then
    restore_guard_validate_expired
    restore_workers_terminated "$work/migration-pods.json" "$restore_expired_guard_uid" \
      || production_fail "failed recovery retry requires every other worker to have terminated"
  fi
  for job in $(jq -r '.migrationExecution.transitions[].job' "$snapshot/backup-state.json" | sort -u); do
    current=$(release_migration_find_job "$job" 2> /dev/null || true)
    [[ -z $current ]] && continue
    [[ $(jq -r '(.status.active // 0)' <<< "$current") == 0 ]] \
      || production_fail "migration Job $job may still be running; do not clear storage"
  done
  [[ -f $3 && -f $4 ]] \
    || production_fail "recovery requires the verified complete backup manifest and archive"
  restore_run "$3" "$4" "$expected" "$snapshot" "$confirmation" migration-recovery "$candidate"
}

release_migration_validate_live_inventory() {
  local saved=$1 candidate_rendered=$2 candidate_projects=$3 provenance
  local previous_rendered="$work/recovery-previous-rendered.json"
  local live="$work/recovery-live-inventory.json"
  provenance=$(jq -er --slurpfile config "$work/config.json" '
    if .phase == "migration-failed" or .phase == "migration-uncertain" then
      "candidate"
    elif .phase == "migration-recovered" and .migrationRecovery.status == "verified" then
      "previous"
    else
      . as $state | .migrationRecovery as $recovery |
      ($recovery.phase // "") as $phase |
      ($recovery.attemptNumber // 0) as $attempt |
      if (($state.phase == "migration-recovery-failed" and $recovery.status == "failed")
          or ($state.phase == ("migration-recovery-" + $phase)
            and ($recovery.status == "approved" or $recovery.status == "in-progress"))
          or ($state.phase == "migration-recovery-import-complete"
            and $recovery.status == "in-progress"
            and ($phase | startswith("import-"))
            and $recovery.importStatus == "complete"
            and ($recovery.importCompletedAt | type == "string" and length > 0)
            and $recovery.leaseTransition.from == ("migration-recovery-" + $phase)
            and $recovery.leaseTransition.to == $state.phase))
        and ($attempt | type == "number" and floor == . and . > 0) then
        if ($phase | startswith("import-")) then
          if ($config[0].volumes | has($phase | ltrimstr("import-"))) then "previous"
          else error("unknown import phase") end
        elif (["rebuilding","projection-refresh","projections-ready","verifying-reads"] | index($phase)) != null then
          "previous"
        elif $phase == "installing-stopped-workloads" then
          if $recovery.inventoryRelease == "previous" then "previous"
          else error("stopped workload installation may be partial") end
        elif (["preflight","preparing-target","installing-barrier",
          "preflighting-previous-release-images","clearing-application-data"] | index($phase)) != null then
          if $recovery.inventoryRelease == "candidate" or $recovery.inventoryRelease == "previous"
          then $recovery.inventoryRelease
          elif $recovery.inventoryRelease == null and $attempt == 1
            and ($recovery.attempts | type == "array" and length == 1)
            and $recovery.attempts[0].number == 1
            and $phase != "preparing-target" then "candidate"
          else error("recovery inventory provenance is unavailable") end
        else error("unknown recovery phase") end
      else error("recovery phase is inconsistent") end
    end
  ' "$saved") || {
    printf 'production: retained recovery phase does not prove which workload inventory is installed; keep storage unchanged\n' >&2
    return 1
  }
  yq -o=json -I=0 'select(.kind == "Deployment")' "$work/rendered.yml" \
    | jq -s '.' > "$previous_rendered" || return 1
  kube get deployments -o json > "$live" || return 1
  jq -en --arg provenance "$provenance" --slurpfile state "$saved" \
    --slurpfile live "$live" --slurpfile previous "$previous_rendered" \
    --slurpfile candidate "$candidate_rendered" \
    --slurpfile previousProjects "$work/projects.jsonl" --slurpfile candidateProjects "$candidate_projects" '
    def names: map(.metadata.name) | sort;
    def validgroup: . as $g | ["foundation","backend","gateway","projection"] | index($g) != null;
    def group: .metadata.labels["recipe-db.io/startup-group"];
    def mode($projects):
      [$projects[] | select(.category == "frontend" or .category == "api" or .category == "backend")] as $apps |
      if ($apps | length) > 0 and all($apps[]; has("startupGroup") | not) then "legacy"
      elif ($apps | length) > 0 and all($apps[]; .startupGroup | validgroup) then "grouped"
      else "invalid" end;
    def validrender($rendered; $projects; $release):
      [$projects[] | select(.category == "frontend" or .category == "api" or .category == "backend")] as $apps |
      mode($projects) as $mode |
      ($rendered | type == "array" and length > 0) and
      ([$rendered[].metadata.name] | unique | length) == ($rendered | length) and
      ([$apps[].name] | unique | length) == ($apps | length) and
      all($apps[]; . as $p | any($rendered[]; .metadata.name == $p.name
        and (if $mode == "grouped" then group == $p.startupGroup else true end))) and
      all($rendered[]; .spec.template.metadata.annotations["recipe-db/release"] == $release
        and (if $mode == "grouped" then group | validgroup
          elif $mode == "legacy" then
            .metadata.name as $name | if any($apps[]; .name == $name) then group == null else true end
          else false end));
    def matching($expected; $projects; $actual):
      mode($projects) as $mode |
      all($expected[]; . as $e |
        [$actual[] | select(.metadata.name == $e.metadata.name)] as $matches |
        ($matches | length) == 1 and
        $matches[0].metadata.labels["app.kubernetes.io/part-of"] == "recipe-db" and
        $matches[0].metadata.deletionTimestamp == null and
        $matches[0].spec.template.metadata.annotations["recipe-db/release"] ==
          $e.spec.template.metadata.annotations["recipe-db/release"] and
        (if $mode == "grouped" then ($matches[0] | group) == ($e | group)
         elif any($projects[]; .name == $e.metadata.name and
           (.category == "frontend" or .category == "api" or .category == "backend"))
         then ($matches[0] | group) == null
         else (($matches[0] | group) == null or ($matches[0] | group) == ($e | group)) end));
    def application: select(.metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics");
    $state[0] as $s | [$live[0].items[] | application] as $actual |
    [$previous[0][] | application] as $old | [$candidate[0][] | application] as $new |
    validrender($old; $previousProjects; $s.source.artifact) and
    validrender($new; $candidateProjects; $s.candidate.artifact) and
    ([$s.priorWorkloads[].name] | sort) == ($old | names) and
    ([$s.candidate.workloads[].name] | sort) == ($new | names) and
    ([$s.priorWorkloads[].name] | unique | length) == ($s.priorWorkloads | length) and
    ([$s.candidate.workloads[].name] | unique | length) == ($s.candidate.workloads | length) and
    all($s.priorWorkloads[]; .release == $s.source.artifact) and
    ($actual | type == "array") and
    ([$actual[].metadata.name] | unique | length) == ($actual | length) and
    if $provenance == "previous" then
      ($actual | names) == ($old | names) and matching($old; $previousProjects; $actual)
    else
      [$old[] | select(.metadata.name as $name | any($new[]; .metadata.name == $name) | not)] as $oldOnly |
      ($actual | names) == (($new + $oldOnly) | names) and
      matching($new; $candidateProjects; $actual) and matching($oldOnly; $previousProjects; $actual)
    end
  ' > /dev/null || {
    printf 'production: live recovery workload membership, release or startup groups differ from the retained phase; keep storage unchanged\n' >&2
    return 1
  }
  recovery_inventory_release=$provenance
}

release_recovery_remove_candidate_only_deployments() {
  local entry name action=${1:-delete}
  [[ $action == delete || $action == validate-only ]] || return 1
  kube get deployments -o json > "$work/recovery-cleanup-deployments.json" \
    || production_fail "cannot inspect candidate-only recovery workloads"
  jq -e --slurpfile state "$snapshot/backup-state.json" '
    [$state[0].priorWorkloads[].name] as $previous |
    [.items[] | select(.metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics") |
      select(.metadata.name as $name | $previous | index($name) | not)] as $extra |
    all($extra[]; . as $deployment |
      any($state[0].candidate.workloads[]; .name == $deployment.metadata.name)
      and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
      and .spec.template.metadata.annotations["recipe-db/release"] == $state[0].candidate.artifact
      and .metadata.deletionTimestamp == null
      and (.metadata.uid | type == "string" and length > 0)
      and (.metadata.resourceVersion | type == "string" and length > 0)
      and (.spec.replicas // 1) == 0
      and (.status.replicas // 0) == 0
      and (.status.readyReplicas // 0) == 0)
  ' "$work/recovery-cleanup-deployments.json" > /dev/null \
    || production_fail "candidate-only recovery workloads are unowned, changed or still running; keep access blocked"
  jq -c --slurpfile state "$snapshot/backup-state.json" '
    [$state[0].priorWorkloads[].name] as $previous |
    .items[] | select(.metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics") |
    select(.metadata.name as $name | $previous | index($name) | not)
  ' "$work/recovery-cleanup-deployments.json" > "$work/recovery-cleanup-deployments.jsonl"
  while IFS= read -r entry; do
    name=$(jq -er .metadata.name <<< "$entry")
    backup_wait_pods_gone "$name" \
      || production_fail "candidate-only recovery workers remain; keep access blocked"
    [[ $action != validate-only ]] || continue
    jq '{apiVersion:"v1",kind:"DeleteOptions",
      preconditions:{uid:.metadata.uid,resourceVersion:.metadata.resourceVersion}}' \
      <<< "$entry" > "$work/recovery-cleanup-delete.json"
    kube delete --raw "/apis/apps/v1/namespaces/$namespace/deployments/$name" \
      -f "$work/recovery-cleanup-delete.json" > /dev/null \
      || production_fail "candidate-only recovery workload changed before deletion; keep access blocked"
    kube wait --for=delete "deployment/$name" "--timeout=${timeout}s" > /dev/null \
      || production_fail "candidate-only recovery workload did not disappear; keep access blocked"
  done < "$work/recovery-cleanup-deployments.jsonl"
}

release_recovery_verify_preopen() {
  local previous=$1 current
  restore_verify_installed_public_barrier || return 1
  current=$(cluster_operation_lock_status) || return 1
  jq -e --arg holder "$backup_id" --arg release "$previous" '
    .spec.holderIdentity == $holder
    and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and .metadata.annotations["recipe-db/operation"] == "backup"
    and .metadata.annotations["recipe-db/release"] == $release
    and .metadata.annotations["recipe-db/phase"] == "migration-reopening"
  ' <<< "$current" > /dev/null || return 1
  kube get deployments -o json > "$work/recovery-preopen-deployments.json" || return 1
  backup_validate_startup_inventory "$work/recovery-preopen-deployments.json" "$previous" || return 1
  backup_verify_recovered_workloads "$(jq -c '[.[] | .name]' "$work/prior-workloads.json")" \
    backup "$work/recovery-preopen-deployments.json" || return 1
  kube --namespace kube-system get secret recipe-db-routes -o json \
    > "$work/recovery-preopen-barrier.json" || return 1
  jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and (.data["routes.yml"] | type == "string")' \
    "$work/recovery-preopen-barrier.json" > /dev/null || return 1
  jq -er '.data["routes.yml"] | @base64d' "$work/recovery-preopen-barrier.json" \
    > "$work/recovery-preopen-barrier.yml" || return 1
  restore_validate_public_barrier "$work/recovery-preopen-barrier.yml"
}

release_recovery_reopen() {
  local previous=$2 confirmation=$3 revision replicas
  release_load_operation "$1" "$previous" true
  [[ $previous == "$(jq -er .source.artifact "$snapshot/backup-state.json")" ]] \
    || production_fail "recovery can reopen only the matching previous immutable release"
  revision=$(jq -er .source.revision "$snapshot/backup-state.json")
  if release_recovery_is_reopened; then
    [[ $confirmation == "OPEN-RECOVERY-$backup_id-$revision" ]] \
      || production_fail "reopening requires OPEN-RECOVERY-<backup-id>-<previous-release-revision> confirmation"
    release_migration_claim_acquire
    release_load_operation "$1" "$previous" true
    release_recovery_is_reopened \
      || production_fail "durable reopened recovery state changed while claiming closeout"
    release_recovery_validate_closeout
    release_recovery_closeout_ownership
    printf 'production: already reopened recovery ownership reconciled; no application or storage changes were made\n'
    return
  fi
  jq -e --arg previous "$previous" '
    ((.status == "recovered" and .phase == "migration-recovered")
      or (.status == "recovery-required" and .phase == "migration-reopen-failed"))
    and .migrationRecovery.status == "verified"
    and .migrationRecovery.readChecks.status == "passed"
    and .migrationRecovery.candidateAborted == true
    and .migrationRecovery.previousRelease == $previous
  ' "$snapshot/backup-state.json" > /dev/null \
    || production_fail "reopening requires a verified complete recovery with passed read-only checks and the candidate aborted"
  release_require_reopen_lease_phase
  [[ $confirmation == "OPEN-RECOVERY-$backup_id-$revision" ]] \
    || production_fail "reopening requires OPEN-RECOVERY-<backup-id>-<previous-release-revision> confirmation"
  release_migration_claim_acquire
  release_load_operation "$1" "$previous"
  jq -e '.migrationRecovery.status == "verified"
    and .migrationRecovery.readChecks.status == "passed"
    and ((.status == "recovered" and .phase == "migration-recovered")
      or (.status == "recovery-required" and .phase == "migration-reopen-failed"))' \
    "$snapshot/backup-state.json" > /dev/null \
    || production_fail "recovery state changed while acquiring the reopening claim"
  release_require_reopen_lease_phase
  restore_guard_assert_absent
  production_secrets
  restore_validate_migration_secrets
  kube --namespace kube-system get secret recipe-db-routes -o json \
    > "$work/recovery-existing-barrier.json" \
    || production_fail "cannot inspect the retained recovery access barrier"
  jq -er '.data["routes.yml"] | @base64d' "$work/recovery-existing-barrier.json" \
    > "$work/recovery-existing-barrier.yml" \
    || production_fail "recovery access barrier has no readable route configuration"
  jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and (.data["routes.yml"] | type == "string")' \
    "$work/recovery-existing-barrier.json" > /dev/null \
    || production_fail "recovery access barrier is missing or has drifted; do not reopen"
  restore_validate_public_barrier "$work/recovery-existing-barrier.yml" \
    || production_fail "recovery access barrier is missing or has drifted; do not reopen"
  render
  routes
  annotate_credentials
  yq 'select(.metadata.namespace == "kube-system")' \
    "$work/rendered.yml" > "$work/infrastructure.yml"
  kube get deployments -o json > "$work/recovery-deployments.json" \
    || production_fail "cannot inspect previous-release workloads before reopening"
  backup_validate_workload_images "$work/recovery-deployments.json" \
    || production_fail "restored workloads no longer match the previous immutable release"
  jq -e --slurpfile state "$snapshot/backup-state.json" '
    . as $actual |
    all($state[0].priorWorkloads[]; . as $expected |
      any($actual.items[]; .metadata.name == $expected.name
        and .spec.template.metadata.annotations["recipe-db/release"] == $expected.release
        and (.spec.replicas // 0) == $expected.replicas
        and (.status.readyReplicas // 0) == $expected.replicas))
    and any(.items[]; .metadata.name == "graphql"
      and any(.spec.template.spec.containers[]; .name == "graphql"
        and any(.env[]?; .name == "MODE" and .value == "backup")))
  ' "$work/recovery-deployments.json" > /dev/null \
    || production_fail "previous release is not ready behind the access barrier"
  release_mutation_started=true
  release_recovery_remove_candidate_only_deployments
  release_recovery_reopen_started=true
  release_recovery_state_write recovery-required migration-reopening \
    "$(jq -cn --arg startedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{publicAccessMayHaveOpenedAt:$startedAt,
        migrationRecovery:{status:"reopening",phase:"reopening",reopeningStartedAt:$startedAt}}')" \
    || production_fail "could not persist the reopening phase"
  replicas=$(jq -er '.[] | select(.name == "graphql") | .replicas' \
    "$work/prior-workloads.json") \
    || production_fail "retained release state has no GraphQL replica count"
  release_recovery_verify_preopen "$previous" \
    || production_fail "previous release, recovery barrier or Lease changed before reopening; retain recovery ownership"
  kube set env deployment/graphql MODE=production --containers=graphql > /dev/null \
    || production_fail "previous-release GraphQL could not leave backup mode; recovery barrier and Lease remain"
  kube scale deployment/graphql "--replicas=$replicas" > /dev/null \
    || production_fail "previous-release GraphQL could not be scaled for reopening; recovery barrier and Lease remain"
  kube rollout status deployment/graphql --timeout="${timeout}s" \
    || production_fail "previous-release GraphQL did not become ready; recovery barrier and Lease remain"
  kube --namespace kube-system patch service recipe-db-internal --type=strategic \
    -p '{"spec":{"ports":[{"port":80,"targetPort":8000}]}}' > /dev/null \
    || production_fail "normal ingress could not be restored; recovery barrier and Lease remain"
  if ! {
    kube --namespace kube-system create secret generic recipe-db-routes \
      "--from-file=routes.yml=$work/routes.yml" --dry-run=client -o json \
      | jq '.metadata.labels["app.kubernetes.io/part-of"]="recipe-db"' \
      | kube --namespace kube-system apply -f - > /dev/null
  } 2> "$work/recovery-route-error"; then
    production_fail "previous release is ready but public route reopening failed; barrier and Lease are retained"
  fi
  apply_kubernetes_routes \
    || production_fail "previous-release Kubernetes Traefik routes could not be restored; barrier and Lease are retained"
  apply_acme_contact
  kube --namespace kube-system apply -f "$work/infrastructure.yml" > /dev/null \
    || production_fail "previous release ingress configuration could not be restored; barrier and Lease are retained"
  restore_open_public_ingress \
    || production_fail "previous release ingress did not reconcile with Helm; barrier and Lease are retained"
  wait_traefik \
    || production_fail "public recovery routes could not be verified; access barrier and Lease are retained"
  guard_ingress_service \
    || production_fail "public recovery ingress did not converge safely; access barrier and Lease are retained"
  restore_reload_public_routes "$work/routes.yml" \
    || production_fail "public recovery routes could not reload or converge; access barrier and Lease are retained"
  release_recovery_state_write recovered migration-reopened \
    "$(jq -cn --arg reopenedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{migrationRecovery:{status:"reopened",phase:"reopened",reopenedAt:$reopenedAt}}')" \
    || production_fail "application reopened but the recovery result could not be persisted"
  release_recovery_reopen_started=false
  release_recovery_closeout_ownership
  printf 'production: previous release reopened by operator approval; candidate remains aborted and release state is retained at %s/backup-state.json\n' \
    "$snapshot"
}

release_recovery_is_reopened() {
  jq -e '.status == "recovered" and .phase == "migration-reopened"
    and .migrationRecovery.status == "reopened" and .migrationRecovery.phase == "reopened"
    and .migrationRecovery.readChecks.status == "passed"
    and .migrationRecovery.candidateAborted == true
    and .migrationRecovery.backupId == .backupId
    and (.candidate.artifact | type == "string"
      and test("^ghcr[.]io/dhhyi/recipe-db-releases@sha256:[0-9a-f]{64}$"))
    and (.candidate.revision | type == "string" and test("^[0-9a-f]{40}$"))
    and .migrationRecovery.abortedCandidate == .candidate.artifact
    and .migrationRecovery.previousRelease == .source.artifact
    and .migrationRecovery.previousRevision == .source.revision
    and (.migrationRecovery.reopenedAt | type == "string" and length > 0)
    and (.publicAccessMayHaveOpenedAt | type == "string" and length > 0)
    and (.migrationRecovery.ownershipReleasedAt == null
      or (.migrationRecovery.ownershipReleasedAt | type == "string" and length > 0))
    and (.source.revision | type == "string" and test("^[0-9a-f]{40}$"))' \
    "$snapshot/backup-state.json" > /dev/null
}

release_recovery_validate_closeout() {
  restore_guard_assert_absent
  production_secrets
  restore_validate_migration_secrets
  kube get secret recipe-db-runtime -o json > "$work/closeout-runtime.json" \
    || production_fail "cannot inspect already reopened credentials"
  jq -e --slurpfile retained "$snapshot.previous-runtime-secret.json" '
    .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db" and .data == $retained[0].data' \
    "$work/closeout-runtime.json" > /dev/null \
    || production_fail "already reopened credentials differ from the previous release"
  application_project_metadata_to_jsonl "$release_root" "$work/closeout-projects.jsonl"
  render
  routes
  annotate_credentials
  yq -o=json -I=0 'select(.kind == "Deployment")' "$work/rendered.yml" \
    | jq -s '.' > "$work/closeout-expected-deployments.json"
  kube get deployments -o json > "$work/closeout-deployments.json" \
    || production_fail "cannot inspect already reopened workloads"
  backup_validate_workload_images "$work/closeout-deployments.json" \
    || production_fail "already reopened workload images differ from the previous release"
  jq -e --slurpfile state "$snapshot/backup-state.json" \
    --slurpfile projects "$work/closeout-projects.jsonl" \
    --slurpfile expected "$work/closeout-expected-deployments.json" '
    . as $actual |
    ([.items[].metadata.name | select(. != "prometheus" and . != "grafana" and . != "kube-state-metrics")] | sort) ==
      ([$expected[0][].metadata.name | select(. != "prometheus" and . != "grafana" and . != "kube-state-metrics")] | sort)
    and all(.items[] | select(.metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics");
      .metadata.deletionTimestamp == null
      and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
      and .spec.template.metadata.annotations["recipe-db/release"] == $state[0].source.artifact
      and (.status.readyReplicas // 0) == (.spec.replicas // 0))
    and all($state[0].priorWorkloads[]; . as $expected |
      any($actual.items[]; .metadata.name == $expected.name
        and (.spec.replicas // 0) == $expected.replicas
        and (.status.readyReplicas // 0) == $expected.replicas))
    and any(.items[]; .metadata.name == "graphql" and (.spec.replicas // 0) > 0
      and any(.spec.template.spec.containers[]; .name == "graphql"
        and [.env[]? | select(.name == "MODE") | .value] == ["production"]))
    and all($projects[] | select(.category == "api" or .category == "backend"); . as $project |
      any($actual.items[]; .metadata.name == $project.name
        and [.spec.template.spec.containers[] | select(.name == $project.name) |
          .env[]? | select(.name == "MODE") | .value] == ["production"]))
  ' "$work/closeout-deployments.json" > /dev/null \
    || production_fail "already reopened previous production workloads are not compatible and ready"
  kube --namespace kube-system get secret recipe-db-routes -o json > "$work/closeout-routes.json" \
    || production_fail "cannot inspect already reopened routes"
  jq -e --slurpfile expected "$work/routes.yml" '
    .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and (.data["routes.yml"] | @base64d | fromjson) == $expected[0]' \
    "$work/closeout-routes.json" > /dev/null \
    || production_fail "already reopened public routes differ from the previous release"
  kube --namespace kube-system get service recipe-db-internal -o json > "$work/closeout-internal.json" \
    || production_fail "cannot inspect already reopened internal ingress"
  jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and any(.spec.ports[]; .port == 80 and .targetPort == 8000)' \
    "$work/closeout-internal.json" > /dev/null \
    || production_fail "already reopened internal ingress is not in production"
  wait_traefik || production_fail "already reopened ingress configuration is not ready"
  restore_forward deployment/traefik 3000 "$work/closeout-route-forward.log" \
    > "$work/closeout-route-port" || production_fail "cannot inspect already reopened route convergence"
  restore_graphql_port=$(cat "$work/closeout-route-port")
  restore_wait_public_routes "$work/routes.yml" \
    || production_fail "already reopened public routes have not converged"
}

release_recovery_closeout_ownership() {
  local current
  release_recovery_is_reopened || production_fail "ownership closeout requires fully durable reopened recovery"
  current=$(cluster_operation_lock_status) || production_fail "cannot inspect terminal recovery Lease"
  if [[ -n $current ]]; then
    jq -e --arg holder "$backup_id" --slurpfile state "$snapshot/backup-state.json" '
      .spec.holderIdentity == $holder
      and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
      and .metadata.annotations["recipe-db/operation"] == "backup"
      and .metadata.annotations["recipe-db/release"] == $state[0].source.artifact
      and .metadata.annotations["recipe-db/phase"] == "migration-reopened"' \
      <<< "$current" > /dev/null || production_fail "terminal recovery Lease identity or phase changed"
    cluster_operation_lock_delete "$current" \
      || production_fail "application already reopened; terminal recovery Lease could not be safely released"
  fi
  locked=false
  retain_lock=false
  # Do not let the uploader archive recovery state while an abandoned command claim can remain.
  release_migration_release_claim \
    || production_fail "application reopened, but terminal command ownership could not be released"
  release_state_write recovered migration-reopened \
    "$(jq -cn --arg releasedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{migrationRecovery:{ownershipReleasedAt:$releasedAt}}')" \
    || production_fail "application reopened and ownership released, but backup closeout could not be recorded"
}

release_migration_require_staged() {
  local candidate=$1 allow_backup_graphql=${2:-false}
  [[ $(jq -r '.status + "/" + .phase' "$snapshot/backup-state.json") == "candidate-staged/candidate-staged" ||
  $(jq -r '.status + "/" + .phase' "$snapshot/backup-state.json") == "recovery-required/migration-failed" ||
  $(jq -r '.status + "/" + .phase' "$snapshot/backup-state.json") == "recovery-required/migration-uncertain" ]] \
    || production_fail "migration commands require a staged candidate with stopped workloads"
  jq -e '.migrationResult == null or .migrationResult.artifact != null' \
    "$snapshot/backup-state.json" > /dev/null \
    || production_fail "migration state is malformed"
  release_assert_candidate "$candidate"
  release_assert_staged_workloads "$allow_backup_graphql"
  release_require_lease_phase candidate-staged migration-planned migration-activation-intent \
    migration-running migration-transition-recorded migration-succeeded no-migration-required \
    migration-failed migration-uncertain migration-result-recorded
}

release_migration_load_metadata() {
  local candidate=$1
  # TODO remove storageVersion.value compatibility after historical release metadata is retired.
  jq -e '(.schemaVersion == 2 or .schemaVersion == 3) and (.migrations | type == "array")' \
    "$work/pulled/release.json" > /dev/null \
    || production_fail "migration execution requires schema-2 or schema-3 candidate metadata; missing migration metadata cannot prove no work is required"
  project_metadata_to_jsonl "$release_root" "$work/migration-projects.jsonl" \
    || production_fail "candidate storage-version requirements cannot be read from its pinned source"
  jq -s -e '
    [.[] | select(.backupRole == "authoritative-read-only" or .backupRole == "cleanup-participant")] as $owners
    | ($owners | length) > 0
      and all($owners[];
        ((if (.storageVersion | type) == "object"
          then .storageVersion.value else .storageVersion end)
          | type == "number" and floor == . and . > 0)
        and (.name | type == "string" and test("^[a-z][a-z0-9-]*$")))
      and ([$owners[].name] | unique | length) == ($owners | length)
  ' "$work/migration-projects.jsonl" > /dev/null \
    || production_fail "candidate is missing a valid storage-version requirement for a stateful service"
  jq -cs '
    [.[] | select(.backupRole == "authoritative-read-only" or .backupRole == "cleanup-participant")
      | {service:.name,role:.backupRole,
         requiredVersion:(if (.storageVersion | type) == "object"
           then .storageVersion.value else .storageVersion end)}]
    | sort_by(.service)
  ' "$work/migration-projects.jsonl" > "$work/migration-owners.json"
  [[ -s $work/migration-owners.json ]] \
    || production_fail "candidate has no declared stateful storage owners"
}

release_migration_assert_no_storage_pods() {
  kube get pods -o json > "$work/migration-pods.json" \
    || production_fail "cannot inspect storage mounts before migration access"
  jq -e --slurpfile owners "$work/migration-owners.json" '
    all(.items[];
      all(.spec.volumes[]?;
        .persistentVolumeClaim.claimName as $claim
        | any($owners[0][]; .service == $claim) | not))
  ' "$work/migration-pods.json" > /dev/null \
    || production_fail "a worker still mounts service storage; refuse inspection or migration access"
}

release_migration_read_version() {
  local service=$1 pod output probe_error='' created=false
  pod="migration-version-$$-$RANDOM"
  # shellcheck disable=SC2016
  local probe_command='
    if [ -L /data/storage-version ]; then echo "invalid storage-version marker" >&2; exit 2; fi
    if [ ! -e /data/storage-version ]; then printf "MISSING\n"; exit 0; fi
    if [ ! -f /data/storage-version ]; then echo "invalid storage-version marker" >&2; exit 2; fi
    version=$(cat /data/storage-version)
    [ "$(wc -l < /data/storage-version)" -eq 1 ] || { echo "invalid storage-version marker" >&2; exit 2; }
    case "$version" in ""|0|0*|*[!0-9]*) echo "invalid storage-version marker" >&2; exit 2 ;; esac
    printf "%s\n" "$version"
  '
  jq -n --arg name "$pod" --arg namespace "$namespace" --arg service "$service" \
    --arg image "$(jq -r '.infrastructure.maintenance' "$work/config.json")" \
    --arg command "$probe_command" --argjson deadline "$timeout" \
    --argjson resources "$(jq -c '.resources' "$work/config.json")" '
    {
      apiVersion:"v1",kind:"Pod",
      metadata:{name:$name,namespace:$namespace,
        labels:{"app.kubernetes.io/part-of":"recipe-db","app.kubernetes.io/name":"migration-inspection"}},
      spec:{
        restartPolicy:"Never",activeDeadlineSeconds:$deadline,automountServiceAccountToken:false,
        containers:[{name:"inspect-version",image:$image,imagePullPolicy:"IfNotPresent",
          command:["/bin/sh","-ec",$command],resources:$resources,
          volumeMounts:[{name:"data",mountPath:"/data",readOnly:true}],
          securityContext:{readOnlyRootFilesystem:true}}],
        volumes:[{name:"data",persistentVolumeClaim:{claimName:$service,readOnly:true}}]
      }
    }' > "$work/migration-version-pod.json"
  release_migration_assert_no_storage_pods
  if ! kube create -f "$work/migration-version-pod.json" > /dev/null; then
    printf 'production: could not create read-only storage-version inspection Pod for %s\n' "$service" >&2
    release_migration_safe_inspection
    return 1
  fi
  created=true
  if ! kube wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$pod" \
    --timeout="${timeout}s" > /dev/null; then
    probe_error="read-only storage-version probe failed or timed out for $service"
  else
    output=$(kube logs "$pod" 2> "$work/migration-version-logs-error") \
      || probe_error="could not read the private storage-version probe result for $service"
  fi
  if $created; then
    kube delete pod "$pod" --wait=true --timeout="${timeout}s" > /dev/null \
      || probe_error="could not terminate the storage-version inspection Pod for $service"
    backup_wait_pod_gone "$pod" \
      || probe_error="storage-version inspection Pod for $service may still mount storage"
  fi
  if [[ -n $probe_error ]]; then
    printf 'production: %s\n' "$probe_error" >&2
    release_migration_safe_inspection
    return 1
  fi
  if [[ $output == MISSING ]]; then
    printf 'production: %s storage has no version marker; no-migration outcome is not established\n' "$service" >&2
    release_migration_safe_inspection
    return 1
  fi
  [[ $output =~ ^[1-9][0-9]*$ ]] || {
    printf 'production: %s storage-version marker is malformed or unreadable\n' "$service" >&2
    release_migration_safe_inspection
    return 1
  }
  printf '%s\n' "$output"
}

release_migration_read_versions() {
  local service version
  : > "$work/migration-versions.jsonl"
  while IFS= read -r service; do
    version=$(release_migration_read_version "$service") \
      || production_fail "could not safely inspect actual storage version for $service"
    jq -cn --arg service "$service" --argjson version "$version" \
      '{service:$service,currentVersion:$version}' >> "$work/migration-versions.jsonl"
  done < <(jq -r '.[].service' "$work/migration-owners.json")
  jq -s '.' "$work/migration-versions.jsonl" > "$work/migration-versions.json"
}

release_migration_load_jobs() {
  local migration name matches allow_missing=${1:-false} jobs_file=${2:-}
  if [[ -n $jobs_file ]]; then
    cp -- "$jobs_file" "$work/migration-jobs.json" \
      || production_fail "cannot prepare candidate migration Jobs"
  else
    kube get jobs -l "recipe-db/revision=$revision,recipe-db/migration=staged" -o json \
      > "$work/migration-jobs.json" \
      || production_fail "cannot inspect staged candidate migration Jobs"
  fi
  while IFS= read -r migration; do
    name="migration-${revision:0:12}-$(jq -r '.image[-40:]' <<< "$migration")"
    matches=$(jq -c --arg name "$name" '[.items[] | select(.metadata.name == $name)]' \
      "$work/migration-jobs.json")
    if [[ $(jq 'length' <<< "$matches") == 0 && $allow_missing == true ]]; then
      continue
    fi
    jq -e --arg name "$name" --arg artifact "$artifact" --arg revision "$revision" \
      --arg namespace "$namespace" --argjson migration "$migration" \
      --argjson resources "$(jq -c '.resources' "$work/config.json")" '
      def expected_labels: {
        "app.kubernetes.io/part-of":"recipe-db",
        "app.kubernetes.io/name":"migration",
        "recipe-db/migration":"staged",
        "recipe-db/revision":$revision
      };
      def generated_job_selector:
        . as $job
        | ($job.metadata.uid | type == "string" and length > 0) as $has_uid
        | (.spec.selector.matchLabels // {}) as $selector
        | ($has_uid and ($selector | type == "object" and length > 0)
          and (all($selector | to_entries[];
            ((.key == "batch.kubernetes.io/controller-uid" or .key == "controller-uid")
              and .value == $job.metadata.uid)
            or ((.key == "batch.kubernetes.io/job-name" or .key == "job-name")
              and .value == $job.metadata.name)))
          and any($selector | keys[];
            . == "batch.kubernetes.io/controller-uid" or . == "controller-uid")
          and all($selector | to_entries[];
            .value == $job.spec.template.metadata.labels[.key]));
      def normalized_spec:
        del(.suspend,.selector,.parallelism,.completions,.completionMode,.manualSelector,
          .podReplacementPolicy)
        | .template.metadata.labels |= del(
            ."batch.kubernetes.io/controller-uid",
            ."batch.kubernetes.io/job-name",
            ."controller-uid",
            ."job-name"
          )
        | .template.spec |= del(
            .serviceAccountName,.dnsPolicy,.schedulerName,
            .terminationGracePeriodSeconds,.enableServiceLinks,.securityContext
          )
        | .template.spec.containers |= map(del(
            .imagePullPolicy,.terminationMessagePath,.terminationMessagePolicy
          ));
      length == 1
      and .[0].metadata.name == $name
      and .[0].metadata.namespace == $namespace
      and .[0].metadata.labels == expected_labels
      and .[0].metadata.annotations == {
        "recipe-db/release":$artifact,
        "recipe-db/revision":$revision,
        "recipe-db/migration-service":$migration.service,
        "recipe-db/migration-from-version":($migration.fromVersion | tostring),
        "recipe-db/migration-to-version":($migration.toVersion | tostring)
      }
      and (.[0] | generated_job_selector)
      and .[0].spec.activeDeadlineSeconds == $migration.timeoutSeconds
      and .[0].spec.backoffLimit == 0
      and ((.[0].spec.parallelism // 1) == 1)
      and ((.[0].spec.completions // 1) == 1)
      and ((.[0].spec.completionMode // "NonIndexed") == "NonIndexed")
      and ((.[0].spec.manualSelector // false) == false)
      and (.[0].spec.podReplacementPolicy == null
        or .[0].spec.podReplacementPolicy == "TerminatingOrFailed"
        or .[0].spec.podReplacementPolicy == "Failed")
      and (. [0].spec.suspend == true or .[0].spec.suspend == false)
      and (. [0].spec.template.spec.serviceAccountName == null
        or .[0].spec.template.spec.serviceAccountName == "default")
      and (. [0].spec.template.spec.dnsPolicy == null
        or .[0].spec.template.spec.dnsPolicy == "ClusterFirst")
      and (. [0].spec.template.spec.schedulerName == null
        or .[0].spec.template.spec.schedulerName == "default-scheduler")
      and (. [0].spec.template.spec.terminationGracePeriodSeconds == null
        or .[0].spec.template.spec.terminationGracePeriodSeconds == 30)
      and (. [0].spec.template.spec.enableServiceLinks == null
        or .[0].spec.template.spec.enableServiceLinks == true)
      and (. [0].spec.template.spec.securityContext == null
        or .[0].spec.template.spec.securityContext == {})
      and all(. [0].spec.template.spec.containers[];
        (.imagePullPolicy == null or .imagePullPolicy == "IfNotPresent")
        and (.terminationMessagePath == null or .terminationMessagePath == "/dev/termination-log")
        and (.terminationMessagePolicy == null or .terminationMessagePolicy == "File"))
      and (.[0].spec | normalized_spec) == {
        activeDeadlineSeconds:$migration.timeoutSeconds,
        backoffLimit:0,
        template:{
          metadata:{labels:expected_labels},
          spec:{
            restartPolicy:"Never",
            automountServiceAccountToken:false,
            containers:[{
              name:"migration",image:$migration.image,resources:$resources,
              volumeMounts:[{name:"data",mountPath:"/data"}]
            }],
            volumes:[{name:"data",persistentVolumeClaim:{claimName:$migration.service}}]
          }
        }
      }
    ' <<< "$matches" > /dev/null \
      || production_fail "staged migration Job $name does not match the candidate and pinned transition"
  done < <(jq -c '.migrations[]' "$work/pulled/release.json")
}

release_migration_discover() {
  local owner service role required current from matches migration image job
  release_migration_load_metadata "$artifact"
  release_migration_assert_no_storage_pods
  release_migration_read_versions
  release_migration_load_jobs
  jq -e --argjson migrations "$(jq -c '.migrations' "$work/pulled/release.json")" '
    (.items | length) == ($migrations | length)
  ' "$work/migration-jobs.json" > /dev/null \
    || production_fail "staged migration Jobs do not exactly match the candidate inventory"
  : > "$work/migration-plan.jsonl"
  while IFS= read -r owner; do
    service=$(jq -r .service <<< "$owner")
    role=$(jq -r .role <<< "$owner")
    required=$(jq -r .requiredVersion <<< "$owner")
    current=$(jq -er --arg service "$service" \
      '.[] | select(.service == $service) | .currentVersion' "$work/migration-versions.json")
    if ((current > required)); then
      production_fail "$service storage version $current is newer than candidate requirement $required; downgrade is unsupported"
    fi
    from=$current
    while ((from < required)); do
      matches=$(jq -c --arg service "$service" --argjson from "$from" \
        '[.migrations[] | select(.service == $service and .fromVersion == $from)]' \
        "$work/pulled/release.json")
      [[ $(jq 'length' <<< "$matches") == 1 ]] \
        || production_fail "candidate has no unique migration path for $service from version $from to required version $required"
      migration=$(jq -c '.[0]' <<< "$matches")
      [[ $(jq -r .toVersion <<< "$migration") == "$((from + 1))" ]] \
        || production_fail "candidate migration for $service is not an adjacent version transition"
      (($(jq -r .toVersion <<< "$migration") <= required)) \
        || production_fail "candidate migration for $service overshoots required version $required"
      [[ $role == authoritative-read-only || $role == cleanup-participant ]] \
        || production_fail "$service requires a migration but is not a versioned storage owner"
      image=$(jq -r .image <<< "$migration")
      job="migration-${revision:0:12}-${image: -40}"
      jq -cn --arg service "$service" --arg image "$image" --arg job "$job" \
        --argjson from "$from" --argjson to "$(jq -r .toVersion <<< "$migration")" \
        '{service:$service,fromVersion:$from,toVersion:$to,image:$image,job:$job,status:"planned"}' \
        >> "$work/migration-plan.jsonl"
      from=$(jq -r .toVersion <<< "$migration")
    done
  done < <(jq -c '.[]' "$work/migration-owners.json")
  jq -s '.' "$work/migration-plan.jsonl" > "$work/migration-plan.json"
  jq -n --slurpfile versions "$work/migration-versions.json" \
    --slurpfile owners "$work/migration-owners.json" \
    --slurpfile transitions "$work/migration-plan.json" '
    {versions:[$owners[0][] as $owner |
      ($versions[0][] | select(.service == $owner.service)) as $actual |
      {service:$owner.service,currentVersion:$actual.currentVersion,
       requiredVersion:$owner.requiredVersion}],
     transitions:$transitions[0]}
  ' > "$work/migration-discovery.json"
}

release_migration_verify_handoff() {
  local candidate=$1
  jq -e --arg candidate "$candidate" '
    .migrationResult.artifact == $candidate
    and .migrationExecution.candidate == $candidate
    and ((.migrationResult.outcome == "migration-succeeded"
        and .migrationExecution.status == "migration-succeeded")
      or (.migrationResult.outcome == "no-migration-required"
        and .migrationExecution.status == "no-migration-required"))
    and all(.migrationExecution.transitions[]; .status == "completed")
  ' "$snapshot/backup-state.json" > /dev/null \
    || production_fail "saved migration handoff is incomplete or does not match the candidate"
  release_migration_discover
  jq -e '.transitions | length == 0' "$work/migration-discovery.json" > /dev/null \
    || production_fail "actual storage versions do not match the saved migration handoff"
}

release_migration_show_plan() {
  local i=0 entry
  while IFS= read -r entry; do
    printf 'Service %s: current=%s required=%s\n' \
      "$(jq -r .service <<< "$entry")" \
      "$(jq -r .currentVersion <<< "$entry")" \
      "$(jq -r .requiredVersion <<< "$entry")"
  done < <(jq -c '.versions[]' "$work/migration-discovery.json")
  if [[ $(jq '.transitions | length' "$work/migration-discovery.json") == 0 ]]; then
    printf 'Required transitions: none\n'
  else
    printf 'Required transitions (deterministic service/version order):\n'
    while IFS= read -r entry; do
      printf '  %d. %s %s->%s image=%s Job=%s\n' "$((i + 1))" \
        "$(jq -r .service <<< "$entry")" \
        "$(jq -r .fromVersion <<< "$entry")" \
        "$(jq -r .toVersion <<< "$entry")" \
        "$(jq -r .image <<< "$entry")" \
        "$(jq -r .job <<< "$entry")"
      ((i += 1))
    done < <(jq -c '.transitions[]' "$work/migration-discovery.json")
  fi
}

release_migration_plan() {
  local candidate=$2
  release_load_operation "$1" "$candidate"
  release_migration_require_staged "$candidate"
  if jq -e '.migrationExecution != null' "$snapshot/backup-state.json" > /dev/null \
    || jq -e '.migrationResult != null' "$snapshot/backup-state.json" > /dev/null; then
    printf 'production: migration execution already exists; plan is read-only and will not replace it\n'
    release_migration_status "$1" "$candidate"
    return
  fi
  release_migration_discover
  printf 'production: read-only migration plan for %s\n' "$candidate"
  release_migration_show_plan
  printf 'Next invocation: persist intent, verify no-migration, or activate at most the first required Job.\n'
  release_migration_next_command release-migration-next
}

release_migration_find_job() {
  jq -ce --arg name "$1" '[.items[] | select(.metadata.name == $name)]
    | if length == 1 then .[0] else error("expected exactly one candidate Job") end' \
    "$work/migration-jobs.json"
}

release_migration_job_is_suspended() {
  [[ $(jq -r '.spec.suspend' <<< "$1") == true ]]
}

release_migration_job_condition() {
  jq -r '
    if (.status.failed // 0) > 0
      or any(.status.conditions[]?; .type == "Failed" and .status == "True") then "failed"
    elif (.status.succeeded // 0) > 0
      or any(.status.conditions[]?; .type == "Complete" and .status == "True") then "complete"
    elif (.status.active // 0) > 0 then "running"
    else "pending"
    end
  ' <<< "$1"
}

release_migration_worker_pods() {
  kube get pods -l "job-name=$1" -o json > "$work/migration-worker-pods.json" \
    || production_fail "cannot inspect migration worker Pods for Job $1"
}

release_migration_wait_workers_gone() {
  local job=$1 deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    release_migration_worker_pods "$job"
    if jq -e '(.items | length) == 0' "$work/migration-worker-pods.json" > /dev/null; then
      return 0
    fi
    sleep 2
  done
  printf 'production: migration worker Pods for %s may still access storage\n' "$job" >&2
  return 1
}

release_migration_remove_completed_workers() {
  local job=$1
  release_migration_worker_pods "$job"
  jq -e 'all(.items[]; .status.phase == "Succeeded"
    and all(.status.containerStatuses[]?; .state.terminated != null))' \
    "$work/migration-worker-pods.json" > /dev/null \
    || production_fail "migration Job $job completed but a worker may still be using storage"
  if jq -e '(.items | length) > 0' "$work/migration-worker-pods.json" > /dev/null; then
    kube delete pods -l "job-name=$job" --wait=true --timeout="${timeout}s" > /dev/null \
      || production_fail "could not remove terminated workers for completed Job $job"
  fi
  release_migration_wait_workers_gone "$job" \
    || production_fail "completed migration Job $job still has storage-using workers"
}

release_migration_record_failure() {
  local job=$1 service=$2 from=$3 to=$4 detail=$5
  release_mutation_started=true
  release_state_write recovery-required migration-failed \
    "$(jq -cn --slurpfile state "$snapshot/backup-state.json" \
      --arg job "$job" --arg service "$service" --arg detail "$detail" \
      --arg recordedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --argjson from "$from" --argjson to "$to" \
      --argjson index "$(jq -r '.migrationExecution.currentIndex // 0' "$snapshot/backup-state.json")" '
      {migrationExecution:{
        status:"failed",failedTransition:{service:$service,fromVersion:$from,toVersion:$to,job:$job},
        transitions:[$state[0].migrationExecution.transitions | to_entries[] |
          if .key == $index then .value + {status:"failed"} else .value end],
        failureDetail:$detail,failedAt:$recordedAt}}')" \
    || printf 'production: could not persist migration failure details\n' >&2
  cluster_operation_lock_update migration-failed \
    || printf 'production: could not mark the retained Lease as migration-failed\n' >&2
  printf 'production: migration halted for %s %s->%s; Job=%s; reason=%s; conversion may have modified data; no retry or startup is authorized\n' \
    "$service" "$from" "$to" "$job" "$detail" >&2
  release_migration_safe_inspection "$job"
}

release_migration_record_uncertain() {
  local job=$1 service=$2 from=$3 to=$4 detail=$5
  release_mutation_started=true
  release_state_write recovery-required migration-uncertain \
    "$(jq -cn --slurpfile state "$snapshot/backup-state.json" \
      --arg job "$job" --arg service "$service" --arg detail "$detail" \
      --arg recordedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --argjson from "$from" --argjson to "$to" \
      --argjson index "$(jq -r '.migrationExecution.currentIndex // 0' "$snapshot/backup-state.json")" '
      {migrationExecution:{
        status:"uncertain",uncertainTransition:{service:$service,fromVersion:$from,toVersion:$to,job:$job},
        transitions:[$state[0].migrationExecution.transitions | to_entries[] |
          if .key == $index then .value + {status:"uncertain"} else .value end],
        failureDetail:$detail,observedAt:$recordedAt}}')" \
    || printf 'production: could not persist migration uncertainty details\n' >&2
  cluster_operation_lock_update migration-uncertain \
    || printf 'production: could not mark the retained Lease as migration-uncertain\n' >&2
  printf 'production: migration execution for %s %s->%s is uncertain; Job=%s; reason=%s; data may have changed; do not retry, restore, or start workloads\n' \
    "$service" "$from" "$to" "$job" "$detail" >&2
  release_migration_safe_inspection "$job"
}

release_migration_save_execution() {
  local candidate=$1
  release_state_write candidate-staged candidate-staged \
    "$(jq -cn --slurpfile discovery "$work/migration-discovery.json" \
      --arg candidate "$candidate" --arg revision "$revision" \
      --arg plannedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
      {migrationExecution:{
        candidate:$candidate,revision:$revision,plannedAt:$plannedAt,
        versions:$discovery[0].versions,transitions:$discovery[0].transitions,
        currentIndex:0,
        status:(if ($discovery[0].transitions | length) == 0
          then "no-migration-required" else "planned" end)}}')" \
    || return 1
  cluster_operation_lock_update migration-planned || return 1
}

release_migration_recommend_after_action() {
  local remaining=$1
  printf 'production: %s\n' "$2"
  if ((remaining > 0)); then
    printf 'The next invocation will reconcile or start at most one transition; no automatic continuation is running.\n'
    release_migration_next_command release-migration-next
  else
    printf 'The verified handoff leaves all workloads stopped and access blocked. Start is a separate guarded action.\n'
    release_migration_start_command
  fi
}

release_migration_recommend_status() {
  printf 'production: %s\n' "$1"
  printf 'Kubernetes continues the same Job independently; status is observational and does not acknowledge completion.\n'
  release_migration_next_command release-migration-status
}

release_migration_compare_remaining_plan() {
  local start=$1 saved live
  saved=$(jq -c --argjson start "$start" \
    '[.migrationExecution.transitions[$start:][] |
      {service,fromVersion,toVersion,image,job}]' "$snapshot/backup-state.json")
  live=$(jq -c '[.transitions[] | {service,fromVersion,toVersion,image,job}]' \
    "$work/migration-discovery.json")
  [[ $saved == "$live" ]] \
    || production_fail "actual storage versions no longer match the saved migration plan; refusing to create a new execution path"
}

release_migration_activate() {
  local index=$1 transition=$2 job=$3 job_json pods
  local service from to
  service=$(jq -r .service <<< "$transition")
  from=$(jq -r .fromVersion <<< "$transition")
  to=$(jq -r .toVersion <<< "$transition")
  release_assert_staged_workloads
  release_migration_assert_no_storage_pods
  release_migration_worker_pods "$job"
  [[ $(jq '.items | length' "$work/migration-worker-pods.json") == 0 ]] \
    || production_fail "migration Job $job already has worker Pods; refusing a second activation"
  release_migration_job_is_suspended "$(release_migration_find_job "$job")" \
    || production_fail "migration Job $job is not suspended before activation"

  release_mutation_started=true
  release_state_write candidate-staged candidate-staged \
    "$(jq -cn --slurpfile state "$snapshot/backup-state.json" \
      --argjson index "$index" --arg job "$job" \
      --arg intentAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
      {migrationExecution:{
        status:"activation-intent",currentIndex:$index,
        activationIntent:{job:$job,recordedAt:$intentAt},
        transitions:[$state[0].migrationExecution.transitions | to_entries[] |
          if .key == $index then .value + {status:"activation-intent"} else .value end]}}')" \
    || return 1
  cluster_operation_lock_update migration-activation-intent || return 1
  jq --argjson index "$index" '.migrationExecution.transitions[$index]' \
    "$snapshot/backup-state.json" > "$work/migration-current-transition.json"
  if kube patch job "$job" --type=merge -p '{"spec":{"suspend":false}}' > /dev/null; then
    cluster_operation_lock_update migration-running || return 1
    release_migration_recommend_status \
      "activated only $service $from->$to as Job $job"
    return 0
  fi

  if ! kube get job "$job" -o json > "$work/migration-activation-observed.json"; then
    release_migration_record_uncertain "$job" "$service" "$from" "$to" \
      "activation API result and Job state could not be reconciled"
    return 1
  fi
  job_json=$(< "$work/migration-activation-observed.json")
  if ! release_migration_job_is_suspended "$job_json"; then
    cluster_operation_lock_update migration-running || return 1
    release_migration_recommend_status \
      "activation response was uncertain, but the same Job $job is unsuspended; no other Job was activated"
    return 0
  fi
  release_migration_worker_pods "$job"
  pods=$(jq '.items | length' "$work/migration-worker-pods.json")
  if [[ $pods == 0 ]] && [[ $(release_migration_job_condition "$job_json") == pending ]]; then
    printf 'production: Job %s is confirmed still suspended with no workers; activation did not start and may be retried by the next command\n' \
      "$job" >&2
    release_migration_safe_inspection "$job"
    return 1
  fi
  release_migration_record_uncertain "$job" "$service" "$from" "$to" \
    "activation failed and Kubernetes state does not prove execution never started"
  return 1
}

release_migration_acknowledge_success() {
  local index=$1 transition=$2 job service from to outcome
  service=$(jq -r .service <<< "$transition")
  from=$(jq -r .fromVersion <<< "$transition")
  to=$(jq -r .toVersion <<< "$transition")
  job=$(jq -r .job <<< "$transition")
  release_migration_remove_completed_workers "$job"
  release_migration_discover
  jq -e --arg service "$service" --argjson to "$to" '
    any(.versions[]; .service == $service and .currentVersion == $to
      and .requiredVersion >= $to)
  ' "$work/migration-discovery.json" > /dev/null \
    || {
      release_migration_record_uncertain "$job" "$service" "$from" "$to" \
        "Job reported success but the actual target storage version was not confirmed"
      return 1
    }
  release_migration_compare_remaining_plan "$((index + 1))"
  if ((index + 1 == $(jq '.migrationExecution.transitions | length' "$snapshot/backup-state.json"))); then
    jq -e '(.versions | length) > 0 and
      all(.versions[]; .currentVersion == .requiredVersion)
    ' "$work/migration-discovery.json" > /dev/null \
      || {
        release_migration_record_uncertain "$job" "$service" "$from" "$to" \
          "final Job succeeded but not every required storage version was confirmed"
        return 1
      }
    outcome='migration-succeeded'
    release_state_write candidate-staged candidate-staged \
      "$(jq -cn --slurpfile state "$snapshot/backup-state.json" \
        --slurpfile discovery "$work/migration-discovery.json" \
        --argjson index "$((index + 1))" --arg outcome "$outcome" --arg artifact "$artifact" \
        --arg job "$job" --arg service "$service" \
        --arg recordedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --argjson from "$from" --argjson to "$to" '
        {migrationExecution:{status:"migration-succeeded",currentIndex:$index,
          versions:$discovery[0].versions,
          transitions:[$state[0].migrationExecution.transitions | to_entries[] |
            .value + {status:"completed"}],
          completedAt:$recordedAt},
         migrationResult:{outcome:$outcome,artifact:$artifact,recordedAt:$recordedAt,
          lastJob:{job:$job,service:$service,fromVersion:$from,toVersion:$to}}}')" \
      || return 1
    cluster_operation_lock_update migration-result-recorded || return 1
    release_migration_recommend_after_action 0 \
      "verified Job $job completion, terminated workers, and every candidate storage version; recorded migration-succeeded"
    return 0
  fi
  release_state_write candidate-staged candidate-staged \
    "$(jq -cn --slurpfile state "$snapshot/backup-state.json" \
      --slurpfile discovery "$work/migration-discovery.json" \
      --argjson index "$((index + 1))" --argjson completedIndex "$index" --arg job "$job" \
      --arg service "$service" --arg recordedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --argjson from "$from" --argjson to "$to" '
      {migrationExecution:{
        versions:$discovery[0].versions,
        currentIndex:$index,status:"transition-recorded",
        transitions:[$state[0].migrationExecution.transitions | to_entries[] |
          if .key == $completedIndex then .value + {status:"completed"} else .value end],
        lastCompleted:{job:$job,service:$service,fromVersion:$from,toVersion:$to,
          recordedAt:$recordedAt}}}')" \
    || return 1
  cluster_operation_lock_update migration-transition-recorded || return 1
  release_migration_recommend_after_action 1 \
    "verified and recorded only $service $from->$to; no following Job was started"
}

release_migration_next() {
  local candidate=$2 execution_status index transition job job_json condition
  local service from to count
  release_load_operation "$1" "$candidate"
  release_migration_require_staged "$candidate"
  release_migration_claim_acquire

  if jq -e '.migrationResult != null' "$snapshot/backup-state.json" > /dev/null; then
    release_migration_verify_handoff "$candidate"
    cluster_operation_lock_update migration-result-recorded \
      || production_fail "saved migration outcome is verified but the Lease update failed; rerun next to reconcile it"
    release_migration_recommend_after_action 0 \
      "existing verified outcome $(jq -r .migrationResult.outcome "$snapshot/backup-state.json") was revalidated and the Lease handoff reconciled; no migration will be rerun"
    return
  fi

  execution_status=$(jq -r '.migrationExecution.status // ""' "$snapshot/backup-state.json")
  if [[ -z $execution_status ]]; then
    release_migration_discover
    release_migration_save_execution "$candidate"
    execution_status=$(jq -r .migrationExecution.status "$snapshot/backup-state.json")
    if [[ $execution_status == no-migration-required ]]; then
      jq -e 'all(.versions[]; .currentVersion == .requiredVersion)' \
        "$work/migration-discovery.json" > /dev/null \
        || production_fail "no-migration outcome could not be explicitly verified"
      release_state_write candidate-staged candidate-staged \
        "$(jq -cn --arg candidate "$candidate" \
          --arg recordedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
          {migrationExecution:{status:"no-migration-required",verifiedAt:$recordedAt},
           migrationResult:{outcome:"no-migration-required",artifact:$candidate,recordedAt:$recordedAt}}')" \
        || return 1
      cluster_operation_lock_update migration-result-recorded || return 1
      release_migration_recommend_after_action 0 \
        "explicitly verified every actual storage version and recorded no-migration-required"
      return
    fi
  fi
  if [[ -n $execution_status ]]; then
    release_migration_load_metadata "$candidate"
    release_migration_load_jobs true
  fi

  [[ $execution_status != failed && $execution_status != uncertain ]] \
    || production_fail "migration is $execution_status; inspect the retained Job and recovery state; no retry or advancement is permitted"
  if [[ $execution_status == no-migration-required ]]; then
    release_migration_discover
    jq -e '.transitions | length == 0 and
      all(.versions[]; .currentVersion == .requiredVersion)' \
      "$work/migration-discovery.json" > /dev/null \
      || production_fail "saved no-migration plan no longer matches actual storage versions"
    release_state_write candidate-staged candidate-staged \
      "$(jq -cn --arg candidate "$candidate" \
        --arg recordedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
        {migrationExecution:{status:"no-migration-required",verifiedAt:$recordedAt},
         migrationResult:{outcome:"no-migration-required",artifact:$candidate,recordedAt:$recordedAt}}')" \
      || return 1
    cluster_operation_lock_update migration-result-recorded || return 1
    release_migration_recommend_after_action 0 \
      "reconnected, reverified every actual storage version, and recorded no-migration-required"
    return
  fi
  index=$(jq -er '.migrationExecution.currentIndex' "$snapshot/backup-state.json")
  count=$(jq '.migrationExecution.transitions | length' "$snapshot/backup-state.json")
  if ((index >= count)); then
    production_fail "migration state has no verified handoff; inspect the retained state and Lease"
  fi
  transition=$(jq -ce --argjson index "$index" \
    '.migrationExecution.transitions[$index]' "$snapshot/backup-state.json")
  service=$(jq -r .service <<< "$transition")
  from=$(jq -r .fromVersion <<< "$transition")
  to=$(jq -r .toVersion <<< "$transition")
  job=$(jq -r .job <<< "$transition")
  if ! job_json=$(release_migration_find_job "$job" 2> /dev/null); then
    if [[ $(jq -r '.status' <<< "$transition") == planned ]]; then
      release_migration_safe_inspection "$job"
      production_fail "planned Job $job is missing; inspect staging and do not recreate it automatically"
    fi
    release_migration_record_uncertain "$job" "$service" "$from" "$to" \
      "previously activated Job is missing; Jobs are never recreated after activation intent"
    return 1
  fi

  condition=$(release_migration_job_condition "$job_json")
  if [[ $(jq -r '.status' <<< "$transition") == planned &&
  ($(jq -r '.spec.suspend' <<< "$job_json") != true ||
  $condition != pending ||
  $(jq -r '(.status.active // 0) + (.status.failed // 0) + (.status.succeeded // 0)' <<< "$job_json") != 0) ]]; then
    release_migration_record_uncertain "$job" "$service" "$from" "$to" \
      "Job state changed without a persisted activation intent"
    return 1
  fi

  if [[ $condition == failed ]]; then
    release_migration_record_failure "$job" "$service" "$from" "$to" \
      "Kubernetes reports Job failure or activeDeadlineSeconds expiry; inspect worker termination before any recovery"
    return 1
  fi
  if [[ $condition == complete ]]; then
    jq -e 'any(.status.conditions[]?; .type == "Complete" and .status == "True")' \
      <<< "$job_json" > /dev/null \
      || production_fail "Job $job completion is not confirmed by Kubernetes"
    release_migration_acknowledge_success "$index" "$transition"
    return
  fi

  if [[ $(jq -r '.status' <<< "$transition") == planned ]]; then
    release_migration_discover
    release_migration_compare_remaining_plan "$index"
    release_migration_activate "$index" "$transition" "$job"
    return
  fi

  if [[ $(jq -r '.spec.suspend' <<< "$job_json") == true ]]; then
    [[ $(jq -r '.status' <<< "$transition") == activation-intent ]] \
      || production_fail "Job $job is suspended after a recorded activation; inspect rather than reactivating"
    release_migration_discover
    release_migration_compare_remaining_plan "$index"
    release_migration_activate "$index" "$transition" "$job"
    return
  fi
  release_migration_recommend_status \
    "the same Job $job is $condition; no other transition was activated"
}

release_migration_status() {
  local candidate=$2 status index count transition job job_json condition service from to claim
  local recovery_phase failure_reason
  release_load_operation "$1" "$candidate" true
  if release_recovery_is_reopened; then
    artifact=$(jq -er .source.artifact "$snapshot/backup-state.json")
    claim=$(cluster_operation_lock_kubectl get lease recipe-db-migration --ignore-not-found -o json) \
      || production_fail "cannot inspect terminal recovery command claim"
    if [[ -n $claim ]]; then
      printf 'production: terminal recovery closeout is claimed; confirm the prior command stopped before explicit claim recovery\n'
      release_migration_claim_recovery_command "$(jq -r '.spec.holderIdentity // "<unknown>"' <<< "$claim")"
    elif [[ $(jq -r '.migrationRecovery.ownershipReleasedAt // empty' "$snapshot/backup-state.json") != "" &&
    -z $release_lease_phase ]]; then
      printf 'production: complete recovery already reopened and ownership release recorded\n'
    else
      release_recovery_validate_closeout
      printf 'Only after explicit approval, reconcile already reopened ownership (no application or storage changes):\n'
      printf '  '
      release_migration_cli release-recovery-reopen "$artifact" \
        "OPEN-RECOVERY-$backup_id-$(jq -er .source.revision "$snapshot/backup-state.json")"
    fi
    return
  fi
  if jq -e '.status == "recovered" and .phase == "migration-recovered"
    and .migrationRecovery.status == "verified"' "$snapshot/backup-state.json" > /dev/null; then
    release_assert_candidate "$candidate"
    release_require_recovery_lease_phase migration-recovered
    if [[ $release_lease_phase != migration-recovered ]]; then
      printf 'production: recovery completion phase update was interrupted; verify stopped workers and the barrier before another approved full recovery\n'
      release_migration_safe_inspection
      release_migration_recovery_next_command
    elif ! restore_guard_assert_absent; then
      printf 'production: the recovery shutdown guard remains; no reopening command is safe yet\n'
      release_migration_safe_inspection "recovery-guard-$backup_id"
    else
      printf 'production: complete recovery verified; candidate remains aborted; public reopening requires separate operator approval\n'
      printf 'Next: '
      release_migration_cli release-recovery-reopen "$(jq -er .source.artifact "$snapshot/backup-state.json")" \
        "OPEN-RECOVERY-$backup_id-$(jq -er .source.revision "$snapshot/backup-state.json")"
    fi
    return
  fi
  if jq -e '.status == "recovery-required"
    and (.phase | startswith("migration-recovery-"))
    and .phase != "migration-recovery-failed"
    and (.migrationRecovery.status == "approved"
      or .migrationRecovery.status == "in-progress")' \
    "$snapshot/backup-state.json" > /dev/null; then
    release_assert_candidate "$candidate"
    recovery_phase=$(jq -er .phase "$snapshot/backup-state.json")
    release_require_recovery_lease_phase "$recovery_phase"
    claim=$(cluster_operation_lock_kubectl get lease recipe-db-migration --ignore-not-found -o json) \
      || production_fail "cannot inspect the migration recovery command claim"
    if [[ -n $claim ]]; then
      printf 'production: migration recovery is still claimed by %s; status will not recommend another recovery\n' \
        "$(jq -r '.spec.holderIdentity // "<unknown>"' <<< "$claim")"
      release_migration_safe_inspection
      release_migration_claim_recovery_command "$(jq -r '.spec.holderIdentity // "<unknown>"' <<< "$claim")"
      return
    fi
    printf 'production: migration recovery was interrupted during %s; the data state is uncertain and no success was recorded\n' \
      "$recovery_phase"
    printf 'Do not resume or import over partial data. Verify the public and GraphQL barriers, stop every application and storage worker, and inspect the private recovery state and Lease before requesting a fresh full recovery approval.\n'
    release_migration_safe_inspection
    release_migration_recovery_next_command
    return
  fi
  if jq -e '.status == "recovery-required" and .phase == "migration-recovery-failed"
    and .migrationRecovery.status == "failed"' "$snapshot/backup-state.json" > /dev/null; then
    release_assert_candidate "$candidate"
    release_require_recovery_lease_phase migration-recovery-failed
    claim=$(cluster_operation_lock_kubectl get lease recipe-db-migration --ignore-not-found -o json) \
      || production_fail "cannot inspect the migration command claim"
    if [[ -n $claim ]]; then
      printf 'production: migration recovery failed and a command claim remains held by %s\n' \
        "$(jq -r '.spec.holderIdentity // "<unknown>"' <<< "$claim")"
      release_migration_safe_inspection
      release_migration_claim_recovery_command "$(jq -r '.spec.holderIdentity // "<unknown>"' <<< "$claim")"
      return
    fi
    printf 'production: complete migration recovery failed in phase %s; access remains blocked and candidate %s remains aborted\n' \
      "$(jq -r '.migrationRecovery.phase // "unknown"' "$snapshot/backup-state.json")" "$candidate"
    failure_reason=$(jq -r '.migrationRecovery.failureReason // empty' "$snapshot/backup-state.json")
    [[ -z $failure_reason ]] || printf 'Recovery failure: %s\n' "$failure_reason"
    printf 'Inspect the private state at %s/backup-state.json and verify that every worker is stopped before any new destructive approval.\n' \
      "$(release_migration_shell_quote "$snapshot")"
    printf 'Next: mise run production-k3d backup-status %s %s\n' \
      "$(release_migration_shell_quote "$values")" \
      "$(release_migration_shell_quote "$snapshot")"
    release_migration_recovery_next_command
    return
  fi
  if jq -e '.phase == "migration-failed" or .phase == "migration-uncertain"' \
    "$snapshot/backup-state.json" > /dev/null; then
    release_migration_require_staged "$candidate" true
  else
    release_migration_require_staged "$candidate"
  fi
  claim=$(cluster_operation_lock_kubectl get lease recipe-db-migration --ignore-not-found -o json) \
    || production_fail "cannot inspect the migration command claim"
  if [[ -n $claim ]]; then
    printf 'production: a migration command claim is held by %s; status will not recommend advancement\n' \
      "$(jq -r '.spec.holderIdentity // "<unknown>"' <<< "$claim")"
    if jq -e --arg candidate "$candidate" '
      .metadata.namespace == "kube-system" and .metadata.name == "recipe-db-migration"
      and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
      and .metadata.annotations["recipe-db/release"] == $candidate
      and (.spec.holderIdentity | type == "string" and length > 0)
    ' <<< "$claim" > /dev/null; then
      release_migration_claim_recovery_command "$(jq -r .spec.holderIdentity <<< "$claim")"
    fi
    printf 'Safe inspection: kubectl --context %s --namespace kube-system get lease recipe-db-migration -o yaml\n' \
      "$(release_migration_shell_quote "$context")"
    return
  fi
  release_migration_load_metadata "$candidate"
  release_migration_load_jobs true

  if jq -e '.migrationResult != null' "$snapshot/backup-state.json" > /dev/null; then
    release_migration_verify_handoff "$candidate"
    printf 'production: recorded outcome=%s; all actual candidate storage versions still match\n' \
      "$(jq -r .migrationResult.outcome "$snapshot/backup-state.json")"
    if [[ $release_lease_phase == migration-result-recorded ]]; then
      release_migration_recommend_after_action 0 "migration handoff is already recorded; no Job will be changed"
    else
      release_migration_recommend_after_action 1 \
        "saved outcome is verified but the Lease handoff is not recorded; next will reconcile the Lease without changing a Job"
    fi
    return
  fi
  status=$(jq -r '.migrationExecution.status // ""' "$snapshot/backup-state.json")
  if [[ -z $status ]]; then
    printf 'production: no migration plan or execution is recorded; Jobs remain staged and suspended\n'
    release_migration_next_command release-migration-plan
    return
  fi
  if [[ $status == failed || $status == uncertain || $status == migration-failed ||
    $status == migration-uncertain ]]; then
    job=$(jq -r '.migrationExecution.failedTransition.job //
      .migrationExecution.uncertainTransition.job // ""' "$snapshot/backup-state.json")
    printf 'production: migration state=%s; last confirmed progress=%s\n' \
      "$status" "$(jq -r '.migrationExecution.currentIndex // 0' "$snapshot/backup-state.json")"
    release_migration_recovery_scope
    release_migration_safe_inspection "$job"
    release_migration_next_command release-migration-status
    return
  fi
  index=$(jq -r '.migrationExecution.currentIndex // 0' "$snapshot/backup-state.json")
  count=$(jq '.migrationExecution.transitions | length' "$snapshot/backup-state.json")
  printf 'production: plan status=%s; confirmed transitions=%s/%s\n' "$status" "$index" "$count"
  if ((index >= count)); then
    if [[ $status == no-migration-required ]]; then
      printf 'production: explicit no-migration verification is not yet recorded\n'
    else
      printf 'production: no unrecorded transition remains; inspect the retained migration result\n'
    fi
    release_migration_next_command release-migration-next
    return
  fi
  transition=$(jq -c --argjson index "$index" \
    '.migrationExecution.transitions[$index]' "$snapshot/backup-state.json")
  service=$(jq -r .service <<< "$transition")
  from=$(jq -r .fromVersion <<< "$transition")
  to=$(jq -r .toVersion <<< "$transition")
  job=$(jq -r .job <<< "$transition")
  if ! job_json=$(release_migration_find_job "$job" 2> /dev/null); then
    printf 'production: planned Job %s is missing; execution state is not safe to advance\n' "$job"
    release_migration_safe_inspection "$job"
    return
  fi
  condition=$(release_migration_job_condition "$job_json")
  printf 'production: current transition %s %s->%s Job=%s observed=%s status=%s\n' \
    "$service" "$from" "$to" "$job" "$condition" \
    "$(jq -r '.status' <<< "$transition")"
  case "$condition" in
    failed)
      release_migration_safe_inspection "$job"
      ;;
    complete)
      printf 'production: completion is not yet acknowledged; next will verify the marker and record only this transition\n'
      release_migration_next_command release-migration-next
      ;;
    running | pending)
      if [[ $(jq -r '.spec.suspend' <<< "$job_json") == true ]]; then
        case "$status" in
          planned | no-migration-required | transition-recorded | activation-intent)
            printf 'production: Job %s is confirmed suspended; next may start only this transition\n' "$job"
            release_migration_next_command release-migration-next
            ;;
          *)
            printf 'production: unexpected suspended Job state; no advancement is safe\n'
            release_migration_safe_inspection "$job"
            ;;
        esac
      else
        release_migration_recommend_status \
          "asynchronous execution continues in Kubernetes; confirmed progress remains $index/$count"
      fi
      ;;
  esac
}

release_record_migration_result() {
  production_fail "manual migration outcome assertions are disabled; use release-migration-plan, release-migration-next, and release-migration-status"
}

release_start() {
  local candidate=$2 graphql_replicas nats_replicas name replicas
  release_load_operation "$1" "$candidate"
  [[ $(jq -r '.status + "/" + .phase' "$snapshot/backup-state.json") == "candidate-staged/candidate-staged" ]] \
    || production_fail "candidate startup requires the staged handoff state"
  release_require_lease_phase candidate-staged migration-result-recorded
  jq -e --arg artifact "$candidate" '
    .migrationResult.artifact == $artifact
    and (.migrationResult.outcome == "migration-succeeded"
      or .migrationResult.outcome == "no-migration-required")
  ' "$snapshot/backup-state.json" > /dev/null \
    || production_fail "candidate startup requires a recorded migration or no-migration outcome"
  release_assert_candidate "$candidate"
  release_assert_staged_workloads
  release_migration_verify_handoff "$candidate"
  render
  yq -o=json -I=0 'select(.kind == "Deployment")' "$work/rendered.yml" \
    | jq -s '.' > "$work/candidate-startup-expected.json" || return 1
  jq --arg release "$candidate" '[.candidate.workloads[] | . + {release:$release}]' \
    "$snapshot/backup-state.json" > "$work/candidate-startup-saved.json" || return 1
  lifecycle_inventory "$work/release-deployments.json" "$work/candidate-startup-expected.json" \
    "$work/candidate-startup-saved.json" "$candidate" || return 1
  nats_replicas=$(jq -er '.candidate.workloads[] | select(.name == "nats") | .replicas' \
    "$snapshot/backup-state.json") || production_fail "candidate lacks its NATS workload"
  ((nats_replicas > 0)) || production_fail "candidate NATS workload must have at least one replica"
  graphql_replicas=$(jq -er '.candidate.workloads[] | select(.name == "graphql") | .replicas' \
    "$snapshot/backup-state.json")
  ((graphql_replicas > 0)) || production_fail "candidate GraphQL barrier must have at least one replica"
  release_mutation_started=true
  cluster_operation_lock_update candidate-starting || return 1
  kube scale deployment/nats "--replicas=$nats_replicas" > /dev/null || return 1
  kube rollout status deployment/nats --timeout="${timeout}s" || return 1
  jq -e --arg image "$(jq -r '.candidate.natsInitJob.spec.template.spec.containers[]
    | select(.args == ["provision-events"]) | .image' "$snapshot/backup-state.json")" \
    --arg expected "$(jq -r .images.graphql "$work/pulled/release.json")" '
    .candidate.natsInitJob.kind == "Job"
    and .candidate.natsInitJob.metadata.name == "nats-init"
    and (.candidate.natsInitJob.spec.template.spec.volumes // [] |
      all(.[]; .persistentVolumeClaim == null))
    and $image == $expected
  ' "$snapshot/backup-state.json" > /dev/null \
    || production_fail "recorded candidate NATS initialization Job is invalid"
  kube get job nats-init --ignore-not-found -o json > "$work/existing-nats-init.json" \
    || production_fail "cannot inspect the existing NATS initialization Job"
  if [[ -s $work/existing-nats-init.json ]]; then
    jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"' \
      "$work/existing-nats-init.json" > /dev/null \
      || production_fail "refusing to replace an unowned NATS initialization Job"
    kube delete job nats-init --wait=true --timeout="${timeout}s" > /dev/null || return 1
  fi
  jq '.candidate.natsInitJob' "$snapshot/backup-state.json" > "$work/nats-init-job.json" \
    || return 1
  kube apply -f "$work/nats-init-job.json" > /dev/null || return 1
  kube wait --for=condition=complete job/nats-init --timeout="${timeout}s" || return 1
  kube set env deployment/graphql MODE=maintenance --containers=graphql > /dev/null || return 1
  kube scale deployment/graphql "--replicas=$graphql_replicas" > /dev/null || return 1
  kube rollout status deployment/graphql --timeout="${timeout}s" || return 1
  backup_projection_route 4000 || return 1
  while IFS= read -r entry; do
    name=$(jq -r .name <<< "$entry")
    [[ $name == graphql || $name == nats || $name == prometheus || $name == grafana || $name == kube-state-metrics ]] && continue
    replicas=$(jq -r .replicas <<< "$entry")
    ((replicas > 0)) || continue
    kube scale "deployment/$name" "--replicas=$replicas" > /dev/null || return 1
  done < <(jq -c '.candidate.workloads[]' "$snapshot/backup-state.json")
  while IFS= read -r name; do
    kube rollout status "deployment/$name" --timeout="${timeout}s" || return 1
  done < <(jq -r '.candidate.workloads[] |
    select(.name != "graphql" and .name != "nats" and
      .name != "prometheus" and .name != "grafana" and .name != "kube-state-metrics" and .replicas > 0) | .name' \
    "$snapshot/backup-state.json")
  if ! provision_monitoring_share false; then
    printf 'production: warning: monitoring public sharing is unavailable; application startup continues\n' >&2
  fi
  kube get deployments -o json > "$work/release-deployments.json" \
    || production_fail "cannot inspect candidate readiness"
  backup_validate_workload_images "$work/release-deployments.json" \
    || production_fail "started workloads do not match the staged candidate"
  jq -e --slurpfile state "$snapshot/backup-state.json" '
    . as $actual |
    all($state[0].candidate.workloads[] | select(.name != "prometheus" and .name != "grafana" and .name != "kube-state-metrics");
      . as $wanted |
      any($actual.items[]; .metadata.name == $wanted.name
        and .spec.template.metadata.annotations["recipe-db/release"] == $state[0].candidate.artifact
        and .spec.replicas == $wanted.replicas
        and (.status.readyReplicas // 0) == $wanted.replicas))
    and any($actual.items[]; .metadata.name == "graphql"
      and any(.spec.template.spec.containers[]; .name == "graphql"
        and any(.env[]; .name == "MODE" and .value == "maintenance")))
  ' "$work/release-deployments.json" > /dev/null \
    || production_fail "candidate readiness or GraphQL access barrier could not be verified"
  release_state_write release-ready ready \
    "$(jq -cn --arg readyAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{candidateReadyAt:$readyAt}')" \
    || return 1
  cluster_operation_lock_update ready || return 1
  printf 'production: candidate ready in read-only maintenance; operator-directed reopen is required\n'
}

release_readonly_result() {
  local candidate=$2 result=$3 notes=$4 confirmation=$5 retry=false reconcile=false
  release_load_operation "$1" "$candidate"
  case "$(jq -r '.status + "/" + .phase' "$snapshot/backup-state.json")" in
    release-ready/ready)
      if jq -e '.readOnlyCheck.outcome == "passed"' "$snapshot/backup-state.json" > /dev/null; then
        release_require_lease_phase ready read-only-failed read-only-passed
        jq -e --arg lease "$release_lease_phase" '
          if $lease == "ready" then (.readOnlyCheckHistory // [] | length) == 0
          elif $lease == "read-only-failed" then .readOnlyCheckHistory[-1].outcome == "failed"
          else true end
        ' "$snapshot/backup-state.json" > /dev/null \
          || production_fail "read-only result does not match the previous Lease phase"
        reconcile=true
      else
        release_require_lease_phase ready
        jq -e '.readOnlyCheck == null' "$snapshot/backup-state.json" > /dev/null \
          || production_fail "a read-only check result is already recorded"
      fi
      ;;
    release-ready/read-only-failed)
      jq -e '.readOnlyCheck.outcome == "failed"' "$snapshot/backup-state.json" > /dev/null \
        || production_fail "read-only retry requires a recorded failed check"
      if [[ $release_lease_phase == ready ]]; then
        jq -e '(.readOnlyCheckHistory // [] | length) == 0' "$snapshot/backup-state.json" > /dev/null \
          || production_fail "read-only result does not match the previous Lease phase"
        reconcile=true
      else
        release_require_lease_phase read-only-failed
        if jq -e --arg result "$result" --arg notes "$notes" \
          '.readOnlyCheck.outcome == $result and .readOnlyCheck.notes == $notes' \
          "$snapshot/backup-state.json" > /dev/null \
          && [[ $confirmation == "READONLY-$backup_id-$result" ||
            $confirmation == "READONLY-RETRY-$backup_id-$result" ]]; then
          reconcile=true
        else
          retry=true
        fi
      fi
      ;;
    release-ready/read-only-unavailable)
      jq -e '.readOnlyCheck.outcome == "unavailable"' "$snapshot/backup-state.json" > /dev/null \
        || production_fail "read-only reconciliation requires a recorded unavailable check"
      release_require_lease_phase read-only-unavailable
      jq -e --arg result "$result" --arg notes "$notes" \
        '.readOnlyCheck.outcome == $result and .readOnlyCheck.notes == $notes' \
        "$snapshot/backup-state.json" > /dev/null \
        || production_fail "unavailable read-only result can only be reconciled with its original outcome and notes"
      reconcile=true
      ;;
    *) production_fail "read-only checks require a ready candidate" ;;
  esac
  [[ $result == passed || $result == failed || $result == unavailable ]] \
    || production_fail "read-only result must be passed, failed or unavailable"
  [[ -n $notes && ${#notes} -le 1000 && $notes != *$'\n'* ]] \
    || production_fail "read-only notes must be a non-empty single line of at most 1000 characters"
  if $reconcile; then
    jq -e --arg result "$result" --arg notes "$notes" \
      '.readOnlyCheck.outcome == $result and .readOnlyCheck.notes == $notes' \
      "$snapshot/backup-state.json" > /dev/null \
      || production_fail "reconciling a read-only result requires the recorded outcome and notes"
    retry=$(jq -r '(.readOnlyCheckHistory // [] | length) > 0' "$snapshot/backup-state.json")
  fi
  if $retry; then
    [[ $confirmation == "READONLY-RETRY-$backup_id-$result" ]] \
      || production_fail "read-only retry requires READONLY-RETRY-<holder>-<result> confirmation"
  else
    [[ $confirmation == "READONLY-$backup_id-$result" ]] \
      || production_fail "read-only checks require READONLY-<holder>-<result> confirmation"
  fi
  release_assert_candidate "$candidate"
  kube get deployments -o json > "$work/read-only-deployments.json" \
    || production_fail "cannot inspect candidate readiness before recording read-only checks"
  backup_validate_workload_images "$work/read-only-deployments.json" \
    || production_fail "candidate changed before read-only checks"
  release_validate_backend_modes "$work/read-only-deployments.json" \
    || production_fail "candidate backends are not in production mode"
  jq -e --slurpfile state "$snapshot/backup-state.json" '
    . as $actual |
    all($state[0].candidate.workloads[];
      . as $wanted |
      any($actual.items[];
        .metadata.name == $wanted.name
        and .spec.template.metadata.annotations["recipe-db/release"] == $state[0].candidate.artifact
        and (.spec.replicas // 0) == $wanted.replicas
        and (.status.readyReplicas // 0) == $wanted.replicas
        and (if .metadata.name == "graphql" then
          any(.spec.template.spec.containers[]; .name == "graphql"
            and any(.env[]; .name == "MODE" and .value == "maintenance"))
        else true end)))
  ' "$work/read-only-deployments.json" > /dev/null \
    || production_fail "candidate is not ready in read-only maintenance"
  local phase=ready lease_phase=read-only-passed
  if [[ $result == failed ]]; then
    phase=read-only-failed
    lease_phase=read-only-failed
  elif [[ $result == unavailable ]]; then
    phase=read-only-unavailable
    lease_phase=read-only-unavailable
  fi
  if $reconcile; then
    cluster_operation_lock_update "$lease_phase" \
      || production_fail "saved read-only result could not update the Lease; repeat this command to reconcile it"
    printf 'production: saved read-only result Lease handoff reconciled; access remains in maintenance\n'
    return 0
  fi
  release_state_write release-ready "$phase" \
    "$(jq -cn --arg outcome "$result" --arg notes "$notes" \
      --arg checkedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --argjson retry "$retry" --slurpfile prior "$snapshot/backup-state.json" \
      '{readOnlyCheckHistory:(($prior[0].readOnlyCheckHistory // []) +
          (if $retry then [$prior[0].readOnlyCheck] else [] end)),
        readOnlyCheck:{outcome:$outcome,notes:$notes,checkedAt:$checkedAt}}')" \
    || return 1
  cluster_operation_lock_update "$lease_phase" || return 1
  if [[ $result == failed ]]; then
    printf 'production: read-only checks failed; access remains in maintenance and reopening is refused\n'
  elif [[ $result == unavailable ]]; then
    printf 'production: read-only verifier unavailable; no checks were performed; explicit operator sign-off is required before reopening\n'
  else
    printf 'production: read-only checks passed; guarded reopening remains a separate operator action\n'
  fi
}

release_validate_backend_modes() {
  local deployments=$1
  application_project_metadata_to_jsonl "$release_root" "$work/candidate-projects.jsonl"
  jq -e --slurpfile projects "$work/candidate-projects.jsonl" '
    . as $actual |
    all($projects[] | select((.category == "api" or .category == "backend") and .name != "graphql");
      .name as $name |
      any($actual.items[]; .metadata.name == $name
        and any(.spec.template.spec.containers[]; .name == $name
          and ([.env[]? | select(.name == "MODE") | .value] == ["production"]))))
  ' "$deployments" > /dev/null
}

release_reblock_graphql_maintenance() {
  if kube set env deployment/graphql MODE=maintenance --containers=graphql > /dev/null \
    && kube rollout status deployment/graphql --timeout="${timeout}s"; then
    return 0
  fi
  printf 'production: GraphQL maintenance rollout failed; stopping GraphQL to preserve the client barrier\n' >&2
  kube scale deployment/graphql --replicas=0 > /dev/null
}

release_reopen() {
  local candidate=$2 confirmation=$3
  release_load_operation "$1" "$candidate"
  if ! [[ $(jq -r '.status + "/" + .phase' "$snapshot/backup-state.json") == "release-ready/ready" ||
  $(jq -r '.status + "/" + .phase' "$snapshot/backup-state.json") == "release-ready/read-only-unavailable" ]] \
    || ! jq -e '.readOnlyCheck.outcome == "passed" or .readOnlyCheck.outcome == "unavailable"' \
      "$snapshot/backup-state.json" > /dev/null; then
    production_fail "reopening requires a ready candidate and a passed or explicitly unavailable read-only result"
  fi
  case "$(jq -r '.readOnlyCheck.outcome' "$snapshot/backup-state.json")" in
    passed) release_require_lease_phase read-only-passed ;;
    unavailable) release_require_lease_phase read-only-unavailable ;;
  esac
  [[ $confirmation == "OPEN-$backup_id" ]] \
    || production_fail "reopening requires the operator's OPEN-<holder> confirmation"
  release_assert_candidate "$candidate"
  kube get deployments -o json > "$work/release-deployments.json" \
    || production_fail "cannot inspect candidate readiness before reopening"
  backup_validate_workload_images "$work/release-deployments.json" \
    || production_fail "candidate changed before reopening"
  release_validate_backend_modes "$work/release-deployments.json" \
    || production_fail "candidate backends are not in production mode"
  jq -e --slurpfile state "$snapshot/backup-state.json" '
    . as $actual |
    all($state[0].candidate.workloads[];
      . as $wanted |
      any($actual.items[];
        .metadata.name == $wanted.name
        and .spec.template.metadata.annotations["recipe-db/release"] == $state[0].candidate.artifact
        and (.spec.replicas // 0) == $wanted.replicas
        and (.status.readyReplicas // 0) == $wanted.replicas
        and (if .metadata.name == "graphql" then
          any(.spec.template.spec.containers[]; .name == "graphql"
            and any(.env[]; .name == "MODE" and .value == "maintenance"))
        else true end)))
  ' "$work/release-deployments.json" > /dev/null \
    || production_fail "candidate GraphQL barrier is not ready"
  render
  production_secrets
  kube get secret recipe-db-runtime -o json > "$work/reopen-runtime-secret.json" \
    || production_fail "cannot inspect the retained runtime Secret before reopening"
  jq -e --arg ns "$namespace" '
    .metadata.namespace == $ns
    and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
  ' "$work/reopen-runtime-secret.json" > /dev/null \
    || production_fail "retained runtime Secret is not owned by this application namespace"
  jq -er '.data["graphql-ingress-secret"] | @base64d |
    select(test("^[A-Za-z0-9_-]{43}$"))' "$work/reopen-runtime-secret.json" \
    > "$work/graphql-ingress-secret" \
    || production_fail "retained GraphQL ingress credential is invalid; refusing to reopen"
  jq -er '.data["typesense-api-key"] | @base64d |
    select(test("^[0-9a-f]{64}$"))' "$work/reopen-runtime-secret.json" \
    > "$work/typesense-api-key" \
    || production_fail "retained Typesense credential is invalid; refusing to reopen"
  if $monitoring_enabled; then
    production_read_grafana_password "$work/reopen-runtime-secret.json"
  fi
  routes
  annotate_credentials
  release_mutation_started=true
  release_state_write release-ready ready \
    "$(jq -cn --arg startedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{publicAccessMayHaveOpenedAt:$startedAt}')" || return 1
  cluster_operation_lock_update reopening || return 1
  kube set env deployment/graphql MODE=production --containers=graphql > /dev/null || return 1
  if ! kube rollout status deployment/graphql --timeout="${timeout}s"; then
    release_reblock_graphql_maintenance || true
    release_state_write recovery-required reopen-failed '{}' || true
    cluster_operation_lock_update recovery-required || true
    production_fail "candidate reopen failed; access was reblocked where possible and recovery state and Lease remain"
  fi
  if ! restore_open_public_ingress; then
    release_reblock_graphql_maintenance || true
    release_state_write recovery-required ingress-reopen-failed '{}' || true
    cluster_operation_lock_update recovery-required || true
    production_fail "candidate ingress could not be reopened; GraphQL was reblocked where possible and recovery state and Lease remain"
  fi
  release_state_write access-open operator-reopened \
    "$(jq -cn --arg openedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{accessOpenedAt:$openedAt}')" \
    || return 1
  cluster_operation_lock_update operator-reopened || return 1
  if ! (
    render || exit 1
    $monitoring_enabled || exit 0
    yq 'select(.kind == "Deployment" and
      (.metadata.name == "prometheus" or .metadata.name == "grafana" or .metadata.name == "kube-state-metrics"))' \
      "$work/rendered.yml" > "$work/monitoring-workloads.yml" \
      && kube apply -f "$work/monitoring-workloads.yml" > /dev/null \
      && provision_monitoring_share false
  ); then
    printf 'production: warning: monitoring upgrade or sharing failed; application access remains open\n' >&2
  fi
  if jq -e '.readOnlyCheck.outcome == "unavailable"' "$snapshot/backup-state.json" > /dev/null; then
    printf 'production: application access reopened by explicit operator sign-off without read-only verification; run write checks and record their result\n'
  else
    printf 'production: application access reopened by operator instruction; run write checks and record their result\n'
  fi
}

release_disposition() {
  local candidate=$2 disposition=$3 confirmation=$4
  release_load_operation "$1" "$candidate"
  jq -e '.status == "access-open"
    and (.phase == "operator-reopened" or .phase == "website-passed"
      or .phase == "website-failed" or .phase == "website-unavailable")
    and .postCheckDisposition == null' "$snapshot/backup-state.json" > /dev/null \
    || production_fail "post-check disposition requires operator-reopened access"
  release_require_lease_phase operator-reopened website-passed website-failed website-unavailable
  [[ $disposition == close-access || $disposition == temporary-fix || $disposition == accept-partial-failure ]] \
    || production_fail "disposition must be close-access, temporary-fix or accept-partial-failure"
  [[ $confirmation == "DISPOSITION-$backup_id-$disposition" ]] \
    || production_fail "disposition requires DISPOSITION-<holder>-<choice> confirmation"
  release_assert_candidate "$candidate"
  release_mutation_started=true
  if [[ $disposition == close-access ]]; then
    cluster_operation_lock_update access-closing || return 1
    backup_reblock_graphql || {
      release_state_write recovery-required close-access-failed '{}' || true
      cluster_operation_lock_update recovery-required || true
      production_fail "application access could not be verified closed; recovery state and Lease remain"
    }
  fi
  if [[ $disposition == temporary-fix ]]; then
    cluster_operation_lock_update access-closing || return 1
    backup_reblock_graphql || {
      release_state_write recovery-required close-access-failed '{}' || true
      cluster_operation_lock_update recovery-required || true
      production_fail "application access could not be verified closed; recovery state and Lease remain"
    }
    kube get deployments -o json > "$work/temporary-fix-deployments.json" \
      || production_fail "cannot inspect candidate workloads before temporary-fix handoff"
    jq -c '[.items[].metadata.name | select(. != "graphql" and . != "prometheus" and . != "grafana" and . != "kube-state-metrics")]' \
      "$work/temporary-fix-deployments.json" > "$work/temporary-fix-workloads.json" \
      || return 1
    backup_stop "$(< "$work/temporary-fix-workloads.json")" || return 1
    backup_wait_selected_pvcs_unmounted || return 1
  fi
  release_state_write post-check-disposition "$disposition" \
    "$(jq -cn --arg disposition "$disposition" \
      --arg recordedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{postCheckDisposition:{choice:$disposition,recordedAt:$recordedAt}}')" \
    || return 1
  cluster_operation_lock_update "post-check-$disposition" || return 1
  printf 'production: post-check disposition recorded as %s; recovery remains operator-directed and the Lease is retained\n' "$disposition"
}

release_website_result() {
  local candidate=$2 result=$3 notes=$4 confirmation=$5
  release_load_operation "$1" "$candidate"
  [[ $(jq -r '.status + "/" + .phase' "$snapshot/backup-state.json") == "access-open/operator-reopened" ]] \
    || production_fail "website result requires reopened candidate access"
  release_require_lease_phase operator-reopened
  [[ $result == passed || $result == failed || $result == unavailable ]] \
    || production_fail "website result must be passed, failed or unavailable"
  [[ -n $notes && ${#notes} -le 1000 && $notes != *$'\n'* ]] \
    || production_fail "website notes must be a non-empty single line of at most 1000 characters"
  [[ $confirmation == "WEBSITE-$backup_id-$result" ]] \
    || production_fail "website result requires WEBSITE-<holder>-<result> confirmation"
  jq -e '.websiteCheck == null' "$snapshot/backup-state.json" > /dev/null \
    || production_fail "a website result is already recorded"
  release_assert_candidate "$candidate"
  release_state_write access-open "website-$result" \
    "$(jq -cn --arg outcome "$result" --arg notes "$notes" \
      --arg checkedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{websiteCheck:{outcome:$outcome,notes:$notes,checkedAt:$checkedAt}}')" \
    || return 1
  cluster_operation_lock_update "website-$result" || return 1
  if [[ $result == failed ]]; then
    printf 'production: website check failed; no post-release backup or schedule enablement is allowed; choose an operator-directed disposition\n'
  elif [[ $result == unavailable ]]; then
    printf 'production: read-write verifier unavailable; website behavior was not verified; explicit partial-failure disposition is required before post-release backup or acceptance\n'
  else
    printf 'production: operator recorded website acceptance; backup alignment and verified-upload are still required\n'
  fi
}

release_backup_capture() {
  local candidate=$2 release_snapshot=$1 release_holder post_snapshot post_backup_id
  local config_sha old_artifact
  release_load_operation "$release_snapshot" "$candidate"
  release_holder=$backup_id
  jq -e '((
      .status == "access-open" and .phase == "website-passed"
      and .websiteCheck.outcome == "passed"
    ) or (
      .status == "post-check-disposition" and .phase == "accept-partial-failure"
      and (.websiteCheck.outcome == "failed" or .websiteCheck.outcome == "unavailable")
      and .postCheckDisposition.choice == "accept-partial-failure"
    )) and .postReleaseBackup == null' "$snapshot/backup-state.json" > /dev/null \
    || production_fail "post-release backup requires a passed website check or explicit partial-failure acceptance of a failed or unavailable check"
  release_require_lease_phase website-passed post-check-accept-partial-failure
  release_assert_candidate "$candidate"
  render
  [[ $candidate != "$(jq -r .source.artifact "$snapshot/backup-state.json")" ]] \
    || production_fail "post-release backup requires a different immutable release artifact"
  old_artifact=$artifact
  post_snapshot="$release_snapshot/post-release-backup"
  [[ ! -e $post_snapshot && ! -L $post_snapshot ]] \
    || production_fail "post-release backup destination already exists; inspect retained state"
  application_project_metadata_to_jsonl "$release_root" "$work/projects.jsonl"
  storage_class=$(jq -r .storageClass "$work/config.json")
  backup_role_inventory
  backup_capture_workloads "$candidate"
  backup_require_active_participants "$work/prior-workloads.json" "$work/backup-pvcs.jsonl" \
    || production_fail "post-release backup cannot start its saved participants"
  mkdir -m 700 -- "$post_snapshot" || production_fail "could not create post-release backup directory"
  copy_image=$(jq -r '.infrastructure.maintenance' "$work/config.json")
  backup_check_capacity "$post_snapshot"
  post_backup_id="backup-$(date -u +%Y%m%d%H%M%S)-$$"
  config_sha=$(sha256sum "$work/config.json")
  config_sha=${config_sha%% *}
  jq -n --arg id "$post_backup_id" --arg target "$target" --arg cluster "$cluster" \
    --arg context "$context" --arg namespace "$namespace" --arg artifact "$candidate" \
    --arg revision "$revision" --arg startedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --slurpfile workloads "$work/prior-workloads.json" \
    --slurpfile pvcs "$work/backup-pvcs.jsonl" \
    --slurpfile maintenance "$work/maintenance-workloads.json" \
    --arg configSha256 "$config_sha" \
    '{stateVersion:2,backupId:$id,status:"in-progress",phase:"prepared",startedAt:$startedAt,
      source:{target:$target,cluster:$cluster,context:$context,namespace:$namespace,
        artifact:$artifact,revision:$revision},
      configSha256:$configSha256,priorWorkloads:$workloads[0],
      maintenanceWorkloads:$maintenance[0],selectedPVCs:$pvcs}' > "$post_snapshot/backup-state.json" \
    || production_fail "could not persist post-release backup recovery state"
  snapshot=$post_snapshot
  backup_id=$post_backup_id
  artifact=$candidate
  require_storage_versions=true
  release_mutation_started=true
  if ! backup_run_locked "$candidate"; then
    if ! backup_restore_production; then
      snapshot=$release_snapshot
      backup_id=$release_holder
      artifact=$old_artifact
      release_state_write recovery-required post-release-backup-recovery-required '{}' || true
      cluster_operation_lock_update recovery-required || true
      production_fail "post-release capture failed and candidate recovery is incomplete; access barrier, progress and Lease are retained"
    fi
    snapshot=$release_snapshot
    backup_id=$release_holder
    artifact=$old_artifact
    release_state_write recovery-required post-release-backup-failed '{}' || true
    cluster_operation_lock_update recovery-required || true
    production_fail "post-release capture failed; recovery state and Lease are retained"
  fi
  if ! backup_restore_production; then
    snapshot=$release_snapshot
    backup_id=$release_holder
    artifact=$old_artifact
    release_state_write recovery-required post-release-backup-recovery-required '{}' || true
    cluster_operation_lock_update recovery-required || true
    production_fail "post-release capture completed but candidate recovery failed; access barrier and Lease are retained"
  fi
  if ! backup_write_manifest; then
    snapshot=$release_snapshot
    backup_id=$release_holder
    artifact=$old_artifact
    release_state_write recovery-required post-release-backup-manifest-failed '{}' || true
    cluster_operation_lock_update recovery-required || true
    production_fail "post-release archive could not be finalized; progress state and Lease are retained"
  fi
  jq -e 'all(.inventory[]; any(.files[];
    .path == "storage-version" and (.storageVersion | type == "number" and . > 0)))' \
    "$post_snapshot/manifest.json" > /dev/null || {
    snapshot=$release_snapshot
    backup_id=$release_holder
    artifact=$old_artifact
    release_state_write recovery-required post-release-storage-version-failed '{}' || true
    cluster_operation_lock_update recovery-required || true
    production_fail "complete post-release backup lacks an actual storage-version marker for every stateful service"
  }
  if ! restore_open_public_ingress; then
    snapshot=$release_snapshot
    backup_id=$release_holder
    artifact=$old_artifact
    release_state_write recovery-required post-release-ingress-reopen-failed '{}' || true
    cluster_operation_lock_update recovery-required || true
    production_fail "post-release snapshot is verified but public ingress could not be restored; state and Lease are retained"
  fi
  rm -f -- "$post_snapshot/backup-state.json" || return 1
  snapshot=$release_snapshot
  backup_id=$release_holder
  artifact=$old_artifact
  require_storage_versions=false
  release_state_write access-open post-release-backup-captured \
    "$(jq -cn --arg id "$post_backup_id" --arg candidate "$candidate" \
      --arg revision "$(jq -r '.candidate.revision' "$snapshot/backup-state.json")" \
      --arg path "$post_snapshot" --arg capturedAt "$(jq -r .capturedAt "$post_snapshot/manifest.json")" \
      '{postReleaseBackup:{backupId:$id,artifact:$candidate,revision:$revision,
        snapshotPath:$path,capturedAt:$capturedAt,status:"captured"}}')" \
    || return 1
  cluster_operation_lock_update post-release-backup-captured || return 1
  printf 'production: post-release snapshot captured and storage-version markers verified; upload with recipe-db-backup-upload release-upload\n'
}

release_backup_verify() {
  local candidate=$2 status=$3 confirmation=$4 post_snapshot versions
  release_load_operation "$1" "$candidate"
  jq -e '.status == "access-open" and .phase == "post-release-backup-captured"
    and .postReleaseBackup.status == "captured"
    and .postReleaseBackup.uploadStatus == "verified-upload"' "$snapshot/backup-state.json" > /dev/null \
    || production_fail "post-release backup verification requires a completed capture"
  release_require_lease_phase post-release-backup-captured
  [[ $status == verified-upload ]] \
    || production_fail "a changed release artifact requires post-release verified-upload"
  post_snapshot=$(jq -er '.postReleaseBackup.snapshotPath' "$snapshot/backup-state.json")
  [[ $post_snapshot == "$snapshot/post-release-backup" && -d $post_snapshot &&
    ! -L $post_snapshot/manifest.json ]] \
    || production_fail "post-release backup snapshot path is invalid"
  jq -e --arg candidate "$candidate" --arg id "$(jq -r .postReleaseBackup.backupId "$snapshot/backup-state.json")" '
    .source.artifact == $candidate and .backupId == $id
    and all(.inventory[]; any(.files[];
      .path == "storage-version" and (.storageVersion | type == "number" and . > 0)))
  ' "$post_snapshot/manifest.json" > /dev/null \
    || production_fail "post-release backup does not match the candidate or lacks actual storage-version markers"
  [[ $confirmation == "UPLOADED-$(jq -r .postReleaseBackup.backupId "$snapshot/backup-state.json")-verified-upload" ]] \
    || production_fail "backup verification requires UPLOADED-<backup-id>-verified-upload confirmation"
  versions=$(jq -c '[.inventory[] | {
    service,
    version:(.files[] | select(.path == "storage-version") | .storageVersion)
  }] | sort_by(.service)' "$post_snapshot/manifest.json") \
    || production_fail "could not record storage-version results"
  release_state_write access-open post-release-backup-verified \
    "$(jq -cn --argjson versions "$versions" --arg status "$status" \
      --arg checkedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --argjson backup "$(jq -c .postReleaseBackup "$snapshot/backup-state.json")" \
      '{postReleaseBackup:($backup + {status:$status,storageVersions:$versions,verifiedAt:$checkedAt})}')" \
    || return 1
  cluster_operation_lock_update post-release-backup-verified || return 1
  printf 'production: post-release backup remotely verified with verified-upload; operator acceptance is still required\n'
}

release_accept() {
  local candidate=$2 confirmation=$3
  release_load_operation "$1" "$candidate"
  jq -e '.status == "access-open" and .phase == "post-release-backup-verified"
    and (
      .websiteCheck.outcome == "passed"
      or ((.websiteCheck.outcome == "failed" or .websiteCheck.outcome == "unavailable")
        and .postCheckDisposition.choice == "accept-partial-failure")
    )
    and .postReleaseBackup.status == "verified-upload"
    and (.acceptedAt == null)' "$snapshot/backup-state.json" > /dev/null \
    || production_fail "release acceptance requires a passed website check or explicit partial-failure acceptance, plus verified-upload post-release backup"
  release_require_lease_phase post-release-backup-verified
  [[ $confirmation == "ACCEPT-$backup_id" ]] \
    || production_fail "release acceptance requires ACCEPT-<holder> confirmation"
  release_assert_candidate "$candidate"
  release_state_write release-accepted operator-accepted \
    "$(jq -cn --arg acceptedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{acceptedAt:$acceptedAt}')" \
    || return 1
  cluster_operation_lock_update release-accepted || return 1
  printf 'production: operator accepted the release; publish its sequential GitHub Release before finalization\n'
}

release_finalize_migration_jobs() {
  local candidate=$1 allow_missing=false marker expected_names name job_json
  jq -e --arg candidate "$candidate" '
    .migrationResult.artifact == $candidate
    and (.migrationResult.outcome == "migration-succeeded"
      or .migrationResult.outcome == "no-migration-required")
    and .migrationExecution.status == .migrationResult.outcome
    and all(.migrationExecution.transitions[]?; .status == "completed")
  ' "$snapshot/backup-state.json" > /dev/null \
    || production_fail "release migration result is failed, uncertain, or does not match the candidate"
  release_migration_load_metadata "$candidate"
  expected_names=$(jq -c --arg revision "$revision" '
    [.migrations[] | "migration-" + $revision[0:12] + "-" + .image[-40:]]
  ' "$work/pulled/release.json") \
    || production_fail "cannot list candidate migration Jobs"
  marker=$(jq -c '.migrationJobsCleanup // empty' "$snapshot/backup-state.json")
  if [[ -n $marker ]]; then
    jq -e --arg candidate "$candidate" --arg revision "$revision" \
      --argjson jobs "$expected_names" '
      .artifact == $candidate and .revision == $revision and .jobs == $jobs
      and (.status == "pending" or .status == "complete")
    ' <<< "$marker" > /dev/null \
      || production_fail "saved migration cleanup state does not match this candidate"
    allow_missing=true
  fi

  kube get jobs -o json > "$work/all-migration-jobs.json" \
    || production_fail "cannot inspect migration Jobs before release cleanup"
  jq -e '.items | type == "array"' "$work/all-migration-jobs.json" > /dev/null \
    || production_fail "migration Job inventory is invalid"
  jq --arg candidate "$candidate" --argjson names "$expected_names" '
    {items:[.items[] | select(
      .metadata.annotations["recipe-db/release"] == $candidate
      or (.metadata.name as $name | ($names | index($name)) != null)
    )]}
  ' "$work/all-migration-jobs.json" > "$work/finalize-migration-jobs.json" \
    || production_fail "cannot select candidate migration Jobs"
  jq -e --arg candidate "$candidate" --arg revision "$revision" \
    --argjson names "$expected_names" '
    all(.items[];
      .metadata.annotations["recipe-db/release"] == $candidate
      and .metadata.annotations["recipe-db/revision"] == $revision
      and ((.metadata.name as $name | ($names | index($name)) != null)))
  ' "$work/finalize-migration-jobs.json" > /dev/null \
    || production_fail "candidate migration Job does not match the release and revision"
  if [[ $lease_present == false ]]; then
    [[ $(jq -r '.migrationJobsCleanup.status // ""' "$snapshot/backup-state.json") == complete ]] \
      || production_fail "migration Job cleanup was not recorded before release ownership was removed"
    jq -e '(.items | length) == 0' "$work/finalize-migration-jobs.json" > /dev/null \
      || production_fail "candidate migration Jobs remain after release ownership was removed"
    return 0
  fi

  release_migration_load_jobs "$allow_missing" "$work/finalize-migration-jobs.json"
  while IFS= read -r name; do
    job_json=$(jq -ce --arg name "$name" \
      '[.items[] | select(.metadata.name == $name)] | if length == 1 then .[0] else empty end' \
      "$work/migration-jobs.json") || {
      [[ $allow_missing == true ]] && continue
      production_fail "candidate migration Job $name is missing"
    }
    jq -e '(.status.active // 0) == 0
      and (.status.failed // 0) == 0
      and all(.status.conditions[]?; .type != "Failed" or .status != "True")
      and (.spec.suspend == true
        or (.status.succeeded // 0) > 0
        or any(.status.conditions[]?; .type == "Complete" and .status == "True"))' \
      <<< "$job_json" > /dev/null \
      || production_fail "candidate migration Job $name is failed, active, or uncertain"
    release_migration_worker_pods "$name"
    jq -e 'all(.items[]; .status.phase == "Succeeded"
      and all(.status.containerStatuses[]?;
        .state.terminated.exitCode == 0))' "$work/migration-worker-pods.json" > /dev/null \
      || production_fail "candidate migration Job $name has active or uncertain workers"
  done < <(jq -r --arg revision "$revision" \
    '.migrations[] | "migration-" + $revision[0:12] + "-" + .image[-40:]' \
    "$work/pulled/release.json")

  if [[ -z $marker ]]; then
    release_state_write release-published published-cleanup-pending \
      "$(jq -cn --arg candidate "$candidate" --arg revision "$revision" \
        --argjson jobs "$expected_names" \
        '{migrationJobsCleanup:{artifact:$candidate,revision:$revision,jobs:$jobs,status:"pending"}}')" \
      || production_fail "could not retain candidate migration cleanup intent"
    cluster_operation_lock_update release-published \
      || production_fail "could not retain release ownership for migration cleanup"
  fi
  while IFS= read -r name; do
    job_json=$(jq -ce --arg name "$name" \
      '[.items[] | select(.metadata.name == $name)] | if length == 1 then .[0] else empty end' \
      "$work/migration-jobs.json") || continue
    release_migration_worker_pods "$name"
    jq -e 'all(.items[]; .status.phase == "Succeeded"
      and all(.status.containerStatuses[]?;
        .state.terminated.exitCode == 0))' "$work/migration-worker-pods.json" > /dev/null \
      || production_fail "candidate migration Job $name has active or uncertain workers"
    kube delete job "$name" --wait=true --timeout="${timeout}s" > /dev/null \
      || production_fail "could not remove candidate migration Job $name; release state and Lease are retained"
  done < <(jq -r --arg revision "$revision" \
    '.migrations[] | "migration-" + $revision[0:12] + "-" + .image[-40:]' \
    "$work/pulled/release.json")

  kube get jobs -o json > "$work/all-migration-jobs.json" \
    || production_fail "cannot verify candidate migration Job cleanup"
  jq -e --arg candidate "$candidate" --argjson names "$expected_names" '
    all(.items[];
      .metadata.annotations["recipe-db/release"] != $candidate
      and (.metadata.name as $name | ($names | index($name)) == null))
  ' "$work/all-migration-jobs.json" > /dev/null \
    || production_fail "candidate migration Jobs remain after cleanup; release state and Lease are retained"
  release_state_write release-published published-cleanup-pending \
    "$(jq -cn --arg candidate "$candidate" --arg revision "$revision" \
      --argjson jobs "$expected_names" \
      --arg completedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
      {migrationJobsCleanup:{artifact:$candidate,revision:$revision,jobs:$jobs,
        status:"complete",completedAt:$completedAt}}')" \
    || production_fail "candidate migration Jobs were removed but cleanup completion could not be recorded"
}

release_finalize() {
  local candidate=$2 tag=$3 confirmation=$4 old_release current api_url
  local page=1
  local lease_present=false
  snapshot=$1
  backup_load_state "$snapshot"
  release_assert_tooling
  [[ $confirmation == "PUBLISHED-$backup_id-$tag" ]] \
    || production_fail "release finalization requires PUBLISHED-<holder>-<tag> confirmation"
  [[ $tag =~ ^v[1-9][0-9]*$ ]] \
    || production_fail "GitHub release tag must be a sequential vN tag"
  jq -e --arg candidate "$candidate" '
    (.status == "release-accepted" and .phase == "operator-accepted")
    or (.status == "release-published" and .phase == "published-cleanup-pending")
  ' "$snapshot/backup-state.json" > /dev/null \
    || production_fail "release finalization requires explicit operator acceptance"
  jq -e --arg candidate "$candidate" '
    .candidate.artifact == $candidate
    and (
      .websiteCheck.outcome == "passed"
      or ((.websiteCheck.outcome == "failed" or .websiteCheck.outcome == "unavailable")
        and .postCheckDisposition.choice == "accept-partial-failure")
    )
    and .postReleaseBackup.status == "verified-upload"
    and (.acceptedAt | type == "string" and length > 0)
  ' "$snapshot/backup-state.json" > /dev/null \
    || production_fail "release acceptance evidence is incomplete"
  old_release=$(jq -er .source.artifact "$snapshot/backup-state.json")
  pull_release "$old_release"
  [[ $revision = "$(jq -r .source.revision "$snapshot/backup-state.json")" ]] \
    || production_fail "original release revision changed"
  release_assert_candidate "$candidate"
  connect
  current=$(cluster_operation_lock_status) || production_fail "cannot inspect release Lease before cleanup"
  if [[ -n $current ]]; then
    jq -e --arg holder "$backup_id" --arg release "$old_release" '
      .spec.holderIdentity == $holder
      and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
      and .metadata.annotations["recipe-db/operation"] == "backup"
      and .metadata.annotations["recipe-db/release"] == $release
      and (.metadata.annotations["recipe-db/phase"] == "release-accepted"
        or .metadata.annotations["recipe-db/phase"] == "release-published")
    ' <<< "$current" > /dev/null || production_fail "release Lease does not match accepted operation"
    cluster_operation_lock_holder=$backup_id
    lock_holder=$backup_id
    locked=true
    retain_lock=true
    lease_present=true
  else
    jq -e --arg tag "$tag" '.status == "release-published"
      and .publishedRelease.tag == $tag' "$snapshot/backup-state.json" > /dev/null \
      || production_fail "release Lease is absent without a recorded successful publication"
  fi
  curl -fsS --max-time 20 -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' \
    "https://api.github.com/repos/dhhyi/recipe-db/releases/tags/$tag" \
    > "$work/github-release.json" \
    || production_fail "GitHub has not confirmed the release; temporary state and Lease are retained"
  jq -e --arg tag "$tag" --arg revision "$(jq -r '.candidate.revision' "$snapshot/backup-state.json")" \
    --arg candidate "$candidate" \
    --arg artifactLink "https://ghcr.io/v2/dhhyi/recipe-db-releases/manifests/${candidate##*@}" '
    .tag_name == $tag and .target_commitish == $revision
    and .draft == false and .prerelease == false
    and (.published_at | type == "string" and length > 0)
    and (.html_url | startswith("https://github.com/dhhyi/recipe-db/releases/tag/"))
    and (.body | type == "string" and contains($candidate) and contains($artifactLink))
  ' "$work/github-release.json" > /dev/null \
    || production_fail "published GitHub Release does not match the candidate artifact and revision"
  mkdir "$work/github-release-pages"
  while :; do
    curl -fsS --max-time 20 -H 'Accept: application/vnd.github+json' \
      -H 'X-GitHub-Api-Version: 2022-11-28' \
      "https://api.github.com/repos/dhhyi/recipe-db/releases?per_page=100&page=$page" \
      > "$work/github-release-pages/$page.json" \
      || production_fail "cannot verify sequential GitHub releases; temporary state and Lease are retained"
    jq -e 'type == "array"' "$work/github-release-pages/$page.json" > /dev/null \
      || production_fail "GitHub release listing is invalid; temporary state and Lease are retained"
    [[ $(jq length "$work/github-release-pages/$page.json") -eq 100 ]] || break
    page=$((page + 1))
  done
  jq -se --arg tag "$tag" '
    add | map(select(.draft == false and .prerelease == false)) |
    if all(.[]; .tag_name | test("^v[1-9][0-9]*$")) then
      map(.tag_name | ltrimstr("v") | tonumber) | sort |
      length > 0 and index($tag | ltrimstr("v") | tonumber) != null
      and . == [range(1; (max + 1))]
    else false end
  ' "$work/github-release-pages/"*.json > /dev/null \
    || production_fail "GitHub release numbers are not contiguous; temporary state and Lease are retained"
  api_url=$(jq -r .html_url "$work/github-release.json")
  if $lease_present; then
    release_state_write release-published published-cleanup-pending \
      "$(jq -cn --arg tag "$tag" --arg url "$api_url" \
        --arg verifiedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{publishedRelease:{tag:$tag,url:$url,verifiedAt:$verifiedAt}}')" \
      || return 1
    cluster_operation_lock_update release-published || return 1
  fi
  release_finalize_migration_jobs "$candidate"
  if $lease_present; then
    release_private_file prune \
      || production_fail "published release is verified but Pi temporary data cleanup failed; Lease remains"
    find "$snapshot" -mindepth 1 -maxdepth 1 ! -name backup-state.json \
      -exec rm -rf -- {} + || production_fail "published release is verified but temporary data cleanup failed; Lease and progress state remain"
    cluster_operation_lock_release "$backup_id" \
      || production_fail "published release is verified but the release Lease could not be removed; progress state remains"
    locked=false
    retain_lock=false
  fi
  rm -f -- "$snapshot.previous-runtime-secret.json" "$snapshot.previous-runtime-secret.next" \
    || production_fail "published release is verified; retained credential cleanup failed"
  rm -f -- "$snapshot/backup-state.json" \
    || production_fail "published release is verified and Lease is released; retry cleanup of the remaining state file"
  rmdir -- "$snapshot" \
    || production_fail "published release is verified and Lease is released; retry cleanup of the remaining state directory"
  release_private_file finalize \
    || production_fail "published release is verified and Lease is released; retry Pi private state cleanup"
  printf 'production: GitHub Release %s is confirmed; temporary release data and operation Lease were removed\n' "$tag"
}

backup_establish_barrier() {
  local replicas original_identities original_deployments
  cluster_operation_lock_update barrier || return 1
  barrier_touched=true
  restore_apply_public_ingress_barrier || return 1
  restore_verify_installed_public_barrier || return 1
  backup_stop '["graphql"]' || return 1
  original_identities="$backup_transition_dir/original-identities.json"
  original_deployments="$backup_transition_dir/initial-deployments.json"
  kube set env deployment/graphql MODE=backup --containers=graphql > /dev/null || return 1
  replicas=$(jq -er '.[] | select(.name == "graphql") | .replicas' "$work/prior-workloads.json") || return 1
  kube scale deployment/graphql "--replicas=$replicas" > /dev/null || return 1
  kube rollout status deployment/graphql --timeout="${timeout}s" || return 1
  backup_verify_graphql_barrier "$replicas" "$original_identities" "$original_deployments" || return 1
  barrier_established=true
  [[ $command == maintenance-restore ]] || backup_state_write barrier graphql-barrier || return 1
}

backup_verify_graphql_barrier() {
  local replicas=$1 identities=$2 initial=$3 deadline=$((SECONDS + timeout)) result
  local backup_transition_dir="$work/graphql-barrier-verification"
  mkdir -p "$backup_transition_dir" || return 1
  : > "$backup_transition_dir/barrier.jsonl"
  kube get deployments -o json > "$backup_transition_dir/barrier-deployments.json" || return 1
  jq -e --slurpfile initial "$initial" '
    def normalize: .spec.containers |= map(.env = ((.env // []) | sort_by(.name)));
    [$initial[0].items[] | select(.metadata.name == "graphql")] as $old |
    [.items[] | select(.metadata.name == "graphql")] as $current |
    ($old | length) == 1 and ($current | length) == 1
    and $current[0].metadata.uid == $old[0].metadata.uid
    and ([$old[0].spec.template.spec.containers[] | select(.name == "graphql")] | length) == 1
    and ($current[0].spec.template | normalize) ==
      ($old[0].spec.template |
        .spec.containers |= map(if .name == "graphql" then
          .env = ([.env[]? | select(.name != "MODE")] + [{name:"MODE",value:"backup"}])
          else . end) | normalize)
  ' "$backup_transition_dir/barrier-deployments.json" > /dev/null || {
    printf 'production: GraphQL backup barrier differs from the original workload\n' >&2
    return 1
  }
  jq -cn --argjson replicas "$replicas" \
    '[{name:"graphql",replicas:$replicas,mode:"backup"}]' > "$backup_transition_dir/desired.json" || return 1
  jq -c '.items[] | select(.metadata.name == "graphql")' \
    "$backup_transition_dir/barrier-deployments.json" > "$backup_transition_dir/submitted.jsonl" || return 1
  cp "$identities" "$backup_transition_dir/original-identities.json" || return 1
  while :; do
    if backup_transition_check; then return 0; else result=$?; fi
    if ((result == 2 || SECONDS >= deadline)); then
      printf 'production: GraphQL backup barrier could not be verified\n' >&2
      return 1
    fi
    sleep 1
  done
}

backup_run_locked() {
  backup_require_active_participants "$work/prior-workloads.json" "$work/backup-pvcs.jsonl" || return 1
  backup_establish_barrier || return 1
  cluster_operation_lock_update backend-transition || return 1
  backup_start_modes || return 1
  backup_state_write backup-mode backend-backup-mode || return 1
  backup_cleanup_job || return 1
  backup_state_write cleanup-complete cleanup-complete || return 1
  if [[ $command = backup-enter ]]; then
    printf 'production: backup mode entered; holder=%s; recovery state=%s/backup-state.json\n' \
      "$lock_holder" "$snapshot"
    return 0
  fi
  backup_scale_zero || return 1
  backup_state_write writers-stopped writers-stopped || return 1
  backup_capture || return 1
}

cutover_capture_snapshot() {
  local state=$1 destination=$2 target_artifact=$3 target_revision=$4
  local parent canonical_parent current status_file original_backup_id capture_id snapshot
  [[ $target == local ]] || production_fail "cutover capture is restricted to an isolated local cluster"
  [[ $destination = /* && ! -e $destination && ! -L $destination ]] \
    || production_fail "cutover snapshot must be a new absolute directory"
  parent=$(dirname "$destination")
  canonical_parent=$(realpath -e "$parent") || production_fail "cutover snapshot parent is inaccessible"
  [[ -d $parent && $canonical_parent == "$parent" && $(stat -c %u "$parent") == "$EUID" &&
  $((8#$(stat -c %a "$parent") & 077)) == 0 ]] \
    || production_fail "cutover snapshot parent must be an operator-owned private directory"
  case "$destination/" in
    "$root/.secrets/"* | /var/lib/rancher/*)
      production_fail "cutover snapshot must be outside credentials, runtime and production storage"
      ;;
  esac
  if [[ -n ${storage_data_root:-} ]]; then
    case "$destination/" in
      "$storage_data_root/"*)
        production_fail "cutover snapshot must be outside credentials, runtime and production storage"
        ;;
    esac
  fi
  [[ -f $state/restore-state.json && ! -L $state/restore-state.json ]] \
    || production_fail "cutover capture requires the retained read-only restore state"
  jq -e --arg artifact "$target_artifact" --arg revision "$target_revision" '
    .target == "local" and .artifact == $artifact and .revision == $revision
    and .status == "awaiting-signoff" and .phase == "pending-signoff"
    and .import.status == "complete"
    and (.readChecks.status == "passed" or .readChecks.status == "unavailable")
    and .writesMayHaveOpened == false
    and .cutover.sourceRelease != null and .cutover.sourceRevision != null
  ' "$state/restore-state.json" > /dev/null \
    || production_fail "cutover capture requires a complete import with passed or unavailable read checks"
  original_backup_id=$(jq -er .backupId "$state/restore-state.json")
  lock_holder=$(jq -er .holder "$state/restore-state.json")
  cluster_operation_lock_holder=$lock_holder
  restore_state=$state
  restore_operation_lease_uid=$(jq -er .leaseUid "$state/restore-state.json")
  artifact=$target_artifact
  revision=$target_revision
  snapshot=$destination
  capture_id="backup-$(date -u +%Y%m%d%H%M%S)-$$"
  local backup_id=$capture_id
  local command=backup-run
  local locked=true retain_lock=true
  local cutover_status="$work/cutover-restore-status.json"
  restore_stop_forwards
  restore_status "$state" > "$cutover_status"
  jq -e --arg id "$original_backup_id" '
    .savedProgress.status == "awaiting-signoff"
    and .savedProgress.backupId == $id
    and .savedProgress.import.status == "complete"
    and (.savedProgress.readChecks.status == "passed"
      or .savedProgress.readChecks.status == "unavailable")
    and .lease.ownedByRestore and .lease.phase == "awaiting-signoff"
    and .observed.graphql.mode == "maintenance"
    and .observed.graphql.maintenanceQuery == true
    and .observed.publicRoutes.normalRoutesObserved
    and (.writesMayHaveOpened | not)
  ' "$cutover_status" > /dev/null \
    || production_fail "cutover capture requires verified maintenance, public read-only access and the original restore Lease"
  current=$(cluster_operation_lock_status) || production_fail "cannot inspect the retained restore Lease"
  jq -e --arg holder "$lock_holder" --arg artifact "$target_artifact" \
    --arg uid "$restore_operation_lease_uid" '
    .metadata.uid == $uid and .spec.holderIdentity == $holder
    and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and .metadata.annotations["recipe-db/operation"] == "restore"
    and .metadata.annotations["recipe-db/release"] == $artifact
    and .metadata.annotations["recipe-db/phase"] == "awaiting-signoff"
  ' <<< "$current" > /dev/null \
    || production_fail "cutover capture no longer owns the verified restore Lease"
  copy_image=$(jq -r '.infrastructure.maintenance' "$work/config.json")
  backup_role_inventory
  backup_capture_workloads "$target_artifact" true
  backup_require_active_participants "$work/prior-workloads.json" "$work/backup-pvcs.jsonl" \
    || production_fail "cutover backup cannot start its saved participants"
  backup_check_capacity "$parent"
  mkdir -m 700 -- "$snapshot" || production_fail "could not create private cutover snapshot directory"
  jq -n --arg id "$capture_id" --arg target "$target" --arg cluster "$cluster" \
    --arg context "$context" --arg ns "$namespace" --arg artifact "$target_artifact" \
    --arg revision "$target_revision" --arg startedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --slurpfile workloads "$work/prior-workloads.json" \
    --slurpfile pvcs "$work/backup-pvcs.jsonl" \
    --slurpfile maintenance "$work/maintenance-workloads.json" \
    --arg configSha256 "$(sha256sum "$work/config.json" | cut -d ' ' -f 1)" \
    '{stateVersion:2,backupId:$id,status:"in-progress",phase:"prepared",startedAt:$startedAt,
      source:{target:$target,cluster:$cluster,context:$context,namespace:$ns,
        artifact:$artifact,revision:$revision},
      configSha256:$configSha256,priorWorkloads:$workloads[0],
      maintenanceWorkloads:$maintenance[0],selectedPVCs:$pvcs}' \
    > "$snapshot/backup-state.json" || production_fail "could not persist cutover capture state"
  backup_run_locked "$target_artifact" \
    || production_fail "cutover backup capture failed; retain the local cluster and its restore Lease"
  backup_write_manifest || production_fail "cutover snapshot capture did not produce a verified manifest"
  backup_restore_maintenance \
    || production_fail "cutover backup was captured but read-only maintenance could not be restored"
  restore_mark_pending_signoff \
    || production_fail "captured cluster did not return to a durable read-only sign-off state"
  restore_expose_readonly_routes \
    || production_fail "captured cluster could not retain read-only public routes"
  restore_stop_forwards
  restore_barrier=false
  restore_wait_reads \
    || production_fail "captured cluster failed full application reads after normal public routes were installed"
  restore_stop_forwards
  cluster_operation_lock_update awaiting-signoff \
    || production_fail "captured cluster restore Lease could not return to awaiting-signoff"
  rm -f -- "$snapshot/backup-state.json" \
    || production_fail "captured cutover snapshot state cleanup failed"
  printf 'production: cutover backup captured from the verified read-only target at %s/manifest.json; writes remain blocked\n' \
    "$snapshot"
}

case "$command" in
  create | create-new)
    [[ $target = local ]] || production_fail "Pi cluster lifecycle is never managed"
    [[ $(uname -m) = x86_64 ]] || production_fail "local rehearsal requires x86_64"
    [[ $(k3d version | head -n 1) = "k3d version v5.8.3" ]] || production_fail "k3d v5.8.3 is required"
    memory=$(docker info --format '{{.MemTotal}}')
    [[ $memory =~ ^[0-9]+$ && $memory -gt 8589934592 ]] \
      || production_fail "Docker must have more than 8 GiB RAM"
    k3d cluster list -o json > "$work/clusters.json"
    if jq -e --arg cluster "$cluster" 'any(.[]; .name == $cluster)' "$work/clusters.json" > /dev/null; then
      [[ $command != create-new ]] \
        || production_fail "fresh rehearsal creation refuses a pre-existing cluster"
      local_identity
    else
      # Reserved container names must also be unused, including stopped foreign containers.
      for container in "k3d-$cluster-server-0" "k3d-$cluster-serverlb"; do
        if docker inspect "$container" > /dev/null 2>&1; then
          production_fail "reserved cluster container already exists"
        fi
      done
      create_args=(--image rancher/k3s:v1.35.10-k3s1
        --servers 1 --agents 0 --api-port "127.0.0.1:$api_port"
        --port "127.0.0.1:$http_port:80@loadbalancer"
        --runtime-label 'recipe-db.managed=rehearsal@server:0'
        --kubeconfig-update-default=false --kubeconfig-switch-context=false
        --wait --timeout "${timeout}s")
      if [[ -n ${rehearsal_id:-} ]]; then
        create_args+=(--runtime-label "recipe-db.rehearsal-id=$rehearsal_id@server:0")
      fi
      k3d cluster create "$cluster" "${create_args[@]}"
      local_identity
    fi
    ;;
  verify) local_identity ;;
  kubectl)
    local_identity
    # Do not let an argument override the verified connection or load a different kubeconfig.
    for argument in "$@"; do
      case "$argument" in
        --kubeconfig* | --context* | --server* | -s* | --cluster* | --user* | --token* | --client-* | --certificate-* | --insecure-* | --tls-* | --proxy-* | config)
          production_fail "connection override is forbidden"
          ;;
      esac
    done
    kube "$@"
    ;;
  delete)
    [[ $target = local ]] || production_fail "Pi cluster lifecycle is never managed"
    [[ $1 = "DELETE-$cluster-AND-ALL-DATA" ]] || production_fail "incorrect destructive deletion confirmation"
    local_identity
    KUBECONFIG="$work/kubeconfig" k3d cluster delete "$cluster"
    ;;
  status)
    connect
    kube get deployments,pods,jobs,pvc
    ;;
  lock-status)
    connect
    cluster_operation_lock_status
    ;;
  lock-recover)
    connect
    cluster_operation_lock_recover "$1" "$2"
    ;;
  render)
    pull_release "$1"
    render
    cat "$work/rendered.yml"
    ;;
  release-preflight)
    production_secrets
    production_ephemeral_secrets
    pull_release "$1"
    render
    connect
    kube get deployments,pods,jobs,pvc
    ;;
  deploy)
    production_secrets
    pull_release "$1"
    render
    connect
    guard_helm_config
    guard_acme_claim
    lock_holder="$cluster-deploy-$$"
    # Keep coordination outside the application namespace so namespace replacement cannot drop the lock.
    cluster_operation_lock_acquire "$lock_holder" deploy "$1"
    locked=true
    ensure_namespace
    if [[ $target = pi ]]; then
      production_storage_preflight
      production_storage_prepare_claims "$work/rendered.yml"
    fi
    backup_remove_cleanup_job \
      || production_fail "existing cleanup Job could not be safely removed before deployment"
    production_ephemeral_secrets
    preserve_grafana_admin_password
    routes
    annotate_credentials
    yq 'select(.metadata.namespace == "kube-system")' "$work/rendered.yml" > "$work/infrastructure.yml"
    yq 'select(.metadata.namespace != "kube-system" and
      (.kind != "Job" or .metadata.name != "grafana-public-share"))' "$work/rendered.yml" > "$work/application.yml"
    secret_args=()
    for key in "${secret_keys[@]}"; do
      secret_args+=("--from-file=$key=$work/$key")
    done
    if ! {
      kube create secret generic recipe-db-runtime "${secret_args[@]}" --dry-run=client -o json \
        | jq '.metadata.labels["app.kubernetes.io/part-of"] = "recipe-db"' \
        | kube apply -f - > /dev/null
    } 2> "$work/runtime-secret-error"; then
      production_fail "runtime Secret could not be applied (details suppressed to protect secrets)"
    fi
    if ! {
      kube --namespace kube-system create secret generic recipe-db-routes \
        "--from-file=routes.yml=$work/routes.yml" --dry-run=client -o json \
        | kube --namespace kube-system apply -f - > /dev/null
    } 2> "$work/route-secret-error"; then
      production_fail "route Secret could not be applied (details suppressed to protect secrets)"
    fi
    apply_acme_contact
    if ! {
      # Job pod templates are immutable; provisioning is deliberately idempotent.
      kube delete job nats-init --ignore-not-found --wait=true --timeout="${timeout}s" > /dev/null \
        && kube --namespace kube-system apply -f "$work/infrastructure.yml" > /dev/null \
        && kube apply -f "$work/application.yml" > /dev/null \
        && apply_kubernetes_routes \
        && { $google_enabled || remove_google_auth_workloads; } \
        && kube rollout status deployment/nats --timeout="${timeout}s" \
        && kube wait --for=condition=complete job/nats-init --timeout="${timeout}s" \
        && wait_traefik \
        && wait_deployments
    }; then
      diagnostics
      production_fail "deployment failed (secret-safe diagnostics above)"
    fi
    provision_monitoring_share || production_fail "monitoring public-share provisioning failed"
    guard_ingress_service
    ;;
  backup-run | backup-enter)
    backup_run "$1" "$2"
    ;;
  maintenance-enter)
    maintenance_enter "$1" "$2"
    ;;
  backup-capture)
    backup_capture_maintenance "$@"
    ;;
  maintenance-restore)
    maintenance_restore "$1"
    ;;
  restore-backup-capture)
    restore_backup_capture "$@"
    ;;
  restore-backup-upload-retry)
    restore_backup_upload_retry "$@"
    ;;
  restore-backup-maintenance-resume)
    restore_backup_maintenance_resume "$@"
    ;;
  restore)
    restore_run "$1" "$2" "$3" "$4" "$5" standalone '' '' "${6:-}"
    ;;
  cutover-restore)
    restore_run "$1" "$2" "$3" "$4" "$7" cutover "$5" "$6" "$8"
    ;;
  restore-status)
    restore_status "$1"
    ;;
  restore-recheck)
    restore_recheck "$1" "$2"
    ;;
  restore-reopen)
    restore_reopen "$1" "$2"
    ;;
  release-closeout)
    recovery_release_closeout "$@"
    ;;
  recovery-reset)
    recovery_reset "$@"
    ;;
  recovery-plan)
    recovery_plan "$@"
    ;;
  recovery-restore)
    recovery_restore "$@"
    ;;
  restore-abandon)
    restore_abandon "$1" "$2" "$3"
    ;;
  backup-status)
    backup_load_state "$1"
    connect
    cluster_operation_lock_status > "$work/current-lock.json"
    jq -n --slurpfile state "$snapshot/backup-state.json" --slurpfile lease "$work/current-lock.json" \
      '{state:$state[0],lease:($lease[0] // null)}'
    ;;
  backup-exit)
    backup_exit "$1" "$2" "$3"
    ;;
  release-stage)
    release_stage "$1" "$2" "$3" "$4"
    ;;
  release-fallback-stage)
    release_fallback_stage "$1" "$2" "$3"
    ;;
  release-migration-plan)
    release_migration_plan "$1" "$2"
    ;;
  release-migration-next)
    release_migration_next "$1" "$2"
    ;;
  release-migration-recover-claim)
    release_migration_recover_claim "$1" "$2" "$3" "$4"
    ;;
  release-migration-recover)
    release_migration_recover "$1" "$2" "$3" "$4" "$5" "$6"
    ;;
  release-migration-status)
    release_migration_status "$1" "$2"
    ;;
  release-migration-result)
    release_record_migration_result "$1" "$2" "$3" "$4"
    ;;
  release-start)
    release_start "$1" "$2"
    ;;
  release-recovery-reopen)
    release_recovery_reopen "$1" "$2" "$3"
    ;;
  release-reopen)
    release_reopen "$1" "$2" "$3"
    ;;
  release-readonly-result)
    release_readonly_result "$1" "$2" "$3" "$4" "$5"
    ;;
  release-disposition)
    release_disposition "$1" "$2" "$3" "$4"
    ;;
  release-website-result)
    release_website_result "$1" "$2" "$3" "$4" "$5"
    ;;
  release-backup-capture)
    release_backup_capture "$1" "$2"
    ;;
  release-backup-verify)
    release_backup_verify "$1" "$2" "$3" "$4"
    ;;
  release-accept)
    release_accept "$1" "$2" "$3"
    ;;
  release-finalize)
    release_finalize "$1" "$2" "$3" "$4"
    ;;
  storage-reattach)
    [[ $target = pi && $1 = "REATTACH-$cluster" ]] \
      || production_fail "storage reattachment requires target pi and REATTACH-<cluster> confirmation"
    connect
    lock_holder="$cluster-storage-reattach-$$"
    cluster_operation_lock_acquire "$lock_holder" restore-storage
    locked=true
    production_storage_preflight
    production_storage_reattach
    ;;
esac
