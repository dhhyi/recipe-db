#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "$0")/.."

mise_bin=$(command -v mise)
if [[ ! -f BUILD.bazel ]]; then
  "$mise_bin" run --raw generate-bazel-build >&2
fi
tool_paths=$("$mise_bin" env --paths)
PATH="${tool_paths//$'\n'/:}:$(dirname -- "$mise_bin"):/usr/local/bin:/usr/bin:/bin"
export PATH

action_seen=false
for argument in "$@"; do
  if [[ "$argument" == build || "$argument" == test ]]; then
    action_seen=true
  elif [[ "$action_seen" == true ]] && [[ "$argument" == //:auth_lifecycle_validation || "$argument" == :auth_lifecycle_validation || "$argument" == @//:auth_lifecycle_validation || "$argument" == //:auth_lifecycle_validation.ok || "$argument" == :auth_lifecycle_validation.ok || "$argument" == @//:auth_lifecycle_validation.ok ]]; then
    mkdir -p .generated/integration-identities
    exec {auth_lock}> .generated/integration-identities/auth-lifecycle.lock
    flock -x "$auth_lock"
    bash .scripts/prepare-auth-lifecycle-identity.sh .generated/integration-identities/auth-lifecycle.json
    break
  fi
done

run_bazel() {
  if [[ -n ${auth_lock:-} ]]; then
    "$mise_bin" exec -- bazelisk "$@" {auth_lock}>&-
  else
    exec "$mise_bin" exec -- bazelisk "$@"
  fi
}

if [[ ${1:-} == build && -n ${BAZEL_DIAGNOSTICS_DIR:-} ]]; then
  shift
  diagnostics_dir=$BAZEL_DIAGNOSTICS_DIR
  mkdir -p "$diagnostics_dir"
  explain_log=$(mktemp "$diagnostics_dir/$(date +%F-%H%M%S)-bazel-explain.XXXXXX.log")
  run_bazel build \
    --verbose_explanations --explain="$explain_log" "$@"
  exit
fi

if [[ ${1:-} == test ]]; then
  test_args=()
  if [[ -n ${TEST_AUTH_INGRESS+x} ]]; then
    test_args+=("--test_env=TEST_AUTH_INGRESS=$TEST_AUTH_INGRESS")
  fi
  shift
  run_bazel test \
    --test_env=PATH \
    --action_env=PATH \
    "${test_args[@]}" "$@"
  exit
fi

run_bazel "$@"
