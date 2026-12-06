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

@test "rehearsal refuses unsafe targets before creating results" {
  mkdir -p .scripts/tests .local
  cp .scripts/production-k3d-overlap-rehearsal.sh .scripts/tests/
  local script=.scripts/tests/production-k3d-overlap-rehearsal.sh
  local release=ghcr.io/dhhyi/recipe-db-releases@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  printf '%s\n' 'target: production' 'cluster: not-a-rehearsal' > values.yaml
  run bash "$script" values.yaml "$release" config "$PWD/.local/result"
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
  sed -n '/^cleanup() {/,/^}/p; /^pause_search() {/,/^}/p' \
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
