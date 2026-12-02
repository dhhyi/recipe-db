#!/usr/bin/env bats

load test_helper

setup() {
  setup_fixture bazel.sh
  setup_mock_bin
  touch BUILD.bazel
  export BAZEL_DIAGNOSTICS_DIR="$BATS_TEST_TMPDIR/diagnostics with spaces"
  cat > bin/mise << 'EOF'
#!/bin/bash
set -euo pipefail
case "$*" in
  'run --raw generate-bazel-build')
    printf '%s\n' generate >> "$MOCK_LOG"
    printf '%s\n' 'Generating Bazel rules'
    printf '%s\n' 'Generation diagnostic' >&2
    if [[ ${GENERATION_STATUS:-0} != 0 ]]; then
      exit "$GENERATION_STATUS"
    fi
    touch BUILD.bazel
    ;;
  'env --paths')
    if [[ ${FAIL_PATHS:-false} == true ]]; then
      echo "Cannot resolve tool paths" >&2
      exit 19
    fi
    printf '%s\n' /tools/first/bin /tools/second/bin
    ;;
  'exec -- bazelisk '*)
    printf '%s\n' bazel >> "$MOCK_LOG"
    if [[ ${CHECK_AUTH_LOCK:-false} == true ]]; then
      if flock -n .generated/integration-identities/auth-lifecycle.lock -c true; then
        echo "Lifecycle lock was not held during Bazel" >&2
        exit 23
      fi
    fi
    printf '%s\n' "$PATH" "$@"
    for arg in "$@"; do
      if [[ "$arg" == --explain=* ]]; then
        printf '%s\n' 'Executing action: input file changed' > "${arg#--explain=}"
      fi
    done
    exit "${BAZEL_STATUS:-0}"
    ;;
  *) exit 99 ;;
esac
EOF
  chmod +x bin/mise
}

@test "Bazel tests pass an explicit stable PATH and opt-in environments" {
  run env TEST_AUTH_INGRESS=true PATH="$FIXTURE_ROOT/bin:/usr/bin:/bin" \
    /bin/bash .scripts/bazel.sh test --test_output=errors //:test_scripts_suite_traefik-ingress
  [ "$status" -eq 0 ]
  [[ "$output" == *"--test_env=PATH"* ]]
  [[ "$output" == *"--action_env=PATH"* ]]
  [[ "$output" == *"TEST_AUTH_INGRESS=true"* ]]
  [[ "$output" == *"--test_output=errors"* ]]
  [[ "$output" == *"//:test_scripts_suite_traefik-ingress"* ]]
}

@test "Bazel uses the same canonical PATH in direct and hook environments" {
  run env PATH="$FIXTURE_ROOT/bin:/usr/bin:/bin" /bin/bash .scripts/bazel.sh build --action_env=PATH //:shellcheck
  [ "$status" -eq 0 ]
  direct_path=${lines[0]}
  [ "$direct_path" = "/tools/first/bin:/tools/second/bin:$FIXTURE_ROOT/bin:/usr/local/bin:/usr/bin:/bin" ]

  run env PATH="/usr/lib/git-core:$FIXTURE_ROOT/bin:/vscode/bin:/usr/bin:/bin" /bin/bash .scripts/bazel.sh build --action_env=PATH //:shellcheck
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "$direct_path" ]
}

@test "Bazel builds without diagnostics pass through without explanation output or logs" {
  run env -u BAZEL_DIAGNOSTICS_DIR /bin/bash .scripts/bazel.sh build --action_env=PATH "//:target with spaces"
  [ "$status" -eq 0 ]
  [ "${lines[4]}" = build ]
  [ "${lines[5]}" = --action_env=PATH ]
  [ "${lines[6]}" = "//:target with spaces" ]
  [ "${#lines[@]}" -eq 7 ]
  [ ! -d "$BAZEL_DIAGNOSTICS_DIR" ]
}

@test "Bazel builds with empty diagnostics preserve failures without explanation output or logs" {
  run env BAZEL_DIAGNOSTICS_DIR= BAZEL_STATUS=27 /bin/bash .scripts/bazel.sh build //:all
  [ "$status" -eq 27 ]
  [ "${lines[4]}" = build ]
  [ "${lines[5]}" = //:all ]
  [ "${#lines[@]}" -eq 6 ]
  [ ! -d "$BAZEL_DIAGNOSTICS_DIR" ]
}

@test "missing BUILD.bazel is generated before Bazel without contaminating stdout" {
  rm BUILD.bazel

  run --separate-stderr bash .scripts/bazel.sh query 'attr(name, "_check$", //:all)'

  [ "$status" -eq 0 ]
  [ -f BUILD.bazel ]
  [ "$(cat "$MOCK_LOG")" = $'generate\nbazel' ]
  [[ "$output" != *"Generating Bazel rules"* ]]
  [[ "$output" == *$'\nquery\nattr(name, "_check$", //:all)' ]]
  [[ "$stderr" == *"Generating Bazel rules"* ]]
  [[ "$stderr" == *"Generation diagnostic"* ]]
}

@test "failed BUILD.bazel generation stops before Bazel" {
  rm BUILD.bazel

  run env GENERATION_STATUS=23 bash .scripts/bazel.sh query //:all

  [ "$status" -eq 23 ]
  [ ! -e BUILD.bazel ]
  [ "$(cat "$MOCK_LOG")" = generate ]
  [[ "$output" == *"Generating Bazel rules"* ]]
  [[ "$output" != *bazelisk* ]]
}

@test "existing BUILD.bazel is reused without regeneration" {
  printf '%s\n' existing > BUILD.bazel

  run bash .scripts/bazel.sh query //:all

  [ "$status" -eq 0 ]
  [ "$(cat BUILD.bazel)" = existing ]
  [ "$(cat "$MOCK_LOG")" = bazel ]
}

@test "Bazel builds with diagnostics retain unique explanation logs without printing them" {
  for attempt in 1 2; do
    run /bin/bash .scripts/bazel.sh build --action_env=PATH "//:target with spaces"
    [ "$status" -eq 0 ]
    [ "${lines[4]}" = build ]
    [ "${lines[5]}" = --verbose_explanations ]
    [[ "${lines[6]}" == "--explain=$BAZEL_DIAGNOSTICS_DIR/"* ]]
    [ "${lines[7]}" = --action_env=PATH ]
    [ "${lines[8]}" = "//:target with spaces" ]
    [ "${#lines[@]}" -eq 9 ]
    [[ "$output" != *'Executing action: input file changed'* ]]
    logs=("$BAZEL_DIAGNOSTICS_DIR/"*.log)
    [ "${#logs[@]}" -eq "$attempt" ]
    grep -Fx 'Executing action: input file changed' "${logs[@]}"
  done
}

@test "Bazel retains explanations after failed builds and preserves the failure status" {
  run env BAZEL_STATUS=27 /bin/bash .scripts/bazel.sh build //:all
  [ "$status" -eq 27 ]
  [[ "$output" != *'Executing action: input file changed'* ]]
  logs=("$BAZEL_DIAGNOSTICS_DIR/"*.log)
  [ "${#logs[@]}" -eq 1 ]
  grep -Fx 'Executing action: input file changed' "${logs[0]}"
}

@test "Bazel preserves startup options, argument boundaries and tool precedence" {
  run /bin/bash .scripts/bazel.sh --output_base="/tmp/cache with spaces" query 'attr(name, "_check$", //:all)'
  [ "$status" -eq 0 ]
  [ "${lines[1]}" = exec ]
  [ "${lines[2]}" = -- ]
  [ "${lines[3]}" = bazelisk ]
  [ "${lines[4]}" = "--output_base=/tmp/cache with spaces" ]
  [ "${lines[5]}" = query ]
  [ "${lines[6]}" = 'attr(name, "_check$", //:all)' ]
  [ ! -d "$BAZEL_DIAGNOSTICS_DIR" ]
}

@test "Bazel does not run when Mise cannot resolve the tool PATH" {
  run env FAIL_PATHS=true /bin/bash .scripts/bazel.sh build //:all
  [ "$status" -eq 19 ]
  [ "$output" = "Cannot resolve tool paths" ]
}

@test "authentication lifecycle targets refresh and lock image identity before consulting Bazel" {
  cat > .scripts/prepare-auth-lifecycle-identity.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "identity $1" >> "$MOCK_LOG"
exit "${IDENTITY_STATUS:-0}"
EOF
  run env CHECK_AUTH_LOCK=true /bin/bash .scripts/bazel.sh --batch build --action_env=PATH //:auth_lifecycle_validation
  [ "$status" -eq 0 ]
  [ "$(cat "$MOCK_LOG")" = $'identity .generated/integration-identities/auth-lifecycle.json\nbazel' ]

  : > "$MOCK_LOG"
  run env CHECK_AUTH_LOCK=true /bin/bash .scripts/bazel.sh build //:auth_lifecycle_validation.ok
  [ "$status" -eq 0 ]
  [ "$(cat "$MOCK_LOG")" = $'identity .generated/integration-identities/auth-lifecycle.json\nbazel' ]

  : > "$MOCK_LOG"
  run env CHECK_AUTH_LOCK=true /bin/bash .scripts/bazel.sh test //:test_scripts_suite_bazel //:auth_lifecycle_validation
  [ "$status" -eq 0 ]
  [ "$(cat "$MOCK_LOG")" = $'identity .generated/integration-identities/auth-lifecycle.json\nbazel' ]

  : > "$MOCK_LOG"
  run env IDENTITY_STATUS=23 /bin/bash .scripts/bazel.sh build :auth_lifecycle_validation
  [ "$status" -eq 23 ]
  [ "$(cat "$MOCK_LOG")" = 'identity .generated/integration-identities/auth-lifecycle.json' ]
}
