#!/usr/bin/env bats

load test_helper
load generate-bazel-build-setup

setup() {
  setup_bazel_build_fixture
}

@test "manual integration suites are excluded from wildcard Bazel builds" {
  bazel_bin=$(command -v bazel || command -v bazelisk)
  printf '%s\n' '8.5.0' > .bazelversion
  : > MODULE.bazel
  mkdir -p manual-suite
  cat > manual-suite/BUILD.bazel << 'EOF'
genrule(
    name = "integration_suite_missing_identity",
    srcs = ["missing-integration-identity.json"],
    outs = ["integration-suite.ok"],
    cmd = "touch $@",
    tags = ["manual", "no-sandbox", "no-remote"],
)
EOF

  run "$bazel_bin" --batch \
    --output_user_root="$BATS_TEST_TMPDIR/bazel-user-root" \
    --output_base="$BATS_TEST_TMPDIR/bazel-default-build" \
    build //manual-suite:all
  [ "$status" -eq 0 ]
}

@test "real Bazel suite actions reuse identity-matched results and retry failures" {
  bazel_bin=$(command -v bazel || command -v bazelisk)
  printf '%s\n' '8.5.0' > .bazelversion
  : > MODULE.bazel
  mkdir -p app app-other suite-test suite-other .generated/integration-identities
  printf '%s\n' 'name: graphql' '---' 'category: api' > graphql/.project.yaml
  cat > app/.project.yaml << 'EOF'
name: app
---
category: frontend
EOF
  cat > app-other/.project.yaml << 'EOF'
name: app-other
---
category: frontend
EOF
  cat > suite-test/.project.yaml << 'EOF'
name: suite-test
---
category: test
integration: echo suite
integrationDependencies:
  - app
  - graphql
EOF
  cat > suite-other/.project.yaml << 'EOF'
name: suite-other
---
category: test
integration: echo suite
integrationDependencies:
  - app-other
EOF
  printf '%s\n' '{"images":["sha256:one"]}' > .generated/integration-identities/suite-test.json
  printf '%s\n' '{"images":["sha256:other"]}' > .generated/integration-identities/suite-other.json
  cat > .scripts/run-integration-suite.sh << 'EOF'
#!/bin/sh
set -eu
printf '%s\n' "$1" >> "$INTEGRATION_INVOCATIONS"
if [ -f "$INTEGRATION_FAIL_MARKER" ]; then
  rm "$INTEGRATION_FAIL_MARKER"
  exit 37
fi
EOF

  run bash .scripts/generate-bazel-build.sh
  [ "$status" -eq 0 ]

  invocations="$BATS_TEST_TMPDIR/invocations"
  cache="$BATS_TEST_TMPDIR/disk-cache"
  fail_marker="$BATS_TEST_TMPDIR/fail-once"
  mkdir -p "$cache"
  export INTEGRATION_INVOCATIONS="$invocations"
  export INTEGRATION_FAIL_MARKER="$fail_marker"

  run_suite_build() {
    local base=$1 target=$2
    "$bazel_bin" --batch \
      --output_user_root="$BATS_TEST_TMPDIR/bazel-user-root" \
      --output_base="$BATS_TEST_TMPDIR/$base" \
      build --disk_cache="$cache" \
      --action_env="INTEGRATION_INVOCATIONS=$invocations" \
      --action_env="INTEGRATION_FAIL_MARKER=$fail_marker" \
      "$target"
  }

  run run_suite_build first //:integration_suite_suite-test
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$invocations")" -eq 1 ]

  run run_suite_build other //:integration_suite_suite-other
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$invocations")" -eq 2 ]

  run run_suite_build unchanged //:integration_suite_suite-test
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$invocations")" -eq 2 ]

  printf '%s\n' '{"images":["sha256:two"]}' > .generated/integration-identities/suite-test.json
  run run_suite_build changed //:integration_suite_suite-test
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$invocations")" -eq 3 ]

  run run_suite_build unrelated //:integration_suite_suite-other
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$invocations")" -eq 3 ]

  printf '%s\n' '# auth configuration changed' >> .scripts/create-auth-accounts.sh
  run run_suite_build auth-changed //:integration_suite_suite-test
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$invocations")" -eq 4 ]

  run run_suite_build auth-unrelated //:integration_suite_suite-other
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$invocations")" -eq 4 ]

  printf '%s\n' '# auth fixture changed' >> .scripts/create-auth-test-fixture.sh
  run run_suite_build auth-fixture-changed //:integration_suite_suite-test
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$invocations")" -eq 5 ]

  rm -rf "$cache/ac"
  run run_suite_build missing-cache-actions //:integration_suite_suite-test
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$invocations")" -eq 6 ]

  printf '%s\n' '{"images":["sha256:three"]}' > .generated/integration-identities/suite-test.json
  touch "$fail_marker"
  run run_suite_build failure //:integration_suite_suite-test
  [ "$status" -eq 1 ]
  [ "$(wc -l < "$invocations")" -eq 7 ]

  run run_suite_build retry //:integration_suite_suite-test
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$invocations")" -eq 8 ]
}

@test "authentication lifecycle validation caches image and fixture inputs" {
  bazel_bin=$(command -v bazel || command -v bazelisk)
  printf '%s\n' '8.5.0' > .bazelversion
  : > MODULE.bazel
  mkdir -p browse .generated/integration-identities .scripts/tests/fixtures/auth-lifecycle
  touch browse/.project.yaml .scripts/auth-lifecycle.bats .scripts/traefik-ingress-entrypoint.sh \
    .scripts/prepare-auth-lifecycle-identity.sh .scripts/templates/traefik-template.yml \
    .scripts/tests/fixtures/auth-lifecycle/compose.yaml
  printf '%s\n' '{"images":"first"}' > .generated/integration-identities/auth-lifecycle.json
  cat > .scripts/run-bazel-validation.sh << 'EOF'
#!/bin/sh
set -eu
test "$1" = test-auth-lifecycle
test "$AUTH_LIFECYCLE_IDENTITY" = .generated/integration-identities/auth-lifecycle.json
printf '%s\n' run >> "$AUTH_INVOCATIONS"
EOF
  run bash .scripts/generate-bazel-build.sh
  [ "$status" -eq 0 ]
  sed -n '/name = "auth_lifecycle_validation"/,/^)/p' BUILD.bazel > auth-rule
  grep -Fx '        ".generated/integration-identities/auth-lifecycle.json",' auth-rule
  grep -Fx '        ".scripts/tests/fixtures/auth-lifecycle/compose.yaml",' auth-rule
  grep -Fx '    tags = ["manual", "no-sandbox", "no-remote"],' auth-rule

  invocations="$BATS_TEST_TMPDIR/auth-invocations"
  cache="$BATS_TEST_TMPDIR/auth-cache"
  mkdir -p "$cache"
  run_auth_build() {
    "$bazel_bin" --batch \
      --output_user_root="$BATS_TEST_TMPDIR/bazel-user-root" \
      --output_base="$BATS_TEST_TMPDIR/$1" \
      build --disk_cache="$cache" --action_env="AUTH_INVOCATIONS=$invocations" \
      //:auth_lifecycle_validation
  }
  run run_auth_build auth-first
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$invocations")" -eq 1 ]
  run run_auth_build auth-unchanged
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$invocations")" -eq 1 ]
  printf '%s\n' '{"images":"second"}' > .generated/integration-identities/auth-lifecycle.json
  run run_auth_build auth-image-changed
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$invocations")" -eq 2 ]
  printf '%s\n' changed >> .scripts/tests/fixtures/auth-lifecycle/compose.yaml
  run run_auth_build auth-fixture-changed
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$invocations")" -eq 3 ]
}
