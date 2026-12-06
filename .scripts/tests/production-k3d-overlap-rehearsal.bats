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

@test "a stop command that reports failure still resumes the search process" {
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
docker() { echo delivered > stopped; return 1; }
source ./pause-functions.sh
trap cleanup EXIT
pause_search
SH
  run bash exercise-pause.sh
  [ "$status" -ne 0 ]
  [ -f stopped ]
  [ -f resumed ]
}
