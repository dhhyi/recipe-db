#!/usr/bin/env bats

load test_helper

setup() {
  setup_fixture bazel.sh
  use_mise_tools
  export HOME=${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}
  export MISE_TRUSTED_CONFIG_PATHS="$FIXTURE_ROOT:$BATS_TEST_DIRNAME/../.."
  cp "$BATS_TEST_DIRNAME/../../.bazelrc" .
  cp "$BATS_TEST_DIRNAME/../../.bazelversion" .
  printf '%s\n' 'module(name = "output_fixture")' > MODULE.bazel
  cat > BUILD.bazel << 'EOF'
genrule(
    name = "success",
    outs = ["success.txt"],
    cmd = "echo success-stdout; echo success-stderr >&2; echo done > $@",
)
genrule(
    name = "failure",
    outs = ["failure.txt"],
    cmd = "echo failure-stdout; echo failure-stderr >&2; exit 1",
)
genrule(
    name = "override",
    outs = ["override.txt"],
    cmd = "echo override-stdout; echo override-stderr >&2; echo done > $@",
)
EOF
}

@test "Bazel hides successful action output but shows failures and supports overriding the filter" {
  run bash .scripts/bazel.sh --batch --output_base="$BATS_TEST_TMPDIR/bazel" \
    build --disk_cache="$BATS_TEST_TMPDIR/cache" //:success
  [ "$status" -eq 0 ]
  [ -f bazel-bin/success.txt ]
  [[ "$output" != *"success-stdout"* ]]
  [[ "$output" != *"success-stderr"* ]]
  [[ "$output" == *"Build completed successfully"* ]]

  run bash .scripts/bazel.sh --batch --output_base="$BATS_TEST_TMPDIR/bazel" clean
  [ "$status" -eq 0 ]
  run bash .scripts/bazel.sh --batch --output_base="$BATS_TEST_TMPDIR/bazel" \
    build --disk_cache="$BATS_TEST_TMPDIR/cache" //:success
  [ "$status" -eq 0 ]
  [[ "$output" == *"disk cache hit"* ]]
  [[ "$output" != *"success-stdout"* ]]
  [[ "$output" != *"success-stderr"* ]]

  run bash .scripts/bazel.sh --batch --output_base="$BATS_TEST_TMPDIR/bazel" build //:failure
  [ "$status" -ne 0 ]
  [[ "$output" == *"failure-stdout"* ]]
  [[ "$output" == *"failure-stderr"* ]]

  run bash .scripts/bazel.sh --batch --output_base="$BATS_TEST_TMPDIR/bazel" \
    build --output_filter= //:override
  [ "$status" -eq 0 ]
  [[ "$output" == *"override-stdout"* ]]
  [[ "$output" == *"override-stderr"* ]]
}
