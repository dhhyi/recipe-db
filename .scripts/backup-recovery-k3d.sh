#!/usr/bin/env bash
# SC2016: GraphQL operations and generated shell must keep `$` variables literal.
# shellcheck disable=SC2016
set -Eeuo pipefail
set +x
umask 077

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
driver="$root/.scripts/production-k3d.sh"
upload="$root/provisioning/files/backup-upload.py"
# shellcheck source=.scripts/lib/rehearsal-k3d.sh
source "$root/.scripts/lib/rehearsal-k3d.sh"
# shellcheck source=.scripts/lib/production-restore.sh
source "$root/.scripts/lib/production-restore.sh"
result_directory=${2:-}
release=${1:-}
candidate_release=${3:-}

die() {
  printf 'Backup recovery rehearsal: %s\n' "$*" >&2
  exit 1
}

[[ $# == 2 || $# == 3 ]] || die 'usage: mise run production-backup-recovery-k3d <release@sha256:digest> <new-absolute-result-directory> <different-candidate-release@sha256:digest>'
[[ $release =~ ^ghcr\.io/dhhyi/recipe-db-releases@sha256:[a-f0-9]{64}$ ]] \
  || die 'release must be the immutable recipe-db release artifact'
[[ $candidate_release =~ ^ghcr\.io/dhhyi/recipe-db-releases@sha256:[a-f0-9]{64}$ &&
  $candidate_release != "$release" ]] \
  || die 'full recovery rehearsal requires a distinct immutable candidate release for the retained failed-release path'
[[ $result_directory == /* && ! -e $result_directory && ! -L $result_directory ]] \
  || die 'result directory must be a new absolute path'
parent=$(dirname "$result_directory")
[[ -d $parent && $(realpath -e "$parent") == "$parent" ]] \
  || die 'result directory parent must exist without symlink traversal'
for tool in curl docker jq k3d kubectl mise mkfifo openssl oras python3 setsid sha256sum yq; do
  command -v "$tool" > /dev/null || die "required tool not found: $tool"
done

started=$(date -u +%FT%TZ)
started_epoch=$(date +%s)
phase=initialization
source_cluster=''
target_cluster=''
source_container=''
target_container=''
source_http_port=0
target_http_port=0
source_api_port=0
target_api_port=0
revision=''
backup_id=''
cleanup_succeeded=false
source_cleanup=not-attempted
target_cleanup=not-attempted
files_cleanup=not-attempted
active_cleanup_pid=''
result_created=false
keepalive_pid=''
finish_signal=0
ratings_availability=null
exec {report_fd}>&2

mark() {
  jq --arg phase "$phase" '. + [$phase]' "$result_directory/phases.json" \
    > "$result_directory/phases.next" || return 1
  mv "$result_directory/phases.next" "$result_directory/phases.json"
}

run_logged() {
  local log=$1
  shift
  "$@" > "$log" 2>&1 || {
    printf 'Backup recovery rehearsal failed during %s; inspect %s\n' "$phase" "$log" >&2
    return 1
  }
}

kube() {
  bash "$driver" kubectl "$smoke_values" "$@"
}

fetch_release_inventory() {
  local artifact=$1 artifact_manifest=$2 inventory=$3 expected_revision
  run_logged "$result_directory/logs/$(basename "$inventory").artifact.log" \
    oras manifest fetch "$artifact" --output "$artifact_manifest"
  [[ $(sha256sum "$artifact_manifest" | cut -d ' ' -f1) == "${artifact##*sha256:}" ]] \
    || die 'release artifact digest mismatch'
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
  ' "$artifact_manifest" > /dev/null || die 'invalid release artifact'
  expected_revision=$(jq -er '.annotations["org.opencontainers.image.revision"]' "$artifact_manifest")
  run_logged "$result_directory/logs/$(basename "$inventory").inventory.log" \
    oras blob fetch --output "$inventory" \
    "${artifact%@*}@$(jq -er '.layers[0].digest' "$artifact_manifest")"
  [[ $(wc -c < "$inventory") == "$(jq -er '.layers[0].size' "$artifact_manifest")" &&
  $(sha256sum "$inventory" | cut -d ' ' -f1) == "$(jq -er '.layers[0].digest' "$artifact_manifest" | cut -d ':' -f2)" ]] \
    || die 'release inventory digest or size mismatch'
  jq -e --arg revision "$expected_revision" '.revision == $revision' "$inventory" > /dev/null \
    || die 'release inventory revision mismatch'
}

configure_smoke_verifier_cluster() {
  local values=$1 side=$2
  smoke_values=$values
  namespace=$(yq -er '.namespace' "$values")
  smoke_verifier_timeout=$(yq -er '.timeoutSeconds' "$values")
  smoke_verifier_storage_class=$(yq -er '.storageClass' "$values")
  [[ $smoke_verifier_timeout =~ ^[1-9][0-9]*$ && $smoke_verifier_timeout -le 3600 &&
    -n $namespace && -n $smoke_verifier_storage_class ]] \
    || die "invalid $side cluster smoke verifier configuration"
  smoke_verifier_resources_file="$result_directory/smoke-$side-resources.tsv"
  [[ -f $smoke_verifier_resources_file ]] || : > "$smoke_verifier_resources_file"
}

ensure_smoke_verifier_secret() {
  kube --namespace "$namespace" create secret generic "$smoke_verifier_secret" \
    "--from-file=$smoke_verifier_secret_key=$owner_token_file" \
    --dry-run=client -o yaml \
    | kube --namespace "$namespace" apply -f - > /dev/null
}

record_smoke_verifier_result() {
  jq -nc --arg release "$1" --arg command "$2" --arg scenario "$3" --arg status "$4" \
    '{release:$release,command:$command,scenario:$scenario,status:$status}' \
    >> "$result_directory/verifier-results.jsonl"
}

run_release_verifier() {
  local inventory=$1 artifact=$2 operation=$3 manifest=$4 scenario=$5
  local rc manifest_digest=''
  verifier_last_status=
  if [[ ($operation == read-only || $operation == unseed) && -n $manifest ]]; then
    [[ -f $manifest ]] || return 1
    manifest_digest=$(sha256sum "$manifest" | cut -d ' ' -f1) || return 1
    if [[ $manifest == "$preservation_manifest" &&
      -n $preservation_manifest_digest && $manifest_digest != "$preservation_manifest_digest" ]]; then
      echo "smoke verifier: preservation manifest changed before $scenario" >&2
      return 1
    fi
  fi
  if smoke_verifier_image "$inventory" > /dev/null; then
    rc=0
  else
    rc=$?
  fi
  if ((rc == 2)); then
    printf 'Backup recovery rehearsal: %s has no smoke verifier; %s not exercised.\n' \
      "$artifact" "$scenario" >&"$report_fd"
    verifier_last_status=unavailable
    record_smoke_verifier_result "$artifact" "$operation" "$scenario" unavailable
    return 0
  fi
  ((rc == 0)) || return "$rc"
  if [[ $operation != read-only ]]; then
    ensure_smoke_verifier_secret || return 1
  fi
  if [[ $operation == seed ]]; then
    [[ -n $manifest && ! -e $manifest && ! -e $manifest.next ]] || return 1
  elif [[ $operation == read-write ]]; then
    [[ -n $manifest && ! -e $manifest && ! -e $manifest.next ]] || return 1
  fi
  if smoke_verifier_run "$inventory" "$operation" "$manifest"; then
    rc=0
  else
    rc=$?
  fi
  if ((rc == 2)); then
    printf 'Backup recovery rehearsal: %s has no smoke verifier; %s not exercised.\n' \
      "$artifact" "$scenario" >&"$report_fd"
    verifier_last_status=unavailable
    record_smoke_verifier_result "$artifact" "$operation" "$scenario" unavailable
    return 0
  fi
  ((rc == 0)) || return "$rc"
  if [[ $operation == seed ]]; then
    [[ -s $manifest ]] || return 1
    preservation_manifest_digest=$(sha256sum "$manifest" | cut -d ' ' -f1) || return 1
  elif [[ ($operation == read-only || $operation == unseed) && -n $manifest ]]; then
    [[ $(sha256sum "$manifest" | cut -d ' ' -f1) == "$manifest_digest" ]] || {
      echo "smoke verifier: preservation manifest changed during $scenario" >&2
      return 1
    }
    if [[ $manifest == "$preservation_manifest" &&
      -n $preservation_manifest_digest && $manifest_digest != "$preservation_manifest_digest" ]]; then
      echo "smoke verifier: preservation manifest changed during $scenario" >&2
      return 1
    fi
  fi
  verifier_last_status=passed
  record_smoke_verifier_result "$artifact" "$operation" "$scenario" passed
}

preservation_manifest_argument() {
  if $manifest_seeded; then
    printf '%s' "$preservation_manifest"
  fi
}

release_lifecycle() {
  bash "$driver" --release-sources-from-git "$@"
}

approve_restore() {
  local values=$1 state=$2 expected_backup=$3 label=$4
  local status_log="$result_directory/logs/$label-status.log" holder lease_uid
  run_logged "$status_log" release_lifecycle restore-status "$values" "$state"
  jq -e --arg id "$expected_backup" '
    .savedProgress.status == "awaiting-signoff"
    and .savedProgress.backupId == $id
    and .savedProgress.import.status == "complete"
    and .savedProgress.readChecks.status == "passed"
    and .lease.ownedByRestore
    and .observed.graphql.mode == "maintenance"
    and .observed.graphql.maintenanceQuery == true
    and .observed.publicRoutes.normalRoutesObserved
    and (.writesMayHaveOpened | not)
  ' "$status_log" > /dev/null || die "$label restore status is not safe for operator-approved reopening"
  holder=$(jq -er .holder "$state/restore-state.json")
  lease_uid=$(jq -er '.leaseUid // .reset.leaseUid' "$state/restore-state.json")
  bash "$driver" kubectl "$values" --namespace kube-system get lease recipe-db-deploy -o json \
    > "$result_directory/logs/$label-lease-before.json"
  jq -e --arg holder "$holder" --arg uid "$lease_uid" \
    '.metadata.uid == $uid and .spec.holderIdentity == $holder' \
    "$result_directory/logs/$label-lease-before.json" > /dev/null \
    || die "$label restore Lease does not match the saved identity"
  run_logged "$result_directory/logs/$label-reopen.log" release_lifecycle restore-reopen \
    "$values" "$state" "OPEN-RESTORE-$expected_backup-$holder"
  jq -e --arg id "$expected_backup" '.backupId == $id
    and .status == "succeeded" and .phase == "operator-reopened"
    and .writesMayHaveOpened == true' "$state/restore-state.json" > /dev/null \
    || die "$label restore did not record explicit reopening"
  bash "$driver" kubectl "$values" --namespace kube-system get lease recipe-db-deploy \
    --ignore-not-found -o json > "$result_directory/logs/$label-lease-after.json"
  [[ ! -s $result_directory/logs/$label-lease-after.json ]] \
    || die "$label restore Lease still exists after reopening"
  if ! graphql_at "$values" 'query { maintenance }' \
    || ! jq -e '.data.maintenance == false' "$response" > /dev/null; then
    die "$label GraphQL did not enter production mode after reopening"
  fi
}

graphql_at() {
  local values=$1 query=$2 variables=${3:-'{}'} origin status
  local retry=()
  if [[ $query == query* ]]; then
    retry=(--retry 5 --retry-delay 2 --retry-max-time 30 --retry-connrefused)
  fi
  origin=$(yq -r '.origin' "$values")
  jq -n --arg query "$query" --argjson variables "$variables" \
    '{query:$query,variables:$variables}' > "$request"
  status=$(curl --silent --show-error --connect-timeout 5 --max-time 30 \
    "${retry[@]}" \
    --config "$curl_config" --header 'Content-Type: application/json' \
    --data-binary "@$request" --output "$response" --write-out '%{http_code}' "$origin/graphql") || return 1
  [[ $status == 200 ]] && jq -e '(.errors // [] | length) == 0 and .data != null' \
    "$response" > /dev/null
}

ratings_graphql_state_matches() {
  local response_file=$1 state=$2
  jq -e --arg state "$state" '
    def online($name): (.data.onlineServices | index($name)) != null;
    if $state == "unavailable" then
      (online("ratings") | not)
      and online("images") and online("images-edit")
      and online("recipes-edit") and online("inspirations")
      and .data.ratings == false and .data.images == true
      and .data.editors == true and .data.all == false
    elif $state == "ready" or $state == "recovered" then
      online("ratings") and online("images") and online("images-edit")
      and online("recipes-edit") and online("inspirations")
      and .data.ratings == true and .data.images == true
      and .data.editors == true and .data.all == true
    else false end
  ' "$response_file" > /dev/null
}

record_ratings_availability_state() {
  local state=$1 response_file=$2
  if [[ ! -e $result_directory/ratings-availability.json ]]; then
    jq -n '{requiredServices:["ratings","images","images-edit","recipes-edit","inspirations"],
      ready:null,unavailable:null,recovered:null,routeStatusCodes:{}}' \
      > "$result_directory/ratings-availability.next" || return 1
    mv "$result_directory/ratings-availability.next" \
      "$result_directory/ratings-availability.json" || return 1
  fi
  jq --arg state "$state" --slurpfile response "$response_file" '
    .[$state]=$response[0].data
  ' "$result_directory/ratings-availability.json" \
    > "$result_directory/ratings-availability.next" \
    && mv "$result_directory/ratings-availability.next" \
      "$result_directory/ratings-availability.json"
}

record_ratings_route_status() {
  local state=$1 status=$2
  jq --arg state "$state" --argjson status "$status" \
    '.routeStatusCodes[$state]=$status' "$result_directory/ratings-availability.json" \
    > "$result_directory/ratings-availability.next" \
    && mv "$result_directory/ratings-availability.next" \
      "$result_directory/ratings-availability.json"
}

wait_for_ratings_graphql_state() {
  local values=$1 query=$2 state=$3 output=$4 deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if graphql_at "$values" "$query" \
      && ratings_graphql_state_matches "$response" "$state"; then
      cp "$response" "$output"
      return
    fi
    sleep 2
  done
  printf 'Backup recovery rehearsal: GraphQL did not report Ratings %s\n' "$state" >&2
  return 1
}

# shellcheck disable=SC2030,SC2031
verify_source_ratings_readiness() (
  local values=$1
  local query='{ onlineServices ratings: isServiceOnline(name: "ratings") images: isServiceOnline(name: "images") editors: allServicesOnline(names: ["images-edit", "recipes-edit"]) all: allServicesOnline(names: ["ratings", "images", "images-edit", "recipes-edit", "inspirations"]) }'
  local smoke_values=$1 namespace context restore_forward_pid=''
  local timeout=60 port http_status replicas ratings_scaled=false
  local ready_response="$result_directory/source-ratings-ready.json"
  local unavailable_response="$result_directory/source-ratings-unavailable.json"
  local recovered_response="$result_directory/source-ratings-recovered.json"

  # shellcheck disable=SC2329
  restore_source_ratings() {
    local status=$?
    trap - EXIT
    if [[ $ratings_scaled == true ]]; then
      if ! kube --namespace "$namespace" scale deployment/ratings "--replicas=$replicas" \
        > "$result_directory/logs/source-ratings-restore-scale.log" 2>&1 \
        || ! kube --namespace "$namespace" rollout status deployment/ratings --timeout=120s \
          > "$result_directory/logs/source-ratings-restore-rollout.log" 2>&1; then
        printf 'Backup recovery rehearsal: could not restore the source Ratings replicas\n' >&2
        status=1
      fi
    fi
    restore_stop_forwards
    exit "$status"
  }
  trap restore_source_ratings EXIT

  namespace=$(yq -er '.namespace' "$values")
  context=$(yq -er '.context' "$values")
  replicas=$(kube --namespace "$namespace" get deployment ratings -o json \
    | jq -er '.spec.replicas | select(type == "number" and . > 0)')
  kube --namespace "$namespace" rollout status deployment/ratings --timeout=120s \
    > "$result_directory/logs/source-ratings-initial-rollout.log" 2>&1
  k3d kubeconfig get "$source_cluster" > "$work/kubeconfig"
  chmod 600 "$work/kubeconfig"
  restore_forward deployment/traefik 3000 \
    "$result_directory/logs/source-ratings-forward.log" > "$result_directory/source-ratings-port"
  port=$(cat "$result_directory/source-ratings-port")

  wait_for_ratings_graphql_state "$values" "$query" ready "$ready_response"
  record_ratings_availability_state ready "$ready_response"
  http_status=$(curl --silent --show-error --connect-timeout 5 --max-time 10 \
    --output /dev/null --write-out '%{http_code}' "http://127.0.0.1:$port/ratings")
  record_ratings_route_status ready "$http_status"
  [[ $http_status == 200 ]] \
    || die "ready Ratings route returned HTTP $http_status instead of 200"

  ratings_scaled=true
  run_logged "$result_directory/logs/source-ratings-scale-down.log" \
    kube --namespace "$namespace" scale deployment/ratings --replicas=0
  wait_for_ratings_graphql_state "$values" "$query" unavailable "$unavailable_response"
  record_ratings_availability_state unavailable "$unavailable_response"
  http_status=$(curl --silent --show-error --connect-timeout 5 --max-time 10 \
    --output /dev/null --write-out '%{http_code}' "http://127.0.0.1:$port/ratings")
  record_ratings_route_status unavailable "$http_status"
  [[ $http_status == 503 ]] \
    || die "unready Ratings route returned HTTP $http_status instead of 503"

  run_logged "$result_directory/logs/source-ratings-scale-up.log" \
    kube --namespace "$namespace" scale deployment/ratings "--replicas=$replicas"
  kube --namespace "$namespace" rollout status deployment/ratings --timeout=120s \
    > "$result_directory/logs/source-ratings-recovered-rollout.log" 2>&1
  wait_for_ratings_graphql_state "$values" "$query" recovered "$recovered_response"
  record_ratings_availability_state recovered "$recovered_response"
  http_status=$(curl --silent --show-error --connect-timeout 5 --max-time 10 \
    --output /dev/null --write-out '%{http_code}' "http://127.0.0.1:$port/ratings")
  record_ratings_route_status recovered "$http_status"
  [[ $http_status == 200 ]] \
    || die "recovered Ratings route returned HTTP $http_status instead of 200"
  ratings_scaled=false

)

write_result() {
  local success=$1 finished elapsed staging_bytes available_bytes
  local ratings_availability_json=${ratings_availability:-null}
  finished=$(date -u +%FT%TZ) || return 1
  elapsed=$(date +%s) || return 1
  elapsed=$((elapsed - started_epoch))
  staging_bytes=0
  for directory in "$result_directory/snapshots" "$result_directory/packages" \
    "$result_directory/uploader-staging"; do
    if [[ -d $directory ]]; then
      local bytes
      bytes=$(du -sb "$directory" | cut -f1) || return 1
      staging_bytes=$((staging_bytes + bytes))
    fi
  done
  available_bytes=$(df -B1 --output=avail "$result_directory" | awk 'NR == 2 {print $1}') || return 1
  if [[ -s $result_directory/ratings-availability.json ]]; then
    ratings_availability_json=$(jq -ce 'select(type == "object" or type == "null")' \
      "$result_directory/ratings-availability.json") || return 1
  fi
  jq -n --arg release "$release" --arg candidateRelease "$candidate_release" \
    --arg source "$source_cluster" --arg target "$target_cluster" \
    --arg backupId "$backup_id" --arg revision "$revision" \
    --arg sourceContainer "$source_container" --arg targetContainer "$target_container" \
    --argjson sourceHttpPort "$source_http_port" --argjson targetHttpPort "$target_http_port" \
    --argjson sourceApiPort "$source_api_port" --argjson targetApiPort "$target_api_port" \
    --arg phase "$phase" --arg started "$started" \
    --arg finished "$finished" --argjson elapsedSeconds "$elapsed" \
    --argjson ratingsAvailability "$ratings_availability_json" \
    --argjson stagingBytes "$staging_bytes" --argjson availableBytes "$available_bytes" \
    --argjson success "$success" --argjson cleanupSucceeded "$cleanup_succeeded" \
    --arg sourceCleanup "$source_cleanup" --arg targetCleanup "$target_cleanup" \
    --arg filesCleanup "$files_cleanup" \
    --slurpfile phases "$result_directory/phases.json" \
    --slurpfile verifierResults "$result_directory/verifier-results.jsonl" \
    '{schemaVersion:1,success:$success,phase:$phase,startedAt:$started,finishedAt:$finished,
      elapsedSeconds:$elapsedSeconds,release:$release,candidateRelease:$candidateRelease,revision:$revision,
      sourceCluster:{name:$source,containerId:$sourceContainer,httpPort:$sourceHttpPort,apiPort:$sourceApiPort},
      targetCluster:{name:$target,containerId:$targetContainer,httpPort:$targetHttpPort,apiPort:$targetApiPort},
      backupId:$backupId,phases:$phases[0],ratingsAvailability:$ratingsAvailability,
      smokeVerifierChecks:$verifierResults[0],
      smokeVerifierCleanupSucceeded:$cleanupSucceeded,stagingBytes:$stagingBytes,
      availableBytesAfter:$availableBytes,
      cleanup:{sourceCluster:$sourceCleanup,targetCluster:$targetCleanup,files:$filesCleanup}}' \
    > "$result_directory/result.next" || return 1
  chmod 600 "$result_directory/result.next" || return 1
  mv "$result_directory/result.next" "$result_directory/result.json"
}

finish() {
  local status=$?
  trap - EXIT
  trap 'finish_signal=130' INT
  trap 'finish_signal=143' TERM
  if [[ -n ${keepalive_pid:-} ]]; then
    kill "$keepalive_pid" 2> /dev/null || :
    wait "$keepalive_pid" 2> /dev/null || :
    keepalive_pid=''
  fi
  # shellcheck disable=SC2031
  if [[ -n ${restore_forward_pid:-} ]]; then
    kill "$restore_forward_pid" 2> /dev/null || :
    wait "$restore_forward_pid" 2> /dev/null || :
    restore_forward_pid=''
  fi
  if ((status == 0)); then
    phase=complete
    mark || status=1
  fi
  if $result_created && [[ -f $result_directory/phases.json ]]; then
    write_result "$([[ $status == 0 ]] && echo true || echo false)" || status=1
  else
    status=1
  fi
  if ((finish_signal != 0)); then
    status=$finish_signal
    trap '' INT TERM
    if $result_created && [[ -f $result_directory/phases.json ]]; then
      write_result false || :
    fi
  fi
  if ((status == 0)) && ! rm -f -- "$result_directory/verifier-results.jsonl" \
    "$result_directory/ratings-availability.json"; then
    status=1
    write_result false || :
  fi
  if ((status == 0)); then
    printf 'Backup recovery rehearsal passed; clusters and temporary data removed. Result: %s/result.json\n' \
      "$result_directory" >&"$report_fd"
  else
    printf 'Backup recovery rehearsal stopped during %s; source %s: %s; target %s: %s; files: %s at %s\n' \
      "$phase" "$source_cluster" "$source_cleanup" "$target_cluster" "$target_cleanup" \
      "$files_cleanup" "$result_directory" >&"$report_fd"
    printf 'Inspect remaining resources and private files before deciding what to remove.\n' >&"$report_fd"
    printf 'Private driver work may remain under %s/.production-k3d.*; inspect it before removal.\n' \
      "$root" >&"$report_fd"
  fi
  exit "$status"
}
interrupt() {
  local status=$1
  trap '' INT TERM
  if [[ -n $active_cleanup_pid ]]; then
    kill -TERM -- "-$active_cleanup_pid" 2> /dev/null || kill -TERM "$active_cleanup_pid" 2> /dev/null || :
    kill -KILL -- "-$active_cleanup_pid" 2> /dev/null || kill -KILL "$active_cleanup_pid" 2> /dev/null || :
    wait "$active_cleanup_pid" 2> /dev/null || :
    active_cleanup_pid=''
  fi
  exit "$status"
}
trap finish EXIT
trap 'interrupt 130' INT
trap 'interrupt 143' TERM
trap 'printf "Backup recovery rehearsal command failed at line %s during %s\n" "$LINENO" "$phase" >&2' ERR

mkdir -m 700 "$result_directory"
result_created=true
mkdir -m 700 "$result_directory/secrets" "$result_directory/logs" \
  "$result_directory/snapshots" "$result_directory/packages" "$result_directory/state" \
  "$result_directory/uploader-staging" "$result_directory/bin" "$result_directory/fake-remote" \
  "$result_directory/releases" "$result_directory/verifier-manifests"
printf '[]\n' > "$result_directory/phases.json"
: > "$result_directory/verifier-results.jsonl"
# Used by the smoke Kubernetes helper.
# shellcheck disable=SC2034
work=$result_directory
manifest_seeded=false
preservation_manifest="$result_directory/test-manifest.json"
preservation_manifest_digest=
# Read by smoke_verifier_run from smoke-kubernetes.sh.
# shellcheck disable=SC2034
smoke_verifier_retain_success=true
smoke_verifier_run_id=$(openssl rand -hex 12)
[[ $smoke_verifier_run_id =~ ^[a-f0-9]{24}$ ]] || die 'could not create smoke verifier resource identity'
smoke_verifier_secret="backup-recovery-owner-$smoke_verifier_run_id"
smoke_verifier_secret_key=owner
source_inventory="$result_directory/releases/source.json"
candidate_inventory="$result_directory/releases/candidate.json"
source_artifact_manifest="$result_directory/releases/source-artifact.json"
candidate_artifact_manifest="$result_directory/releases/candidate-artifact.json"
export FAKE_RCLONE_ROOT="$result_directory/fake-remote"
cp "$root/.scripts/tests/fixtures/rclone-local" "$result_directory/bin/rclone"
chmod 700 "$result_directory/bin/rclone"
export PATH="$result_directory/bin:$PATH"

run_id=$(openssl rand -hex 8)
source_cluster="recipe-db-rehearsal-${run_id:0:8}-s"
target_cluster="recipe-db-rehearsal-${run_id:0:8}-t"
((${#source_cluster} <= 32 && ${#target_cluster} <= 32))
port_offset=$((16#${run_id:0:8} % 8000))
source_http_port=$((20000 + port_offset))
target_http_port=$((source_http_port + 1))
source_api_port=$((30000 + port_offset))
target_api_port=$((source_api_port + 1))
source_values="$result_directory/secrets/source-values.yaml"
target_values="$result_directory/secrets/target-values.yaml"
owner_token_file="$result_directory/secrets/owner-token"
accounts_file="$result_directory/secrets/auth-accounts.json"
curl_config="$result_directory/secrets/curl.conf"
response="$result_directory/response.json"
request="$result_directory/request.json"

phase=owner-token-setup
openssl rand -base64 32 | tr -d '\n' > "$owner_token_file"
jq -n --rawfile token "$owner_token_file" \
  '{anonymous:{role:"anonymous"},tokens:[{id:"e2e-owner",secret:($token|rtrimstr("\n")),role:"owner"}],googleAccounts:{}}' \
  > "$accounts_file"
printf 'header = "Authorization: Bearer %s"\n' "$(cat "$owner_token_file")" > "$curl_config"
chmod 600 "$result_directory/secrets/"*

write_values() {
  rehearsal_write_values "$root" "$1" "$2" "$3" "$accounts_file" "$4"
  REHEARSAL_ID="$run_id" yq -i '.rehearsalId = strenv(REHEARSAL_ID)' "$4"
}
case "$result_directory/" in
  "$root/.secrets/"* | /var/lib/rancher/*) die 'results cannot be inside credentials or runtime storage' ;;
esac
write_values "$source_cluster" "$source_http_port" "$source_api_port" "$source_values"
write_values "$target_cluster" "$target_http_port" "$target_api_port" "$target_values"

phase='release-preflight'
fetch_release_inventory "$release" "$source_artifact_manifest" "$source_inventory"
revision=$(jq -er '.revision | select(test("^[a-f0-9]{40}$"))' "$source_inventory")
fetch_release_inventory "$candidate_release" "$candidate_artifact_manifest" "$candidate_inventory"
run_logged "$result_directory/logs/release-render.log" \
  bash "$driver" render "$source_values" "$release"
# Source deployment uses current-checkout metadata, so its preflight must too.
# Historical candidates use their immutable Git sources; deploy is not broadened.
run_logged "$result_directory/logs/candidate-render.log" \
  release_lifecycle render "$target_values" "$candidate_release"
python3 - "$source_http_port" "$target_http_port" "$source_api_port" "$target_api_port" << 'PY'
import socket
import sys

for value in sys.argv[1:]:
    with socket.socket() as listener:
        try:
            listener.bind(("127.0.0.1", int(value)))
        except OSError:
            print("selected rehearsal port is unavailable", file=sys.stderr)
            raise SystemExit(1)
PY
mark

phase=source-cluster
run_logged "$result_directory/logs/source-create.log" bash "$driver" create-new "$source_values"
source_container=$(docker inspect --format '{{.Id}}' "k3d-$source_cluster-server-0")
run_logged "$result_directory/logs/source-deploy.log" bash "$driver" deploy "$source_values" "$release"
mark

phase=source-ratings-readiness
run_logged "$result_directory/logs/source-ratings-readiness.log" \
  verify_source_ratings_readiness "$source_values"
ratings_availability=$(jq -ce 'select(type == "object")' \
  "$result_directory/ratings-availability.json")
mark

phase=source-verifier-seed
# shellcheck source=.scripts/lib/smoke-kubernetes.sh
source "$root/.scripts/lib/smoke-kubernetes.sh"
configure_smoke_verifier_cluster "$source_values" source
run_logged "$result_directory/logs/source-seed.log" \
  run_release_verifier "$source_inventory" "$release" seed "$preservation_manifest" source-seed
[[ $verifier_last_status != passed ]] || manifest_seeded=true
if $manifest_seeded; then
  run_logged "$result_directory/logs/source-read-only.log" \
    run_release_verifier "$source_inventory" "$release" read-only "$preservation_manifest" source-seed-read-only
fi
mark

phase=source-snapshot
source_snapshot="$result_directory/snapshots/source"
run_logged "$result_directory/logs/source-backup.log" \
  release_lifecycle backup-run "$source_values" "$release" "$source_snapshot"
if $manifest_seeded; then
  run_logged "$result_directory/logs/source-backup-route.log" \
    graphql_at "$source_values" 'query { maintenance }'
  run_logged "$result_directory/logs/source-backup-read-only.log" \
    run_release_verifier "$source_inventory" "$release" read-only "$preservation_manifest" source-backup
fi
mark

phase=local-fake-remote-upload
capture_command="$result_directory/capture-existing-snapshot"
snapshot_quoted=$(printf '%s' "$source_snapshot" | jq -Rr '@sh')
printf '#!/bin/sh\nset -eu\n[ "$#" -eq 1 ] || exit 2\nmkdir -m 700 "$1"\ncp -a -- %s/. "$1/"\n' \
  "$snapshot_quoted" > "$capture_command"
chmod 700 "$capture_command"
printf '{}\n' > "$result_directory/secrets/rclone.conf"
chmod 600 "$result_directory/secrets/rclone.conf"
jq -n --arg config "$result_directory/secrets/rclone.conf" \
  --arg state "$result_directory/state" --arg staging "$result_directory/uploader-staging" \
  --arg capture "$capture_command" '{
    deploymentId:"k3d-e2e",remote:"fake-e2e:recipe-db-backups",
    rcloneConfig:$config,stateDirectory:$state,stagingDirectory:$staging,
    captureCommand:$capture,captureTimeoutSeconds:600,maxStagingBytes:1073741824
  }' > "$result_directory/secrets/backup.json"
chmod 600 "$result_directory/secrets/backup.json"
run_logged "$result_directory/logs/upload.log" \
  python3 "$upload" nightly --config "$result_directory/secrets/backup.json"
jq -e '.status == "verified-upload"' "$result_directory/state/status.json" > /dev/null
backup_id=$(jq -er .backupId "$result_directory/state/baseline.json")
archive_name=$(jq -er .archive "$result_directory/state/baseline.json")
manifest_name=$(jq -er .manifest "$result_directory/state/baseline.json")
cp "$FAKE_RCLONE_ROOT/recipe-db-backups/k3d-e2e/$archive_name" "$result_directory/packages/$archive_name"
cp "$FAKE_RCLONE_ROOT/recipe-db-backups/k3d-e2e/$manifest_name" "$result_directory/packages/$manifest_name"
archive="$result_directory/packages/$archive_name"
package_manifest="$result_directory/packages/$manifest_name"
jq -e --arg release "$release" --arg revision "$revision" \
  '.source.artifact == $release and .source.revision == $revision' \
  "$package_manifest" > /dev/null
backup_id=$(jq -er .backupId "$package_manifest")
# shellcheck source=.scripts/lib/project-metadata.sh
. "$root/.scripts/lib/project-metadata.sh"
application_project_metadata_to_jsonl "$root" "$result_directory/projects.jsonl"
python3 "$root/.scripts/validate-backup-package.py" "$package_manifest" "$archive" \
  "$result_directory/validated-package" "$result_directory/projects.jsonl" "$backup_id" \
  > "$result_directory/validated-package.json" 2> "$result_directory/logs/package-validation.log"
mark

phase=nonempty-target-refusal
run_logged "$result_directory/logs/target-create.log" bash "$driver" create-new "$target_values"
target_container=$(docker inspect --format '{{.Id}}' "k3d-$target_cluster-server-0")
[[ $source_container != "$target_container" ]] || die 'source and target are not distinct k3d clusters'
bash "$driver" kubectl "$target_values" create namespace recipe-db \
  > "$result_directory/logs/nonempty-namespace.log" 2>&1
bash "$driver" kubectl "$target_values" label namespace recipe-db \
  app.kubernetes.io/part-of=recipe-db \
  > "$result_directory/logs/nonempty-label.log" 2>&1
bash "$driver" kubectl "$target_values" create configmap e2e-marker \
  --from-literal=value=must-remain-unchanged \
  > "$result_directory/logs/nonempty-marker.log" 2>&1
if release_lifecycle restore "$target_values" "$package_manifest" "$archive" "$backup_id" \
  "$result_directory/state/nonempty-target" "RESTORE-$backup_id" \
  > "$result_directory/logs/nonempty-restore.log" 2>&1; then
  die 'restore unexpectedly accepted a populated target'
fi
bash "$driver" kubectl "$target_values" get configmap e2e-marker -o json \
  > "$result_directory/nonempty-marker.json"
jq -e '.data.value == "must-remain-unchanged"' "$result_directory/nonempty-marker.json" > /dev/null
bash "$driver" kubectl "$target_values" delete namespace recipe-db \
  > "$result_directory/logs/nonempty-cleanup.log" 2>&1
bash "$driver" kubectl "$target_values" wait --for=delete namespace/recipe-db \
  --timeout=600s > "$result_directory/logs/nonempty-cleanup-wait.log" 2>&1
mark

phase=fresh-target-restore
run_logged "$result_directory/logs/restore.log" release_lifecycle restore "$target_values" \
  "$package_manifest" "$archive" "$backup_id" "$result_directory/state/restore" "RESTORE-$backup_id"
configure_smoke_verifier_cluster "$target_values" target
run_logged "$result_directory/logs/fresh-target-read-only.log" \
  run_release_verifier "$source_inventory" "$release" read-only \
  "$(preservation_manifest_argument)" fresh-target-restore
approve_restore "$target_values" "$result_directory/state/restore" "$backup_id" fresh-target
run_logged "$result_directory/logs/fresh-target-read-write.log" \
  run_release_verifier "$source_inventory" "$release" read-write \
  "$result_directory/verifier-manifests/fresh-target.json" fresh-target-restore
mark

sentinel_volume() {
  local namespace=$1 name=$2 action=$3 image manifest="$result_directory/sentinel.json"
  image=$(yq -r '.infrastructure.maintenance' "$target_values") || return 1
  if [[ $action == create ]]; then
    jq -n --arg ns "$namespace" --arg name "$name" '{
      apiVersion:"v1",kind:"PersistentVolumeClaim",
      metadata:{namespace:$ns,name:$name,labels:{"recipe-db/rehearsal-sentinel":"true"}},
      spec:{accessModes:["ReadWriteOnce"],storageClassName:"local-path",
        resources:{requests:{storage:"16Mi"}}}}' > "$manifest" || return 1
    bash "$driver" kubectl "$target_values" --namespace "$namespace" create -f "$manifest" \
      > "$result_directory/logs/$name-create.log" 2>&1 || return 1
  fi
  local command='cat /data/rehearsal-marker'
  if [[ $action == create ]]; then
    command='printf "unrelated-storage-must-survive\n" > /data/rehearsal-marker'
  fi
  jq -n --arg ns "$namespace" --arg name "$name" --arg image "$image" --arg command "$command" '{
    apiVersion:"v1",kind:"Pod",metadata:{namespace:$ns,name:$name},
    spec:{restartPolicy:"Never",automountServiceAccountToken:false,
      activeDeadlineSeconds:120,containers:[{name:"sentinel",image:$image,
        command:["sh","-ec",$command],volumeMounts:[{name:"data",mountPath:"/data"}]}],
      volumes:[{name:"data",persistentVolumeClaim:{claimName:$name}}]}}' > "$manifest" || return 1
  bash "$driver" kubectl "$target_values" --namespace "$namespace" create -f "$manifest" \
    > "$result_directory/logs/$name-pod-create.log" 2>&1 || return 1
  bash "$driver" kubectl "$target_values" --namespace "$namespace" wait \
    --for=jsonpath='{.status.phase}'=Succeeded "pod/$name" --timeout=180s \
    > "$result_directory/logs/$name-pod-wait.log" 2>&1 || return 1
  if [[ $action != create ]]; then
    bash "$driver" kubectl "$target_values" --namespace "$namespace" logs "$name" \
      > "$result_directory/$name-content" || return 1
    [[ $(cat "$result_directory/$name-content") == unrelated-storage-must-survive ]] || return 1
  fi
  bash "$driver" kubectl "$target_values" --namespace "$namespace" delete pod "$name" \
    --wait=true --timeout=180s > "$result_directory/logs/$name-pod-delete.log" 2>&1 || return 1
  bash "$driver" kubectl "$target_values" --namespace "$namespace" get pvc "$name" -o json \
    | jq -er '.metadata.uid' > "$result_directory/$name-$action.uid" || return 1
  if [[ $action != create ]]; then
    cmp "$result_directory/$name-create.uid" "$result_directory/$name-$action.uid" || return 1
  fi
}

validate_preserved_pvcs() {
  local live=$1 previous=$2 journal=$3 run_id=$4
  jq -e --slurpfile previous "$previous" --rawfile journal "$journal" --arg run "$run_id" '
    ($journal | split("\n") | map(select(startswith("pvc\t")) | ltrimstr("pvc\t"))) as $owned |
    .items as $live |
    ($live | type == "array") and
    ([$live[].metadata.name] | length) == ([$live[].metadata.name] | unique | length) and
    all($live[]; (.metadata.uid | type == "string" and length > 0) and
      (.spec.volumeName | type == "string" and length > 0)) and
    all($previous[0][]; . as $old |
      any($live[]; .metadata.name == $old.name and .metadata.uid == $old.uid and
        .spec.volumeName == $old.volume)) and
    all($owned[]; . as $name |
      any($live[]; .metadata.name == $name and
        .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db" and
        .metadata.labels["recipe-db/smoke-run"] == $run)) and
    all($live[]; . as $pvc |
      any($previous[0][]; .name == $pvc.metadata.name) or
      (($owned | index($pvc.metadata.name)) != null and
        ($pvc.metadata.name | test("^smoke-[a-f0-9]{24}-manifest$")) and
        $pvc.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db" and
        $pvc.metadata.labels["recipe-db/smoke-run"] == $run))
  ' "$live" > /dev/null
}

verify_preserved_storage() {
  local label=$1 previous="$result_directory/recovery-observed-pvcs.json"
  [[ -f $previous ]] || previous="$result_directory/recovery-before-pvcs.json"
  bash "$driver" kubectl "$target_values" get pvc -o json > "$result_directory/$label-pvcs-live.json" || return 1
  validate_preserved_pvcs "$result_directory/$label-pvcs-live.json" "$previous" \
    "$result_directory/smoke-target-resources.tsv" "$smoke_verifier_run_id" || return 1
  jq -Sc '[.items[] | {name:.metadata.name,uid:.metadata.uid,volume:.spec.volumeName}] | sort_by(.name)' \
    "$result_directory/$label-pvcs-live.json" > "$result_directory/$label-pvcs.json" || return 1
  sentinel_volume recipe-db rehearsal-unrelated verify || return 1
  sentinel_volume kube-system recipe-db-acme verify || return 1
  cp "$result_directory/$label-pvcs.json" "$result_directory/recovery-observed-pvcs.json"
}

smoke_verifier_cleanup_retained_workloads() {
  local resources_file=${smoke_verifier_resources_file:-} retained_pvcs filtered rc
  [[ -n $resources_file && -f $resources_file ]] || return 1
  retained_pvcs=$(awk -F '\t' '$1 == "pvc" {print}' "$resources_file") || return 1
  filtered="$resources_file.workloads"
  awk -F '\t' '$1 != "pvc" {print}' "$resources_file" > "$filtered" || return 1
  mv "$filtered" "$resources_file" || return 1
  if smoke_verifier_cleanup_retained; then
    rc=0
  else
    rc=$?
  fi
  if [[ -n $retained_pvcs ]]; then
    printf '%s\n' "$retained_pvcs" >> "$resources_file" || return 1
  fi
  return "$rc"
}

verify_recovery_isolation() {
  local state=$1 holder
  jq -e '.status == "reset-ready" or .status == "recovery-required"' \
    "$state/restore-state.json" > /dev/null || return 1
  holder=$(jq -er '.holder' "$state/restore-state.json")
  bash "$driver" kubectl "$target_values" --namespace kube-system get lease recipe-db-deploy -o json \
    > "$result_directory/recovery-lease.json"
  jq -e --arg holder "$holder" '.spec.holderIdentity == $holder' \
    "$result_directory/recovery-lease.json" > /dev/null || return 1
  verify_recovery_barrier "$state"
}

start_public_keepalive_probe() {
  local values=$1 origin ready release
  origin=$(yq -r '.origin' "$values")
  [[ $origin == http://* ]] || die 'keep-alive rehearsal requires plain HTTP'
  ready="$result_directory/public-keepalive-ready"
  release="$result_directory/public-keepalive-release"
  rm -f -- "$ready" "$release" "$result_directory/public-keepalive-result.json"
  python3 - "$origin" "$ready" "$release" "$result_directory/public-keepalive-result.json" << 'PY' \
    > "$result_directory/logs/public-keepalive.log" 2>&1 &
import http.client
import json
import pathlib
import sys
import time
import urllib.parse

origin, ready_path, release_path, result_path = sys.argv[1:]
parsed = urllib.parse.urlsplit(origin)
if parsed.scheme != "http" or not parsed.hostname:
    raise SystemExit("keep-alive probe requires a plain HTTP origin")
connection = http.client.HTTPConnection(parsed.hostname, parsed.port or 80, timeout=30)
body = b'{"query":"query { maintenance }"}'
connection.request("POST", (parsed.path.rstrip("/") + "/graphql"),
                   body=body, headers={"Content-Type": "application/json"})
response = connection.getresponse()
payload = response.read()
result = json.loads(payload)
if response.status != 200 or result.get("data", {}).get("maintenance") is not False:
    raise SystemExit(f"pre-barrier GraphQL probe failed with HTTP {response.status}")
if response.will_close or connection.sock is None:
    raise SystemExit("pre-barrier GraphQL response did not retain an HTTP keep-alive connection")
pathlib.Path(ready_path).write_text("ready")
deadline = time.monotonic() + 1800
while not pathlib.Path(release_path).exists():
    if time.monotonic() >= deadline:
        raise SystemExit("timed out waiting for the public barrier")
    time.sleep(0.2)
sock = connection.sock
try:
    if sock is None:
        raise SystemExit("public keep-alive connection closed before the barrier check")
    connection.request("POST", (parsed.path.rstrip("/") + "/graphql"),
                       body=body, headers={"Content-Type": "application/json"})
    if connection.sock is not sock:
        raise SystemExit("HTTP client replaced the established connection")
    response = connection.getresponse()
    response.read()
except (http.client.RemoteDisconnected, BrokenPipeError, ConnectionResetError,
        ConnectionAbortedError):
    pathlib.Path(result_path).write_text(json.dumps({"connectionClosed": True}))
else:
    pathlib.Path(result_path).write_text(json.dumps({
        "connectionClosed": False,
        "httpStatus": response.status
    }))
    raise SystemExit(f"public keep-alive connection remained active (HTTP {response.status})")
finally:
    connection.close()
PY
  keepalive_pid=$!
  local deadline=$((SECONDS + 30))
  while ((SECONDS < deadline)); do
    [[ -s $ready ]] && return 0
    if ! kill -0 "$keepalive_pid" 2> /dev/null; then
      wait "$keepalive_pid" || :
      cat "$result_directory/logs/public-keepalive.log" >&2
      return 1
    fi
    sleep 1
  done
  cat "$result_directory/logs/public-keepalive.log" >&2
  return 1
}

finish_public_keepalive_probe() {
  touch "$result_directory/public-keepalive-release"
  if ! wait "$keepalive_pid"; then
    keepalive_pid=''
    cat "$result_directory/logs/public-keepalive.log" >&2
    return 1
  fi
  keepalive_pid=''
  jq -e '.connectionClosed == true' \
    "$result_directory/public-keepalive-result.json" > /dev/null
}

verify_recovery_barrier() {
  local state=$1 origin status curl_status
  bash "$driver" kubectl "$target_values" get pods -o json \
    > "$result_directory/recovery-pods.json"
  jq -e "$production_monitoring_jq"'all(.items[];
    monitoring or
    (.status.phase == "Succeeded" or .status.phase == "Failed") or
    (.metadata.labels["app.kubernetes.io/part-of"] != "recipe-db"
      and all(.spec.volumes[]?; .persistentVolumeClaim == null)))' \
    "$result_directory/recovery-pods.json" > /dev/null || return 1
  release_lifecycle restore-status "$target_values" "$state" \
    > "$result_directory/recovery-barrier-status.json" \
    2> "$result_directory/logs/recovery-barrier-status.log" || return 1
  jq -e '.observed.publicIngress.closed == true
    and .observed.publicRoutes.barrierValidated == true
    and .observed.publicRoutes.activeRoutesMatchConfiguration == true' \
    "$result_directory/recovery-barrier-status.json" > /dev/null || return 1
  origin=$(yq -r '.origin' "$target_values")
  local path
  for path in / /public/rehearsal-missing.png; do
    if status=$(curl --silent --show-error --connect-timeout 5 --max-time 30 \
      --output /dev/null --write-out '%{http_code}' "$origin$path"); then
      [[ $status =~ ^[45][0-9][0-9]$ ]] || {
        die "recovery barrier unexpectedly served $path with HTTP $status"
        # shellcheck disable=SC2317
        return 1
      }
    else
      curl_status=$?
      [[ $curl_status == 7 || $curl_status == 28 || $curl_status == 52 || $curl_status == 56 ]] || {
        die "recovery barrier probe failed unexpectedly for $path (curl exit $curl_status)"
        # shellcheck disable=SC2317
        return 1
      }
    fi
  done
  printf '%s\n' '{"query":"query { maintenance }"}' \
    > "$result_directory/recovery-barrier-query.json"
  if status=$(curl --silent --show-error --connect-timeout 5 --max-time 30 \
    --header 'Content-Type: application/json' \
    --data-binary "@$result_directory/recovery-barrier-query.json" \
    --output /dev/null --write-out '%{http_code}' "$origin/graphql"); then
    [[ $status =~ ^[45][0-9][0-9]$ ]] || {
      die "recovery barrier unexpectedly served GraphQL POST with HTTP $status"
      # shellcheck disable=SC2317
      return 1
    }
  else
    curl_status=$?
    [[ $curl_status == 7 || $curl_status == 28 || $curl_status == 52 || $curl_status == 56 ]] || {
      die "recovery GraphQL POST probe failed unexpectedly (curl exit $curl_status)"
      # shellcheck disable=SC2317
      return 1
    }
  fi
}

verify_retained_recovery_lease() {
  local label=$1 expected_phase=$2
  bash "$driver" kubectl "$target_values" --namespace kube-system get lease recipe-db-deploy -o json \
    > "$result_directory/$label-lease.json"
  jq -e --arg uid "$release_lease_uid" --arg holder "$release_holder" --arg phase "$expected_phase" '
    .metadata.uid == $uid and .spec.holderIdentity == $holder
    and .metadata.annotations["recipe-db/operation"] == "restore"
    and .metadata.annotations["recipe-db/phase"] == $phase' \
    "$result_directory/$label-lease.json" > /dev/null
}

recovery_guard_snapshot() {
  local output=$1
  {
    bash "$driver" kubectl "$target_values" --namespace kube-system \
      get lease recipe-db-deploy -o json
    bash "$driver" kubectl "$target_values" --namespace kube-system \
      get configmap recipe-db-recovery-handoff -o json
    bash "$driver" kubectl "$target_values" \
      get deployments,statefulsets,daemonsets,jobs,cronjobs,pods,pvc,services,ingresses,configmaps,networkpolicies -o json
  } | jq -Scs '[.[] | if .kind == "List" then .items[] else . end |
      {kind,metadata:(.metadata | {name,namespace,uid,generation,labels,annotations}),spec,data}]
      | sort_by(.kind,.metadata.namespace,.metadata.name)' > "$output"
}

verify_recovery_refusals() {
  local label=$1 operation
  recovery_guard_snapshot "$result_directory/$label-before.json"
  for operation in deploy backup-enter; do
    if [[ $operation == deploy ]]; then
      if bash "$driver" deploy "$target_values" "$release" \
        > "$result_directory/logs/$label-$operation.log" 2>&1; then
        die 'normal deploy unexpectedly accepted retained recovery ownership'
        # shellcheck disable=SC2317
        return 1
      fi
    elif release_lifecycle backup-enter "$target_values" "$release" "$result_directory/state/$label-refused-backup" \
      > "$result_directory/logs/$label-$operation.log" 2>&1; then
      die 'backup-enter unexpectedly accepted retained recovery ownership'
      # shellcheck disable=SC2317
      return 1
    fi
    recovery_guard_snapshot "$result_directory/$label-$operation-after.json"
    cmp "$result_directory/$label-before.json" "$result_directory/$label-$operation-after.json" || return 1
  done
}

run_faulted_recovery() (
  local operation=$1 fault=$2 log=$3
  shift 3
  export REHEARSAL_FAULT_OPERATION="$operation" REHEARSAL_FAULT_ACTION="$fault"
  export REHEARSAL_FAULT_CONTEXT
  REHEARSAL_FAULT_CONTEXT=$(yq -r '.context' "$target_values")
  export REHEARSAL_FAULT_MARKER="$result_directory/$phase.fault"
  # Intercept only this disposable target's first destructive helper exec, after
  # it really completes. No production fault flags or fabricated state records.
  # shellcheck disable=SC2329
  kubectl() {
    local arguments=" $* " result=0
    command kubectl "$@" || result=$?
    if [[ $result == 0 && ! -e $REHEARSAL_FAULT_MARKER &&
      $arguments == *" --context $REHEARSAL_FAULT_CONTEXT "* &&
      $arguments == *" exec "* ]]; then
      if [[ ($REHEARSAL_FAULT_OPERATION == reset && $arguments == *"find /data"* &&
        $arguments == *"-exec rm -rf"*) ||
        ($REHEARSAL_FAULT_OPERATION == restore && $arguments == *" tar -xpkf "* &&
        $arguments == *" -C /data "*) ||
        ($REHEARSAL_FAULT_OPERATION == backup &&
        $arguments == *" -- tar -C /data/"* && $arguments == *" -cf - . "*) ]]; then
        printf '%s\n' "$REHEARSAL_FAULT_ACTION" > "$REHEARSAL_FAULT_MARKER"
        if [[ $REHEARSAL_FAULT_ACTION == term ]]; then
          kill -TERM "$$"
          return 143
        fi
        return 91
      fi
    fi
    return "$result"
  }
  export -f kubectl
  if release_lifecycle "$@" > "$log" 2>&1; then
    die 'faulted recovery unexpectedly succeeded'
  fi
  [[ -f $REHEARSAL_FAULT_MARKER ]] || die 'recovery failed before the requested fault was injected'
)

phase=recovery-storage-sentinels
sentinel_volume recipe-db rehearsal-unrelated create
# Loopback rehearsals do not obtain real certificates. Use the production ACME
# claim name and namespace with synthetic contents, never a real certificate.
sentinel_volume kube-system recipe-db-acme create
bash "$driver" kubectl "$target_values" get pvc -o json \
  | jq -Sc '[.items[] | {name:.metadata.name,uid:.metadata.uid,volume:.spec.volumeName}] | sort_by(.name)' \
    > "$result_directory/recovery-before-pvcs.json"
mark

phase=idle-site-reset
reset_state="$result_directory/state/idle-reset"
run_logged "$result_directory/logs/idle-reset-plan.log" release_lifecycle recovery-plan "$target_values" \
  "$package_manifest" "$archive" "$backup_id" "$reset_state"
start_public_keepalive_probe "$target_values" \
  || die 'could not establish a public GraphQL HTTP keep-alive connection before recovery reset'
run_logged "$result_directory/logs/idle-reset.log" release_lifecycle recovery-reset "$target_values" \
  "$package_manifest" "$archive" "$backup_id" "$reset_state" "RESET-$backup_id"
finish_public_keepalive_probe \
  || die 'recovery reset did not close the established public GraphQL connection'
verify_recovery_isolation "$reset_state"
verify_preserved_storage idle-reset
mark

phase=idle-site-recovery-restore
run_logged "$result_directory/logs/idle-recovery-restore.log" \
  release_lifecycle recovery-restore "$target_values" "$reset_state" \
  "$package_manifest" "$archive" "$backup_id" "RESTORE-$backup_id"
run_logged "$result_directory/logs/idle-recovery-read-only.log" \
  run_release_verifier "$source_inventory" "$release" read-only \
  "$(preservation_manifest_argument)" idle-site-recovery
approve_restore "$target_values" "$reset_state" "$backup_id" idle-site-recovery
run_logged "$result_directory/logs/idle-recovery-read-write.log" \
  run_release_verifier "$source_inventory" "$release" read-write \
  "$result_directory/verifier-manifests/idle-site-recovery.json" idle-site-recovery
verify_preserved_storage idle-restored
mark

phase=interrupted-reset
reset_state="$result_directory/state/interrupted-reset"
run_logged "$result_directory/logs/interrupted-reset-plan.log" \
  release_lifecycle recovery-plan "$target_values" "$package_manifest" "$archive" "$backup_id" "$reset_state"
run_faulted_recovery reset term "$result_directory/logs/interrupted-reset.log" \
  recovery-reset "$target_values" "$package_manifest" "$archive" "$backup_id" "$reset_state" "RESET-$backup_id"
verify_recovery_isolation "$reset_state"
verify_preserved_storage interrupted-reset
mark

phase=interrupted-reset-reset-again
run_logged "$result_directory/logs/interrupted-reset-retry-plan.log" \
  release_lifecycle recovery-plan "$target_values" "$package_manifest" "$archive" "$backup_id" "$reset_state"
run_logged "$result_directory/logs/interrupted-reset-retry.log" \
  release_lifecycle recovery-reset "$target_values" "$package_manifest" "$archive" \
  "$backup_id" "$reset_state" "RESET-$backup_id"
verify_recovery_isolation "$reset_state"
verify_preserved_storage reset-again
mark

for restore_fault in fail term; do
  if [[ $restore_fault == fail ]]; then phase="failed-restore"; else phase="interrupted-restore"; fi
  run_faulted_recovery restore "$restore_fault" "$result_directory/logs/$phase.log" \
    recovery-restore "$target_values" "$reset_state" "$package_manifest" "$archive" "$backup_id" "RESTORE-$backup_id"
  verify_recovery_isolation "$reset_state"
  verify_preserved_storage "$phase"
  mark
  phase="$phase-reset-again"
  run_logged "$result_directory/logs/$phase-plan.log" \
    release_lifecycle recovery-plan "$target_values" "$package_manifest" "$archive" "$backup_id" "$reset_state"
  run_logged "$result_directory/logs/$phase.log" \
    release_lifecycle recovery-reset "$target_values" "$package_manifest" "$archive" \
    "$backup_id" "$reset_state" "RESET-$backup_id"
  verify_recovery_isolation "$reset_state"
  verify_preserved_storage "$phase"
  mark
done

phase=reset-again-recovery-restore
run_logged "$result_directory/logs/reset-again-recovery-restore.log" \
  release_lifecycle recovery-restore "$target_values" "$reset_state" "$package_manifest" \
  "$archive" "$backup_id" "RESTORE-$backup_id"
run_logged "$result_directory/logs/reset-again-recovery-read-only.log" \
  run_release_verifier "$source_inventory" "$release" read-only \
  "$(preservation_manifest_argument)" reset-again-recovery
approve_restore "$target_values" "$reset_state" "$backup_id" reset-again-recovery
run_logged "$result_directory/logs/reset-again-recovery-read-write.log" \
  run_release_verifier "$source_inventory" "$release" read-write \
  "$result_directory/verifier-manifests/reset-again-recovery.json" reset-again-recovery
verify_preserved_storage reset-again-restored
mark

phase="retained-release-preparation"
release_state="$result_directory/state/maintenance"
start_public_keepalive_probe "$target_values" \
  || die 'could not establish a public GraphQL HTTP keep-alive connection before maintenance entry'
run_logged "$result_directory/logs/release-enter.log" \
  release_lifecycle maintenance-enter "$target_values" "$release" "$release_state"
finish_public_keepalive_probe \
  || die 'maintenance entry did not close the established public GraphQL connection'
release_holder=$(jq -er .backupId "$release_state/backup-state.json")
run_logged "$result_directory/logs/release-capture.log" \
  release_lifecycle backup-capture "$target_values" "$release_state"
mise_command=$(command -v mise)
printf '#!/bin/bash\nset -eu\n[[ $# == 2 && $1 == maintenance-restore ]] || exit 2\nexport HOME=%q\nexport PATH=%q:"$PATH"\ncd %q\nexec %q exec -- bash %q --release-sources-from-git maintenance-restore %q "$2"\n' \
  "$HOME" "$(dirname "$mise_command")" "$root" "$mise_command" "$driver" "$target_values" \
  > "$capture_command"
# Reuse the isolated uploader and fake remote to actually verify this release's
# pre-upgrade backup, rather than asserting a remote status that never happened.
run_logged "$result_directory/logs/release-upload.log" \
  python3 "$upload" nightly --config "$result_directory/secrets/backup.json"
release_backup_status=$(jq -er --arg holder "$release_holder" \
  'select(.backupId == $holder) | .status |
    select(. == "verified-upload" or . == "verified-unchanged")' \
  "$result_directory/state/status.json")
run_logged "$result_directory/logs/release-stage.log" \
  release_lifecycle release-stage "$target_values" "$release_state" "$candidate_release" \
  "$release_backup_status" "VERIFIED-$release_holder-$release_backup_status"
run_logged "$result_directory/logs/release-migration-plan.log" \
  release_lifecycle release-migration-plan "$target_values" "$release_state" "$candidate_release"
deadline=$((SECONDS + 1800))
migration_step=0
while ! jq -e '.migrationResult.outcome == "migration-succeeded"
  or .migrationResult.outcome == "no-migration-required"' \
  "$release_state/backup-state.json" > /dev/null; do
  ((SECONDS < deadline)) || die 'candidate migration did not complete before rehearsal deadline'
  migration_step=$((migration_step + 1))
  run_logged "$result_directory/logs/release-migration-$migration_step.log" \
    release_lifecycle release-migration-next "$target_values" "$release_state" "$candidate_release"
  sleep 2
done
run_logged "$result_directory/logs/release-start.log" \
  release_lifecycle release-start "$target_values" "$release_state" "$candidate_release"
configure_smoke_verifier_cluster "$target_values" target
if ! run_logged "$result_directory/logs/candidate-read-only.log" \
  run_release_verifier "$candidate_inventory" "$candidate_release" read-only \
  "$(preservation_manifest_argument)" retained-candidate-read-only; then
  grep -Fxq 'smoke-test failed: GraphQL request returned errors: search service is unavailable' \
    "$result_directory/logs/candidate-read-only.log" \
    || die 'candidate smoke verifier failed for a non-retryable reason'
  candidate_read_only_job=$(sed -nE \
    's/^smoke verifier: Job (smoke-[a-f0-9]{24}); failure resources will be retained$/\1/p' \
    "$result_directory/logs/candidate-read-only.log")
  [[ $candidate_read_only_job =~ ^smoke-[a-f0-9]{24}$ ]] \
    || die 'candidate smoke retry has no verifiable failed Job identity'
  printf 'job\t%s\n' "$candidate_read_only_job" >> "$smoke_verifier_resources_file"
  if grep -Fxq "configmap/$candidate_read_only_job-input created" \
    "$result_directory/logs/candidate-read-only.log"; then
    printf 'configmap\t%s-input\n' "$candidate_read_only_job" >> "$smoke_verifier_resources_file"
  fi
  sleep 30
  run_logged "$result_directory/logs/candidate-read-only-retry.log" \
    run_release_verifier "$candidate_inventory" "$candidate_release" read-only \
    "$(preservation_manifest_argument)" retained-candidate-read-only
fi
candidate_read_only_status=$verifier_last_status
[[ $candidate_read_only_status == passed || $candidate_read_only_status == unavailable ]] \
  || die 'candidate smoke verifier returned an invalid read-only result'
if [[ $candidate_read_only_status == passed ]]; then
  candidate_read_only_notes='Release-selected smoke verifier passed while application access remained blocked.'
else
  candidate_read_only_notes='Release-selected smoke verifier unavailable; read-only checks were not performed.'
fi
run_logged "$result_directory/logs/release-read-only-result.log" \
  release_lifecycle release-readonly-result "$target_values" "$release_state" "$candidate_release" \
  "$candidate_read_only_status" "$candidate_read_only_notes" \
  "READONLY-$release_holder-$candidate_read_only_status"
run_logged "$result_directory/logs/release-reopen.log" \
  release_lifecycle release-reopen "$target_values" "$release_state" "$candidate_release" "OPEN-$release_holder"
run_logged "$result_directory/logs/candidate-read-write.log" \
  run_release_verifier "$candidate_inventory" "$candidate_release" read-write \
  "$result_directory/verifier-manifests/candidate-reopened.json" retained-candidate-read-write
verify_preserved_storage candidate-reopened
candidate_read_write_status=$verifier_last_status
[[ $candidate_read_write_status == passed || $candidate_read_write_status == unavailable ]] \
  || die 'candidate smoke verifier returned an invalid read-write result'
if [[ $candidate_read_write_status == passed ]]; then
  candidate_read_write_notes='Release-selected smoke verifier passed after disposable reopening.'
else
  candidate_read_write_notes='Release-selected smoke verifier unavailable; read-write checks were not performed.'
fi
run_logged "$result_directory/logs/release-website-result.log" \
  release_lifecycle release-website-result "$target_values" "$release_state" "$candidate_release" \
  "$candidate_read_write_status" "$candidate_read_write_notes" \
  "WEBSITE-$release_holder-$candidate_read_write_status"
if [[ $candidate_read_write_status == unavailable ]]; then
  run_logged "$result_directory/logs/release-disposition.log" \
    release_lifecycle release-disposition "$target_values" "$release_state" "$candidate_release" \
    accept-partial-failure "DISPOSITION-$release_holder-accept-partial-failure"
fi
mark

phase="retained-failed-release"
run_faulted_recovery backup fail "$result_directory/logs/post-release-capture-failure.log" \
  release-backup-capture "$target_values" "$release_state" "$candidate_release"
jq -e '.status == "recovery-required" and
  .phase == "post-release-backup-failed"' \
  "$release_state/backup-state.json" > /dev/null
verify_preserved_storage retained-failed-release
bash "$driver" kubectl "$target_values" --namespace kube-system get lease recipe-db-deploy -o json \
  > "$result_directory/pre-closeout-lease.json"
release_lease_uid=$(jq -er --arg holder "$release_holder" \
  'select(.spec.holderIdentity == $holder) | .metadata.uid' "$result_directory/pre-closeout-lease.json")
run_logged "$result_directory/logs/failed-candidate-read-only.log" \
  run_release_verifier "$candidate_inventory" "$candidate_release" read-only \
  "$(preservation_manifest_argument)" retained-failed-candidate-read-only
mark

phase="retained-failed-release-closeout"
configure_smoke_verifier_cluster "$target_values" target
run_logged "$result_directory/logs/pre-closeout-verifier-cleanup.log" \
  smoke_verifier_cleanup_retained_workloads
run_logged "$result_directory/logs/release-closeout.log" \
  release_lifecycle release-closeout "$target_values" "$release_state" "$release_holder" "CLOSEOUT-$release_holder"
jq -e --arg uid "$release_lease_uid" --arg holder "$release_holder" '
  .status == "recovery-closed" and .phase == "recovery-closed"
  and .recoveryCloseout.ownershipRetained == true and .recoveryCloseout.ownershipReleased == false
  and .recoveryCloseout.leaseUid == $uid and .recoveryCloseout.holder == $holder' \
  "$release_state/backup-state.json" > /dev/null
verify_retained_recovery_lease closeout recovery-ready
verify_recovery_barrier "$reset_state"
verify_preserved_storage release-closed
verify_recovery_refusals after-closeout
verify_retained_recovery_lease after-closeout-refusals recovery-ready
mark

phase=after-closeout-reset
reset_state="$result_directory/state/after-closeout-reset"
run_logged "$result_directory/logs/after-closeout-plan.log" \
  release_lifecycle recovery-plan "$target_values" "$package_manifest" "$archive" "$backup_id" "$reset_state"
run_logged "$result_directory/logs/after-closeout-reset.log" \
  release_lifecycle recovery-reset "$target_values" "$package_manifest" "$archive" \
  "$backup_id" "$reset_state" "RESET-$backup_id"
verify_recovery_isolation "$reset_state"
verify_retained_recovery_lease after-closeout-reset reset-ready
verify_preserved_storage after-closeout-reset
verify_recovery_refusals after-closeout-reset
verify_retained_recovery_lease after-reset-refusals reset-ready
mark

phase=after-closeout-recovery-restore
run_logged "$result_directory/logs/after-closeout-restore.log" \
  release_lifecycle recovery-restore "$target_values" "$reset_state" "$package_manifest" \
  "$archive" "$backup_id" "RESTORE-$backup_id"
run_logged "$result_directory/logs/after-closeout-read-only.log" \
  run_release_verifier "$source_inventory" "$release" read-only \
  "$(preservation_manifest_argument)" after-closeout-recovery
approve_restore "$target_values" "$reset_state" "$backup_id" after-closeout-recovery
run_logged "$result_directory/logs/after-closeout-read-write.log" \
  run_release_verifier "$source_inventory" "$release" read-write \
  "$result_directory/verifier-manifests/after-closeout-recovery.json" after-closeout-recovery
verify_preserved_storage after-closeout-restored
mark

phase=verifier-unseed
if $manifest_seeded; then
  configure_smoke_verifier_cluster "$source_values" source
  run_logged "$result_directory/logs/source-unseed.log" \
    run_release_verifier "$source_inventory" "$release" unseed "$preservation_manifest" source-unseed
  configure_smoke_verifier_cluster "$target_values" target
  run_logged "$result_directory/logs/target-unseed.log" \
    run_release_verifier "$source_inventory" "$release" unseed "$preservation_manifest" target-unseed
fi

phase=verifier-resource-cleanup
configure_smoke_verifier_cluster "$source_values" source
run_logged "$result_directory/logs/source-verifier-cleanup.log" smoke_verifier_cleanup_retained
kube --namespace "$namespace" delete "secret/$smoke_verifier_secret" \
  --ignore-not-found=true --wait=true > "$result_directory/logs/source-secret-cleanup.log" 2>&1
configure_smoke_verifier_cluster "$target_values" target
run_logged "$result_directory/logs/target-verifier-cleanup.log" smoke_verifier_cleanup_retained
kube --namespace "$namespace" delete "secret/$smoke_verifier_secret" \
  --ignore-not-found=true --wait=true > "$result_directory/logs/target-secret-cleanup.log" 2>&1
cleanup_succeeded=true
mark

verify_owned_cluster() {
  local cluster=$1 container=$2 values=$3 actual
  [[ -n $container ]] || return 1
  actual=$(docker inspect --format '{{.Id}}' "k3d-$cluster-server-0") || return 1
  [[ $actual == "$container" ]] || return 1
  bash "$driver" verify "$values" > "$result_directory/logs/$cluster-verify.log" 2>&1
}

run_cleanup_command() {
  local status cleanup_signal=0 gate="$result_directory/.cleanup-gate" gate_fd
  trap 'cleanup_signal=130' INT
  trap 'cleanup_signal=143' TERM
  mkfifo -m 600 "$gate" || return 1
  exec {gate_fd}<> "$gate"
  if ((cleanup_signal != 0)); then interrupt "$cleanup_signal"; fi
  setsid bash -c 'IFS= read -r < "$1" || exit 1; shift; "$@"' cleanup-gate "$gate" "$@" &
  active_cleanup_pid=$!
  trap 'interrupt 130' INT
  trap 'interrupt 143' TERM
  if ((cleanup_signal != 0)); then interrupt "$cleanup_signal"; fi
  printf 'start\n' >&"$gate_fd"
  wait "$active_cleanup_pid" && status=0 || status=$?
  active_cleanup_pid=''
  exec {gate_fd}>&-
  ((status == 0)) || return "$status"
  rm -- "$gate" || return 1
  return "$status"
}

delete_owned_cluster() {
  local cluster=$1 container=$2 values=$3 state=$4 clusters containers
  verify_owned_cluster "$cluster" "$container" "$values" || return 1
  printf -v "$state" '%s' uncertain
  run_cleanup_command bash "$driver" delete "$values" "DELETE-$cluster-AND-ALL-DATA" \
    > "$result_directory/logs/$cluster-delete.log" 2>&1 || return 1
  clusters=$(k3d cluster list -o json) || return 1
  jq -e --arg cluster "$cluster" 'type == "array" and all(.[]; .name != $cluster)' \
    <<< "$clusters" > /dev/null || return 1
  containers=$(docker ps -aq --no-trunc --filter "id=$container") || return 1
  [[ -z $containers ]] || return 1
  containers=$(docker ps -aq --no-trunc --filter "label=k3d.cluster=$cluster") || return 1
  [[ -z $containers ]] || return 1
  printf -v "$state" '%s' removed
}

cleanup_rehearsal() {
  local path
  verify_owned_cluster "$source_cluster" "$source_container" "$source_values" || return 1
  verify_owned_cluster "$target_cluster" "$target_container" "$target_values" || return 1
  delete_owned_cluster "$source_cluster" "$source_container" "$source_values" source_cleanup || return 1
  delete_owned_cluster "$target_cluster" "$target_container" "$target_values" target_cleanup || return 1
  files_cleanup=partial
  for path in "$result_directory"/* "$result_directory"/.[!.]* "$result_directory"/..?*; do
    [[ -e $path || -L $path ]] || continue
    case ${path##*/} in result.json | phases.json | verifier-results.jsonl) continue ;; esac
    run_cleanup_command rm -rf -- "$path" || return 1
  done
  files_cleanup=removed
}

phase=rehearsal-cleanup
cleanup_rehearsal || die 'cleanup incomplete; no further deletion will be attempted'
mark
