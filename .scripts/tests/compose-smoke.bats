#!/usr/bin/env bats

load test_helper

setup() {
  bats_require_minimum_version 1.5.0
  setup_fixture run-compose-smoke-test.sh
  setup_mock_bin
  mkdir -p e2e-test/.secrets smoke-test/target
  printf '%s\n' '{"owner":"fixture-owner"}' > e2e-test/.secrets/auth-tokens.json
  cat > bin/docker << 'EOF'
#!/usr/bin/env bash
set -eu
if [[ "$*" == "compose --profile development config --format json" ]]; then
  printf '%s\n' '{"services":{"traefik":{"ports":[{"target":3000,"published":"3000"}]},"smoke-test":{"image":"smoke-image"}}}'
elif [[ "$*" == "image inspect smoke-image" ]]; then
  exit 0
elif [[ "$1" == rm ]]; then
  echo removed >> "$MOCK_LOG"
elif [[ "$1 $2 $3 $4" == "compose --profile development run" ]]; then
  command=
  for arg in "$@"; do
    case "$arg" in seed|read-only|read-write|unseed) command=$arg ;; esac
  done
  printf '%s token=%s args=%s\n' "$command" "${SMOKE_OWNER_TOKEN+present}" "$*" >> "$MOCK_LOG"
  if [[ $command == read-only ]]; then
    [[ ! ${SMOKE_OWNER_TOKEN+x} ]]
  else
    [[ ${SMOKE_OWNER_TOKEN:-} == fixture-owner ]]
  fi
  if [[ $command == seed ]]; then
    printf '%s\n' fixture > smoke-test/target/compose-smoke/fixtures.json
  fi
  [[ ${FAIL_COMMAND:-} != "$command" ]]
else
  exit 99
fi
EOF
  chmod +x bin/docker
}

@test "Compose smoke uses separate token-free reads and cleans up only after success" {
  export SMOKE_OWNER_TOKEN=untrusted-parent-token
  run bash .scripts/run-compose-smoke-test.sh --development
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$MOCK_LOG")" -eq 5 ]
  [ "$(cut -d' ' -f1 "$MOCK_LOG" | paste -sd ' ' -)" = "seed read-only read-write unseed removed" ]
  grep -E '^seed token=present .* -e SMOKE_OWNER_TOKEN .* seed --manifest /manifest/fixtures.json$' "$MOCK_LOG"
  grep -E '^read-only token= .* read-only --manifest /manifest/fixtures.json$' "$MOCK_LOG"
  grep -E '^read-write token=present .* read-write --manifest /manifest/write.json$' "$MOCK_LOG"
  grep -E '^unseed token=present .* unseed --manifest /manifest/fixtures.json$' "$MOCK_LOG"
  run ! grep -F 'fixture-owner' "$MOCK_LOG"
  [ ! -e smoke-test/target/compose-smoke/fixtures.json ]
}

@test "Compose smoke preserves partial seed state without cleanup" {
  run env FAIL_COMMAND=seed bash .scripts/run-compose-smoke-test.sh --development
  [ "$status" -ne 0 ]
  [ -f smoke-test/target/compose-smoke/fixtures.json ]
  [ "$(wc -l < "$MOCK_LOG")" -eq 1 ]
}

@test "Compose smoke retains failed run and manifest without automatic unseed" {
  run env FAIL_COMMAND=read-write bash .scripts/run-compose-smoke-test.sh --development
  [ "$status" -ne 0 ]
  [ -f smoke-test/target/compose-smoke/fixtures.json ]
  run ! grep -E '^(unseed|removed)' "$MOCK_LOG"
  run bash .scripts/run-compose-smoke-test.sh --development
  [ "$status" -ne 0 ]
  [[ "$output" == *"Smoke manifests already exist"* ]]
}

@test "Compose smoke requires explicit development acknowledgement" {
  run bash .scripts/run-compose-smoke-test.sh
  [ "$status" -eq 2 ]
  [ ! -s "$MOCK_LOG" ]
}
