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
for tool in curl docker jq k3d kubectl mkfifo openssl oras python3 setsid sha256sum yq; do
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
recipe_id=''
tag_id=''
backup_id=''
cleanup_succeeded=false
source_cleanup=not-attempted
target_cleanup=not-attempted
files_cleanup=not-attempted
active_cleanup_pid=''
result_created=false
finish_signal=0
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

write_result() {
  local success=$1 finished elapsed staging_bytes available_bytes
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
  jq -n --arg release "$release" --arg candidateRelease "$candidate_release" \
    --arg source "$source_cluster" --arg target "$target_cluster" \
    --arg backupId "$backup_id" --arg revision "$revision" \
    --arg sourceContainer "$source_container" --arg targetContainer "$target_container" \
    --argjson sourceHttpPort "$source_http_port" --argjson targetHttpPort "$target_http_port" \
    --argjson sourceApiPort "$source_api_port" --argjson targetApiPort "$target_api_port" \
    --arg phase "$phase" --arg started "$started" \
    --arg finished "$finished" --argjson elapsedSeconds "$elapsed" \
    --argjson stagingBytes "$staging_bytes" --argjson availableBytes "$available_bytes" \
    --argjson success "$success" --argjson cleanupSucceeded "$cleanup_succeeded" \
    --arg sourceCleanup "$source_cleanup" --arg targetCleanup "$target_cleanup" \
    --arg filesCleanup "$files_cleanup" \
    --slurpfile phases "$result_directory/phases.json" \
    '{schemaVersion:1,success:$success,phase:$phase,startedAt:$started,finishedAt:$finished,
      elapsedSeconds:$elapsedSeconds,release:$release,candidateRelease:$candidateRelease,revision:$revision,
      sourceCluster:{name:$source,containerId:$sourceContainer,httpPort:$sourceHttpPort,apiPort:$sourceApiPort},
      targetCluster:{name:$target,containerId:$targetContainer,httpPort:$targetHttpPort,apiPort:$targetApiPort},
      backupId:$backupId,phases:$phases[0],stagingBytes:$stagingBytes,
      availableBytesAfter:$availableBytes,testRecordCleanupSucceeded:$cleanupSucceeded,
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
  "$result_directory/uploader-staging" "$result_directory/bin" "$result_directory/fake-remote"
printf '[]\n' > "$result_directory/phases.json"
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

phase=synthetic-fixtures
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
release_manifest="$result_directory/release-manifest.json"
run_logged "$result_directory/logs/release-manifest.log" oras manifest fetch "$release" \
  --output "$release_manifest"
revision=$(jq -er '.annotations["org.opencontainers.image.revision"] |
  select(test("^[a-f0-9]{40}$"))' "$release_manifest")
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

graphql_at() {
  local values=$1 query=$2 variables=${3:-'{}'} origin status
  local retry=()
  graphql_http_status=''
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
  graphql_http_status=$status
  [[ $status == 200 ]] && jq -e '(.errors // [] | length) == 0 and .data != null' \
    "$response" > /dev/null
}

tag_category_shape() {
  local values=$1
  if graphql_at "$values" 'query { tags @skip(if: true) { category } }'; then
    printf 'enum'
  elif [[ $graphql_http_status == 200 ]] && jq -e '
    .data == null and (.errors | length == 1) and
    .errors[0].message == "Field \"category\" of type \"TagCategory\" must have a selection of subfields"
  ' "$response" > /dev/null; then
    printf 'object'
  else
    return 1
  fi
}

create_fixture_recipe() {
  local values=$1 name=$2 inspiration=$3 shape category_type category
  shape=$(tag_category_shape "$values") || return 1
  if [[ $shape == enum ]]; then
    category_type='TagCategory!'
    category='CUISINE'
  else
    category_type='ID!'
    category='cuisine'
  fi
  graphql_at "$values" \
    'mutation($value: RecipeInput!) { createRecipe(value: $value) { id name } }' \
    "$(jq -nc --arg name "$name" --arg url "$inspiration" \
      '{value:{name:$name,method:"synthetic backup rehearsal",inspirations:[$url]}}')" || return 1
  recipe_id=$(jq -er '.data.createRecipe.id | select(type == "string" and length > 0)' "$response") || return 1
  graphql_at "$values" \
    "mutation(\$category: $category_type, \$name: String!) { createTag(category: \$category, name: \$name) { id name } }" \
    "$(jq -nc --arg name "$name" --arg category "$category" '{category:$category,name:$name}')" || return 1
  tag_id=$(jq -er '.data.createTag.id | select(type == "string" and length > 0)' "$response") || return 1
  graphql_at "$values" \
    'mutation($recipe: ID!, $tag: ID!) { addRecipeTag(recipeId: $recipe, tagId: $tag) }' \
    "$(jq -nc --arg recipe "$recipe_id" --arg tag "$tag_id" '{recipe:$recipe,tag:$tag}')" || return 1
  graphql_at "$values" 'mutation($id: ID!, $rating: Int!) { rate(id: $id, rating: $rating) { average count } }' \
    "$(jq -nc --arg id "$recipe_id" '{id:$id,rating:5}')" || return 1
  [[ $(jq -er '.data.rate.count' "$response") == 1 ]]
}

verify_fixture_recipe() {
  local values=$1 expected_name=$2 shape category_field expected_category
  shape=$(tag_category_shape "$values") || return 1
  if [[ $shape == enum ]]; then
    category_field='category'
    expected_category='CUISINE'
  else
    category_field='category { id }'
    expected_category='cuisine'
  fi
  graphql_at "$values" \
    "query(\$id: ID!) { recipe(id: \$id) { id name method image { url thumbUrl } inspirations { url } rating { average count } tags { id $category_field name } } }" \
    "$(jq -nc --arg id "$recipe_id" '{id:$id}')" || return 1
  jq -e --arg id "$recipe_id" --arg name "$expected_name" --arg tag "$tag_id" \
    --arg category "$expected_category" \
    '.data.recipe.id == $id and .data.recipe.name == $name
      and .data.recipe.method == "synthetic backup rehearsal"
      and .data.recipe.rating.count == 1 and .data.recipe.rating.average == 5
      and (.data.recipe.inspirations | length == 1)
      and (.data.recipe.inspirations[0].url | startswith("https://backup-e2e.invalid/"))
      and any(.data.recipe.tags[];
        .id == $tag and (if (.category | type) == "object" then .category.id else .category end) == $category)
      and (.data.recipe.image.url | test("^/public/[^/]+-[a-f0-9]{64}[.]png$"))
      and (.data.recipe.image.thumbUrl | test("^/public/[^/]+-[a-f0-9]{64}-thumb[.]png$"))' \
    "$response" > /dev/null || return 1
  image_url=$(jq -er '.data.recipe.image.url' "$response")
  thumb_url=$(jq -er '.data.recipe.image.thumbUrl' "$response")
  local origin path digest
  origin=$(yq -r '.origin' "$values")
  for path in "$image_url" "$thumb_url"; do
    curl --silent --show-error --fail --connect-timeout 5 --max-time 30 \
      --config "$curl_config" --output "$result_directory/image.png" "$origin$path" || return 1
    digest=$(sha256sum "$result_directory/image.png" | cut -d ' ' -f1)
    case "$path" in
      *-"$digest"-thumb.png | *-"$digest".png) ;;
      *) return 1 ;;
    esac
  done
}

verify_write_propagation() {
  local values=$1 updated_name=$2 deadline search_found=false
  graphql_at "$values" \
    'mutation($id: ID!, $value: RecipeInput!) { updateRecipe(id: $id, value: $value) { id name } }' \
    "$(jq -nc --arg id "$recipe_id" --arg name "$updated_name" '{id:$id,value:{name:$name}}')" \
    || die 'disposable rehearsal write failed after reopening'
  deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    if graphql_at "$values" \
      'query($options: JSON!) { searchRecipes(options: $options) { recipes { id name } found } }' \
      "$(jq -nc --arg name "$updated_name" \
        '{options:{q:$name,query_by:"name",per_page:100,prefix:false,num_typos:0,split_join_tokens:"off"}}')" \
      && jq -e --arg id "$recipe_id" \
        'any(.data.searchRecipes.recipes[]; .id == $id)' "$response" > /dev/null; then
      search_found=true
      break
    fi
    sleep 2
  done
  [[ $search_found == true ]] || die 'disposable rehearsal write did not propagate to search'
  verify_fixture_recipe "$values" "$updated_name" \
    || die 'disposable rehearsal write did not propagate to recipe reads'
}

phase=synthetic-source-data
recipe_name="BackupE2E$(date -u +%Y%m%dT%H%M%SZ)$$"
inspiration="https://backup-e2e.invalid/$recipe_name"
create_fixture_recipe "$source_values" "$recipe_name" "$inspiration"
jq -n --arg id "$recipe_id" --arg tag "$tag_id" --arg name "$recipe_name" \
  --arg inspiration "$inspiration" \
  '{recipeId:$id,tagId:$tag,recipeName:$name,inspiration:$inspiration}' \
  > "$result_directory/test-record.json"
upload_request="$result_directory/upload-request.json"
jq -n --arg id "$recipe_id" \
  '{query:"mutation($id: ID!, $file: Upload!) { addImage(recipeId: $id, file: $file) { url thumbUrl } }",
    variables:{id:$id,file:null}}' > "$upload_request"
curl --silent --show-error --fail --connect-timeout 5 --max-time 60 \
  --config "$curl_config" --header 'Accept: application/json' \
  --form "operations=<$upload_request" --form 'map={"0":["variables.file"]}' \
  --form "0=@$root/graphql-test/fixtures/test.jpg;type=image/jpeg" \
  --output "$response" "$(yq -r '.origin' "$source_values")/graphql"
jq -e '(.errors // [] | length) == 0 and .data.addImage.url != null' "$response" > /dev/null
verify_fixture_recipe "$source_values" "$recipe_name"
mark

phase=source-snapshot
source_snapshot="$result_directory/snapshots/source"
run_logged "$result_directory/logs/source-backup.log" \
  release_lifecycle backup-run "$source_values" "$release" "$source_snapshot"
verify_fixture_recipe "$source_values" "$recipe_name"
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
approve_restore "$target_values" "$result_directory/state/restore" "$backup_id" fresh-target
verify_fixture_recipe "$target_values" "$recipe_name"
mark

phase=post-restore-change-propagation
updated_name="${recipe_name}Restored"
verify_write_propagation "$target_values" "$updated_name"
target_origin=$(yq -r '.origin' "$target_values")
curl --silent --show-error --fail --connect-timeout 5 --max-time 30 \
  --config "$curl_config" --header 'Accept: text/html' --get \
  --data-urlencode "q=$updated_name" --output "$result_directory/browse.html" "$target_origin/"
grep -qF "$recipe_id" "$result_directory/browse.html"
mark

sentinel_volume() {
  local namespace=$1 name=$2 action=$3 image manifest="$result_directory/sentinel.json"
  image=$(yq -r '.infrastructure.maintenance' "$target_values")
  if [[ $action == create ]]; then
    jq -n --arg ns "$namespace" --arg name "$name" '{
      apiVersion:"v1",kind:"PersistentVolumeClaim",
      metadata:{namespace:$ns,name:$name,labels:{"recipe-db/rehearsal-sentinel":"true"}},
      spec:{accessModes:["ReadWriteOnce"],storageClassName:"local-path",
        resources:{requests:{storage:"16Mi"}}}}' > "$manifest"
    bash "$driver" kubectl "$target_values" --namespace "$namespace" create -f "$manifest" \
      > "$result_directory/logs/$name-create.log" 2>&1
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
      volumes:[{name:"data",persistentVolumeClaim:{claimName:$name}}]}}' > "$manifest"
  bash "$driver" kubectl "$target_values" --namespace "$namespace" create -f "$manifest" \
    > "$result_directory/logs/$name-pod-create.log" 2>&1
  bash "$driver" kubectl "$target_values" --namespace "$namespace" wait \
    --for=jsonpath='{.status.phase}'=Succeeded "pod/$name" --timeout=180s \
    > "$result_directory/logs/$name-pod-wait.log" 2>&1
  if [[ $action != create ]]; then
    bash "$driver" kubectl "$target_values" --namespace "$namespace" logs "$name" \
      > "$result_directory/$name-content"
    [[ $(cat "$result_directory/$name-content") == unrelated-storage-must-survive ]] || return 1
  fi
  bash "$driver" kubectl "$target_values" --namespace "$namespace" delete pod "$name" \
    --wait=true --timeout=180s > "$result_directory/logs/$name-pod-delete.log" 2>&1
  bash "$driver" kubectl "$target_values" --namespace "$namespace" get pvc "$name" -o json \
    | jq -er '.metadata.uid' > "$result_directory/$name-$action.uid"
  if [[ $action != create ]]; then
    cmp "$result_directory/$name-create.uid" "$result_directory/$name-$action.uid" || return 1
  fi
}

verify_preserved_storage() {
  local label=$1
  bash "$driver" kubectl "$target_values" get pvc -o json \
    | jq -Sc '[.items[] | {name:.metadata.name,uid:.metadata.uid,volume:.spec.volumeName}] | sort_by(.name)' \
      > "$result_directory/$label-pvcs.json"
  cmp "$result_directory/recovery-before-pvcs.json" "$result_directory/$label-pvcs.json" || return 1
  sentinel_volume recipe-db rehearsal-unrelated verify
  sentinel_volume kube-system recipe-db-acme verify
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
  verify_recovery_barrier
}

verify_recovery_barrier() {
  local origin status
  bash "$driver" kubectl "$target_values" get pods -o json \
    > "$result_directory/recovery-pods.json"
  jq -e 'all(.items[];
    (.status.phase == "Succeeded" or .status.phase == "Failed") or
    (.metadata.labels["app.kubernetes.io/part-of"] != "recipe-db"
      and all(.spec.volumes[]?; .persistentVolumeClaim == null)))' \
    "$result_directory/recovery-pods.json" > /dev/null || return 1
  origin=$(yq -r '.origin' "$target_values")
  local path
  for path in / /graphql /public/rehearsal-missing.png; do
    status=$(curl --silent --show-error --connect-timeout 5 --max-time 30 \
      --output /dev/null --write-out '%{http_code}' "$origin$path")
    [[ $status == 503 ]] || {
      die "recovery barrier did not block $path"
      # shellcheck disable=SC2317
      return 1
    }
  done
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
        ($REHEARSAL_FAULT_OPERATION == backup && $arguments == *" -- tar -C /data -cf - . "*) ]]; then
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
run_logged "$result_directory/logs/idle-reset.log" release_lifecycle recovery-reset "$target_values" \
  "$package_manifest" "$archive" "$backup_id" "$reset_state" "RESET-$backup_id"
verify_recovery_isolation "$reset_state"
verify_preserved_storage idle-reset
mark

phase=idle-site-recovery-restore
run_logged "$result_directory/logs/idle-recovery-restore.log" \
  release_lifecycle recovery-restore "$target_values" "$reset_state" \
  "$package_manifest" "$archive" "$backup_id" "RESTORE-$backup_id"
approve_restore "$target_values" "$reset_state" "$backup_id" idle-site-recovery
verify_fixture_recipe "$target_values" "$recipe_name"
verify_write_propagation "$target_values" "${recipe_name}IdleRecovery"
verify_write_propagation "$target_values" "$recipe_name"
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
  if [[ $restore_fault == fail ]]; then phase=failed-restore; else phase=interrupted-restore; fi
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
approve_restore "$target_values" "$reset_state" "$backup_id" reset-again-recovery
verify_fixture_recipe "$target_values" "$recipe_name"
verify_write_propagation "$target_values" "${recipe_name}ResetAgain"
verify_write_propagation "$target_values" "$recipe_name"
verify_preserved_storage reset-again-restored
mark

phase=retained-release-preparation
release_state="$result_directory/state/maintenance"
run_logged "$result_directory/logs/release-enter.log" \
  release_lifecycle maintenance-enter "$target_values" "$release" "$release_state"
release_holder=$(jq -er .backupId "$release_state/backup-state.json")
run_logged "$result_directory/logs/release-capture.log" \
  release_lifecycle backup-capture "$target_values" "$release_state"
printf '#!/bin/bash\nset -eu\n[[ $# == 2 && $1 == maintenance-restore ]] || exit 2\ncd %q\nexec %q exec -- bash %q --release-sources-from-git maintenance-restore %q "$2"\n' \
  "$root" "$(command -v mise)" "$driver" "$target_values" > "$capture_command"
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
verify_fixture_recipe "$target_values" "$recipe_name" || die 'candidate read-only fixture verification failed'
run_logged "$result_directory/logs/release-read-only-result.log" \
  release_lifecycle release-readonly-result "$target_values" "$release_state" "$candidate_release" \
  passed 'Disposable rehearsal verified synthetic recipe, image, tags and rating.' "READONLY-$release_holder-passed"
run_logged "$result_directory/logs/release-reopen.log" \
  release_lifecycle release-reopen "$target_values" "$release_state" "$candidate_release" "OPEN-$release_holder"
verify_fixture_recipe "$target_values" "$recipe_name"
run_logged "$result_directory/logs/release-website-result.log" \
  release_lifecycle release-website-result "$target_values" "$release_state" "$candidate_release" \
  passed 'Disposable rehearsal verified synthetic recipe, image, tags and rating.' "WEBSITE-$release_holder-passed"
mark

phase=retained-failed-release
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
verify_fixture_recipe "$target_values" "$recipe_name"
mark

phase=retained-failed-release-closeout
run_logged "$result_directory/logs/release-closeout.log" \
  release_lifecycle release-closeout "$target_values" "$release_state" "$release_holder" "CLOSEOUT-$release_holder"
jq -e --arg uid "$release_lease_uid" --arg holder "$release_holder" '
  .status == "recovery-closed" and .phase == "recovery-closed"
  and .recoveryCloseout.ownershipRetained == true and .recoveryCloseout.ownershipReleased == false
  and .recoveryCloseout.leaseUid == $uid and .recoveryCloseout.holder == $holder' \
  "$release_state/backup-state.json" > /dev/null
verify_retained_recovery_lease closeout recovery-ready
verify_recovery_barrier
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
approve_restore "$target_values" "$reset_state" "$backup_id" after-closeout-recovery
verify_fixture_recipe "$target_values" "$recipe_name"
verify_write_propagation "$target_values" "${recipe_name}CloseoutRecovery"
verify_write_propagation "$target_values" "$recipe_name"
verify_preserved_storage after-closeout-restored
mark

cleanup_test_record() {
  local values=$1 label=$2
  graphql_at "$values" \
    'mutation($recipe: ID!, $tag: ID!) { removeRecipeTag(recipeId: $recipe, tagId: $tag) }' \
    "$(jq -nc --arg recipe "$recipe_id" --arg tag "$tag_id" '{recipe:$recipe,tag:$tag}')"
  graphql_at "$values" 'mutation($id: ID!) { deleteRecipe(id: $id) }' \
    "$(jq -nc --arg id "$recipe_id" '{id:$id}')"
  graphql_at "$values" 'mutation($id: ID!) { deleteTag(id: $id) }' \
    "$(jq -nc --arg id "$tag_id" '{id:$id}')"
  run_logged "$result_directory/logs/$label-cleanup-backup.log" \
    release_lifecycle backup-run "$values" "$release" "$result_directory/snapshots/$label-cleanup"
  graphql_at "$values" 'query($id: ID!) { recipe(id: $id) { id } rating(id: $id) { count } tags { id } }' \
    "$(jq -nc --arg id "$recipe_id" '{id:$id}')"
  jq -e --arg tag "$tag_id" \
    '.data.recipe == null and .data.rating.count == 0
      and (all(.data.tags[]; .id != $tag))' "$response" > /dev/null
}

phase=test-record-cleanup
cleanup_test_record "$target_values" target
cleanup_test_record "$source_values" source
python3 - "$result_directory/secrets" "$result_directory/test-record.json" "$result_directory/logs" << 'PY'
import json
from pathlib import Path
import sys

secrets_path, record_path, logs_path = map(Path, sys.argv[1:])
record = json.loads(record_path.read_text())
needles = [(secrets_path / "owner-token").read_text().strip()] + list(record.values())
for path in logs_path.rglob("*"):
    if path.is_file():
        content = path.read_text(errors="replace")
        if any(needle and needle in content for needle in needles):
            print("synthetic credential or test data was written to a log", file=sys.stderr)
            raise SystemExit(1)
PY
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
    case ${path##*/} in result.json | phases.json) continue ;; esac
    run_cleanup_command rm -rf -- "$path" || return 1
  done
  files_cleanup=removed
}

phase=rehearsal-cleanup
cleanup_rehearsal || die 'cleanup incomplete; no further deletion will be attempted'
mark
