#!/usr/bin/env bats
load test_helper

setup() {
  setup_fixture tests/production-k3d-overlap-rehearsal.sh
  sed -n '/^require_maintenance() {/,/^}/p' .scripts/production-k3d-overlap-rehearsal.sh \
    > require-maintenance.sh
  # shellcheck source=/dev/null
  source ./require-maintenance.sh
}

@test "overlap requests require both HTTP 503 and the maintenance problem code" {
  printf '%s\n' '{"code":"maintenance-mode"}' > response.json
  run require_maintenance 503 response.json
  [ "$status" -eq 0 ]
  run require_maintenance 200 response.json
  [ "$status" -ne 0 ]
  printf '%s\n' '{"code":"other"}' > response.json
  run require_maintenance 503 response.json
  [ "$status" -ne 0 ]
}

@test "overlap accepts an unstarted suspended cleanup job but rejects cleanup activity" {
  sed -n '/^cleanup_not_started() {/,/^}/p' .scripts/production-k3d-overlap-rehearsal.sh \
    > cleanup-not-started.sh
  # shellcheck source=/dev/null
  source ./cleanup-not-started.sh
  printf '{"items":[]}\n' > pods.json
  : > job.json
  run cleanup_not_started job.json pods.json
  [ "$status" -eq 0 ]
  printf '%s\n' '{"metadata":{"name":"backup-cleanup","labels":{"app.kubernetes.io/part-of":"recipe-db"}},"spec":{"suspend":true},"status":{}}' > job.json
  run cleanup_not_started job.json pods.json
  [ "$status" -eq 0 ]
  jq '.status.startTime="2026-01-01T00:00:00Z"' job.json > started.json
  run cleanup_not_started started.json pods.json
  [ "$status" -ne 0 ]
  jq '.spec.suspend=false' job.json > started.json
  run cleanup_not_started started.json pods.json
  [ "$status" -ne 0 ]
  for field in active succeeded failed; do
    jq --arg field "$field" '.status[$field]=1' job.json > started.json
    run cleanup_not_started started.json pods.json
    [ "$status" -ne 0 ]
  done
  for condition in Complete Failed; do
    jq --arg condition "$condition" '.status.conditions=[{type:$condition,status:"True"}]' job.json > started.json
    run cleanup_not_started started.json pods.json
    [ "$status" -ne 0 ]
  done
  printf '{"items":[{}]}\n' > pods.json
  run cleanup_not_started job.json pods.json
  [ "$status" -ne 0 ]
}

@test "rehearsal refuses unsafe targets before creating results" {
  mkdir -p .scripts/tests .local
  cp .scripts/production-k3d-overlap-rehearsal.sh .scripts/tests/
  local script=.scripts/tests/production-k3d-overlap-rehearsal.sh
  local release=ghcr.io/dhhyi/recipe-db-releases@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  cat > values.yaml << 'YAML'
target: local
cluster: recipe-db-rehearsal-01234567-s
context: k3d-recipe-db-rehearsal-01234567-s
namespace: recipe-db
rehearsalId: 0123456789abcdef
httpPort: 24083
origin: http://127.0.0.1:24083
YAML
  sed 's/target: local/target: production/' values.yaml > unsafe.yaml
  run bash "$script" unsafe.yaml "$release" config "$PWD/.local/result"
  [ "$status" -ne 0 ]
  [ ! -e .local/result ]
  sed 's@http://127.0.0.1:24083@https://example.com@' values.yaml > unsafe.yaml
  run bash "$script" unsafe.yaml "$release" config "$PWD/.local/result"
  [ "$status" -ne 0 ]
  [ ! -e .local/result ]
  sed 's@http://127.0.0.1:24083@http://127.0.0.1:24084@' values.yaml > unsafe.yaml
  run bash "$script" unsafe.yaml "$release" config "$PWD/.local/result"
  [ "$status" -ne 0 ]
  [ ! -e .local/result ]
  run bash "$script" values.yaml invalid config "$PWD/.local/result"
  [ "$status" -ne 0 ]
  [ ! -e .local/result ]
  run bash "$script" values.yaml "$release" config "$PWD/outside"
  [ "$status" -ne 0 ]
  [ ! -e outside ]
}

@test "a stop command that reports failure still resumes the search process" {
  mkdir bin
  cat > bin/sleep << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" > "$SLEEP_PID_FILE"
exec /usr/bin/sleep "$@"
SH
  chmod +x bin/sleep
  export PATH="$PWD/bin:$PATH" SLEEP_PID_FILE="$PWD/timer-pid"
  sed -n '/^stop_forward() {/,/^}/p; /^cleanup() {/,/^}/p; /^pause_search() {/,/^}/p' \
    .scripts/production-k3d-overlap-rehearsal.sh > pause-functions.sh
  cat > exercise-pause.sh << 'SH'
set -Eeuo pipefail
result=$PWD
node=node
search_pid=42
search_stopped=false
watchdog_pid=''
forward_pid=''
backup_pid=''
search_process_matches() { :; }
resume_search() { echo resumed > resumed; }
docker() {
  while [[ ! -s $SLEEP_PID_FILE ]]; do /usr/bin/sleep 0.01; done
  echo delivered > stopped
  return 1
}
source ./pause-functions.sh
trap cleanup EXIT
pause_search
SH
  run bash exercise-pause.sh
  [ "$status" -ne 0 ]
  [ -f stopped ]
  [ -f resumed ]
  run kill -0 "$(cat timer-pid)"
  [ "$status" -ne 0 ]
}

@test "forward cleanup terminates the wrapper and its forwarding descendant" {
  sed -n '/^stop_forward() {/,/^}/p; /^cleanup() {/,/^}/p' \
    .scripts/production-k3d-overlap-rehearsal.sh > forward-functions.sh
  cat > wrapper.sh << 'SH'
#!/usr/bin/env bash
sleep 300 &
child=$!
echo "$child" > child-pid
trap 'wait "$child" || true; exit 0' TERM
wait "$child"
SH
  cat > exercise-forward.sh << 'SH'
set -Eeuo pipefail
search_stopped=false
watchdog_pid=''
backup_pid=''
source ./forward-functions.sh
setsid bash wrapper.sh &
forward_pid=$!
while [[ ! -s child-pid ]]; do sleep 0.01; done
child=$(cat child-pid)
if [[ $1 == cleanup ]]; then
  trap cleanup EXIT
else
  stop_forward
fi
SH
  run bash exercise-forward.sh stop
  [ "$status" -eq 0 ]
  run kill -0 "$(cat child-pid)"
  [ "$status" -ne 0 ]
  rm child-pid
  run bash exercise-forward.sh cleanup
  [ "$status" -eq 0 ]
  run kill -0 "$(cat child-pid)"
  [ "$status" -ne 0 ]
}
