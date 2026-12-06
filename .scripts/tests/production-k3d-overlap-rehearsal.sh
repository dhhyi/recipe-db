#!/usr/bin/env bash
set -Eeuo pipefail
set +x
umask 077

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
driver="$root/.scripts/production-k3d.sh"
values=${1:?usage: production-k3d-overlap-rehearsal.sh VALUES RELEASE CURL_CONFIG RESULT_DIRECTORY}
release=${2:?missing immutable release}
curl_config=${3:?missing owner curl configuration}
result=${4:?missing new result directory}
[[ $# == 4 && $result == "$root/.local/"* && ! -e $result ]] || {
  echo 'Result directory must be new and inside .local in this worktree' >&2
  exit 1
}
result_parent=$(dirname "$result")
[[ -d $result_parent && $(realpath -e "$result_parent") == "$result_parent" ]] || {
  echo 'Result directory parent must exist without symlink traversal' >&2
  exit 1
}
[[ $release =~ ^ghcr\.io/dhhyi/recipe-db-releases@sha256:[a-f0-9]{64}$ ]] || exit 1
cluster=$(yq -r '.cluster' "$values")
context=$(yq -r '.context' "$values")
namespace=$(yq -r '.namespace' "$values")
origin=$(yq -r '.origin' "$values")
http_port=$(yq -r '.httpPort' "$values")
rehearsal_id=$(yq -r '.rehearsalId' "$values")
[[ $(yq -r '.target' "$values") == local &&
$rehearsal_id =~ ^[a-f0-9]{16}$ &&
$cluster == "recipe-db-rehearsal-${rehearsal_id:0:8}-s" &&
$context == "k3d-$cluster" && $namespace == recipe-db &&
$http_port =~ ^[1-9][0-9]{0,4}$ && $http_port -le 65535 &&
$origin == "http://127.0.0.1:$http_port" ]] || {
  echo 'Expected the isolated source cluster of a local backup rehearsal' >&2
  exit 1
}
mkdir "$result"
backup_pid=''
forward_pid=''
watchdog_pid=''
search_stopped=false
search_container=''
search_pid=''
node="k3d-$cluster-server-0"
node_id=''
search_process_matches() {
  local current_node
  current_node=$(docker inspect --format '{{.Id}}' "$node") || return 1
  [[ $current_node == "$node_id" ]] || return 1
  docker exec "$node" crictl inspect "$search_container" \
    | jq -e --arg uid "$search_uid" --argjson pid "$search_pid" '
      .status.state == "CONTAINER_RUNNING" and .status.metadata.name == "search"
      and .status.labels["io.kubernetes.pod.uid"] == $uid and .info.pid == $pid' > /dev/null \
    || return 1
}
resume_search() {
  search_process_matches || return 1
  docker exec "$node" kill -CONT "$search_pid"
}
stop_forward() {
  [[ -n $forward_pid ]] || return 0
  # The driver and kubectl share a separate session, so both receive TERM.
  kill -TERM -- "-$forward_pid" 2> /dev/null || kill -TERM "$forward_pid" 2> /dev/null || true
  wait "$forward_pid" 2> /dev/null || true
  forward_pid=''
}
cleanup() {
  local status=$?
  trap - EXIT INT TERM
  if $search_stopped; then
    if resume_search; then
      search_stopped=false
    else
      echo 'Could not resume the isolated search process' >&2
      status=1
      if [[ -n $watchdog_pid ]]; then
        wait "$watchdog_pid" || true
        watchdog_pid=''
      fi
    fi
  fi
  if [[ -n $watchdog_pid ]]; then
    kill "$watchdog_pid" 2> /dev/null || true
    wait "$watchdog_pid" 2> /dev/null || true
  fi
  stop_forward
  if [[ -n $backup_pid ]]; then
    wait "$backup_pid" || status=1
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

pause_search() {
  search_process_matches || return 1
  search_stopped=true
  # Arm recovery before SIGSTOP, including when signal delivery reports an error.
  (
    timer=''
    trap 'if [[ -n $timer ]]; then kill "$timer" 2> /dev/null || true; wait "$timer" 2> /dev/null || true; fi; exit 0' TERM INT
    sleep 100 &
    timer=$!
    wait "$timer"
    timer=''
    resume_search
  ) > "$result/watchdog.log" 2>&1 &
  watchdog_pid=$!
  docker exec "$node" kill -STOP "$search_pid" || return 1
  docker exec "$node" grep -Eq '^State:[[:space:]]+T' "/proc/$search_pid/status"
}

kube() {
  bash "$driver" kubectl "$values" "$@"
}
graphql() {
  local query=$1 response=$2
  local -a retry=()
  [[ $query != query* ]] || retry=(--retry 5 --retry-delay 2 --retry-max-time 30 --retry-connrefused)
  jq -n --arg query "$query" '{query:$query}' > "$result/request.json"
  curl --silent --show-error --connect-timeout 5 --max-time 20 \
    "${retry[@]}" \
    --config "$curl_config" --header 'Content-Type: application/json' \
    --data-binary "@$result/request.json" --output "$response" \
    --write-out '%{http_code}' "$origin/graphql"
}
require_maintenance() {
  [[ $1 == 503 ]] || return 1
  jq -e '.code == "maintenance-mode"' "$2" > /dev/null
}
cleanup_not_started() {
  [[ ! -s $1 ]] || jq -e '
    .metadata.name == "backup-cleanup" and
    .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db" and
    .spec.suspend == true and .status.startTime == null and
    (.status.active // 0) == 0 and (.status.succeeded // 0) == 0 and
    (.status.failed // 0) == 0 and
    all(.status.conditions[]?;
      (.type != "Complete" and .type != "Failed") or .status != "True")' "$1" > /dev/null || return 1
  jq -e '.items == []' "$2" > /dev/null
}

bash "$driver" verify "$values" > "$result/verify.log" 2>&1
status=$(graphql 'mutation { createRecipe(value: {name: "Overlap rehearsal seed"}) { id } }' \
  "$result/seed.json")
[[ $status == 200 ]]
seed_id=$(jq -er '.data.createRecipe.id | select(type == "string" and length > 0)' "$result/seed.json")
kube get pods -l app.kubernetes.io/name=recipes -o json > "$result/recipes-before.json"
recipe_pod=$(jq -er '.items | select(length == 1) | .[0].metadata.name' "$result/recipes-before.json")
recipe_uid=$(jq -er '.items[0].metadata.uid' "$result/recipes-before.json")
kube exec "$recipe_pod" -c recipes -- busybox wget -q -O- http://127.0.0.1:5000/recipes \
  > "$result/before.json"
jq -e --arg id "$seed_id" 'any(.[]; .id == $id)' "$result/before.json" > /dev/null

kube get pods -l app.kubernetes.io/name=search -o json > "$result/search-before.json"
search_pod=$(jq -er '.items | select(length == 1) | .[0].metadata.name' "$result/search-before.json")
search_uid=$(jq -er '.items[0].metadata.uid' "$result/search-before.json")
node_id=$(docker inspect --format '{{.Id}}' "$node")
search_container=$(docker exec "$node" crictl ps --name search -o json \
  | jq -er --arg uid "$search_uid" '
    [.containers[] | select(.metadata.name == "search" and .state == "CONTAINER_RUNNING"
      and .labels["io.kubernetes.pod.uid"] == $uid)] |
    select(length == 1) | .[0].id')
search_pid=$(docker exec "$node" crictl inspect "$search_container" \
  | jq -er '.info.pid | select(type == "number" and . > 1 and floor == .)')
bash "$driver" --release-sources-from-git backup-run "$values" "$release" "$result/snapshot" \
  > "$result/backup.log" 2>&1 &
backup_pid=$!
deadline=$((SECONDS + 120))
while ((SECONDS < deadline)); do
  kill -0 "$backup_pid" 2> /dev/null || {
    echo 'Backup ended before the GraphQL barrier was submitted' >&2
    exit 1
  }
  kube get deployment graphql -o json > "$result/graphql-barrier.json"
  if jq -e 'any(.spec.template.spec.containers[]; .name == "graphql" and
      any(.env[]?; .name == "MODE" and .value == "backup"))' \
    "$result/graphql-barrier.json" > /dev/null; then
    break
  fi
  sleep 1
done
((SECONDS < deadline)) || {
  echo 'GraphQL barrier was not submitted' >&2
  exit 1
}
pause_search

deadline=$((SECONDS + 80))
while ((SECONDS < deadline)); do
  kill -0 "$backup_pid" 2> /dev/null || {
    echo 'Backup ended before the controlled overlap was observed' >&2
    exit 1
  }
  kube get pods -o json > "$result/overlap-pods.json"
  if jq -e --arg uid "$search_uid" --arg recipe_uid "$recipe_uid" '
      any(.items[]; .metadata.uid == $uid and .metadata.deletionTimestamp != null
        and any(.status.containerStatuses[]?; .name == "search" and .state.running != null))
      and any(.items[]; .metadata.labels["app.kubernetes.io/name"] == "recipes"
        and .metadata.uid != $recipe_uid and .metadata.deletionTimestamp == null
        and any(.spec.containers[]; .name == "recipes" and
          any(.env[]?; .name == "MODE" and .value == "backup"))
        and any(.status.conditions[]?; .type == "Ready" and .status == "True"))
    ' "$result/overlap-pods.json" > /dev/null; then
    break
  fi
  sleep 1
done
((SECONDS < deadline)) || {
  echo 'Controlled overlap did not converge' >&2
  exit 1
}
recipe_pod=$(jq -er --arg uid "$recipe_uid" '
  [.items[] | select(.metadata.labels["app.kubernetes.io/name"] == "recipes"
    and .metadata.uid != $uid and .metadata.deletionTimestamp == null
    and any(.status.conditions[]?; .type == "Ready" and .status == "True"))]
  | select(length == 1) | .[0].metadata.name' "$result/overlap-pods.json")
setsid bash "$driver" kubectl "$values" port-forward "pod/$recipe_pod" :5000 \
  > "$result/port-forward.log" 2>&1 &
forward_pid=$!
deadline=$((SECONDS + 15))
port=''
while ((SECONDS < deadline)); do
  port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9][0-9]*\) -> 5000$/\1/p' \
    "$result/port-forward.log")
  [[ -n $port ]] && break
  kill -0 "$forward_pid" 2> /dev/null || exit 1
  sleep 1
done
[[ $port =~ ^[0-9]+$ ]]
recipe_url="http://127.0.0.1:$port/recipes"
curl --silent --show-error --fail --max-time 10 "$recipe_url" > "$result/during-before.json"
status=$(graphql 'mutation { createRecipe(value: {name: "Overlap GraphQL write"}) { id } }' \
  "$result/graphql-denied.json")
require_maintenance "$status" "$result/graphql-denied.json"
status=$(curl --silent --show-error --max-time 10 --header 'Content-Type: application/json' \
  --data '{"name":"Overlap direct write"}' --output "$result/rest-denied.json" \
  --write-out '%{http_code}' "$recipe_url")
require_maintenance "$status" "$result/rest-denied.json"
curl --silent --show-error --fail --max-time 10 "$recipe_url" > "$result/during-after.json"
jq -S 'sort_by(.id)' "$result/before.json" > "$result/before-sorted.json"
jq -S 'sort_by(.id)' "$result/during-before.json" > "$result/during-before-sorted.json"
jq -S 'sort_by(.id)' "$result/during-after.json" > "$result/during-after-sorted.json"
cmp "$result/before-sorted.json" "$result/during-before-sorted.json"
cmp "$result/before-sorted.json" "$result/during-after-sorted.json"
kube get pod "$search_pod" -o json > "$result/search-after-probes.json"
jq -e --arg uid "$search_uid" '.metadata.uid == $uid and .metadata.deletionTimestamp != null
  and any(.status.containerStatuses[]?; .name == "search" and .state.running != null)' \
  "$result/search-after-probes.json" > /dev/null
docker exec "$node" grep -Eq '^State:[[:space:]]+T' "/proc/$search_pid/status"
kube get job backup-cleanup --ignore-not-found -o json > "$result/cleanup-during.json"
kube get pods -l job-name=backup-cleanup -o json > "$result/cleanup-pods-during.json"
cleanup_not_started "$result/cleanup-during.json" "$result/cleanup-pods-during.json"
[[ ! -e $result/snapshot/manifest.json ]]
kube --namespace kube-system get lease recipe-db-deploy -o json > "$result/lease-during.json"
jq -e '.metadata.annotations["recipe-db/phase"] == "backend-transition"' \
  "$result/lease-during.json" > /dev/null
resume_search
search_stopped=false
kill "$watchdog_pid" 2> /dev/null || true
wait "$watchdog_pid" 2> /dev/null || true
watchdog_pid=''
stop_forward
wait "$backup_pid"
backup_pid=''
[[ -s $result/snapshot/manifest.json ]]
[[ ! -e $result/snapshot/backup-state.json ]]
kube --namespace kube-system get lease recipe-db-deploy --ignore-not-found -o json \
  > "$result/lease-after.json"
[[ ! -s $result/lease-after.json ]]
status=$(graphql 'query { maintenance }' "$result/graphql-after.json")
[[ $status == 200 ]]
jq -e '.data.maintenance == false and (.errors // [] | length) == 0' \
  "$result/graphql-after.json" > /dev/null
kube get pods -l app.kubernetes.io/name=recipes -o json > "$result/recipes-after.json"
recipe_pod=$(jq -er '.items | select(length == 1) | .[0].metadata.name' "$result/recipes-after.json")
kube exec "$recipe_pod" -c recipes -- busybox wget -q -O- http://127.0.0.1:5000/recipes \
  | jq -S 'sort_by(.id)' > "$result/after-sorted.json"
cmp "$result/before-sorted.json" "$result/after-sorted.json"
echo 'Controlled overlap rejected both writes and preserved recipe data; backup and recovery succeeded.'
