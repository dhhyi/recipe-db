#!/usr/bin/env bats

load test_helper

setup() {
  unset RECIPE_DB_SKIP_PRECOMMIT
  setup_fixture precommit.sh
  mkdir -p .scripts/lib
  cp "$BATS_TEST_DIRNAME/../lib/project-documentation.sh" .scripts/lib/
  setup_mock_bin
  install_mock precommit-mise.sh mise
  install_mock precommit-pnpm.sh pnpm
  git init -q
  mkdir example
  printf '%s\n' 'name: example' '---' 'format:' '  - check: echo checked' '    apply: echo formatted' '    files: ["**/*.txt"]' 'check: echo checked' 'test: echo tested' > example/.project.yaml
}

@test "precommit explicitly skips all checks in cloud-agent checkpoint mode" {
  touch example/main.txt
  git add example/main.txt

  run env RECIPE_DB_SKIP_PRECOMMIT=1 BAZEL_STATUS=27 bash .scripts/precommit.sh

  [ "$status" -eq 0 ]
  [ "$output" = 'Skipping pre-commit checks: cloud-agent checkpoint mode.' ]
  [ ! -s "$MOCK_LOG" ]
  [ "$(git diff --cached --name-only)" = example/main.txt ]
}

@test "precommit does not skip checks for other checkpoint flag values" {
  touch root.txt
  git add root.txt

  for value in '' 0 true; do
    run env RECIPE_DB_SKIP_PRECOMMIT="$value" BAZEL_STATUS=27 bash .scripts/precommit.sh

    [ "$status" -eq 27 ]
  done
}

@test "precommit skips checks when nothing is staged" {
  run bash .scripts/precommit.sh

  [ "$status" -eq 0 ]
  [ ! -s "$MOCK_LOG" ]
}

@test "precommit builds ShellCheck without script tests for root file changes" {
  touch root.txt
  git add root.txt

  run bash .scripts/precommit.sh

  [ "$status" -eq 0 ]
  cat > expected-calls << 'EOF'
pnpm exec prettier --log-level warn --write .
mise run --raw generate-bazel-build
mise run --raw bazel build --action_env=PATH --jobs=1 //:shellcheck
EOF
  cmp expected-calls "$MOCK_LOG"
}

@test "project documentation alone does not select project checks" {
  mkdir -p example/docs browse graphql
  cp example/.project.yaml browse/.project.yaml
  cp example/.project.yaml graphql/.project.yaml
  sed -i '1a graphqlSchema: schema' graphql/.project.yaml
  touch example/README.md example/AGENTS.md example/docs/guide.md \
    browse/CACHE.md graphql/AUTHORIZATION.md
  git add example/README.md example/AGENTS.md example/docs/guide.md \
    browse/CACHE.md graphql/AUTHORIZATION.md

  run bash .scripts/precommit.sh

  [ "$status" -eq 0 ]
  run -1 grep -E 'create-intranet|merge-graphql-schemas|//:(example|browse|graphql)_' "$MOCK_LOG"
  grep -F 'pnpm exec prettier' "$MOCK_LOG"
  grep -F '//:shellcheck' "$MOCK_LOG"
}

@test "mixed project changes and Markdown data select their project checks" {
  mkdir demo-data documentation
  cp example/.project.yaml demo-data/.project.yaml
  cp example/.project.yaml documentation/.project.yaml
  touch example/README.md example/main.txt demo-data/recipe1.method.md documentation/README.md
  git add example/README.md example/main.txt demo-data/recipe1.method.md documentation/README.md

  run bash .scripts/precommit.sh

  [ "$status" -eq 0 ]
  for project in example demo-data documentation; do
    grep -F "//:${project}_format_check" "$MOCK_LOG"
    grep -F "//:${project}_check" "$MOCK_LOG"
  done
}

@test "renaming a project input to documentation still checks its deletion" {
  printf '%s\n' 'project input' > example/main.txt
  git add example/main.txt
  git -c user.name=Test -c user.email=test@example.com commit -qm fixture
  git mv example/main.txt example/README.md

  run bash .scripts/precommit.sh

  [ "$status" -eq 0 ]
  grep -F '//:example_check' "$MOCK_LOG"
}

@test "precommit stops before Bazel when rule generation fails" {
  touch root.txt
  git add root.txt

  run env GENERATION_STATUS=23 bash .scripts/precommit.sh

  [ "$status" -eq 23 ]
  [ "$(tail -n 1 "$MOCK_LOG")" = "mise run --raw generate-bazel-build" ]
  [ "$(grep -c 'mise run --raw bazel' "$MOCK_LOG")" -eq 0 ]
}

@test "root-only Playwright profile changes check discovered consumers after canonical formatting" {
  mkdir browser-test e2e-test unrelated-test
  for project in browser-test e2e-test unrelated-test; do
    cp example/.project.yaml "$project/.project.yaml"
  done
  touch browser-test/playwright.config.js e2e-test/playwright.config.js playwright-profiles.js
  git add playwright-profiles.js

  run bash .scripts/precommit.sh

  [ "$status" -eq 0 ]
  grep -E '^pnpm |generate-bazel-build|bazel build.*_check' "$MOCK_LOG" > calls
  cat > expected-calls << 'EOF'
pnpm exec prettier --log-level warn --write .
mise run --raw generate-bazel-build
mise run --raw bazel build --action_env=PATH --jobs=1 //:browser-test_format_check
mise run --raw bazel build --action_env=PATH --jobs=1 //:e2e-test_format_check
mise run --raw bazel build --action_env=PATH --jobs=1 //:browser-test_check //:e2e-test_check
EOF
  cmp expected-calls calls
}

@test "precommit stops before retrying Bazel when post-format generation fails" {
  touch example/main.txt
  git add example/main.txt

  run env UNFORMATTED=true GENERATION_FAIL_ON=2 GENERATION_STATUS=23 bash .scripts/precommit.sh

  [ "$status" -eq 23 ]
  grep -E 'generate-bazel-build|bazel build.*format_check|in-devcontainer.*format$' "$MOCK_LOG" > format-calls
  cat > expected-calls << 'EOF'
mise run --raw generate-bazel-build
mise run --raw bazel build --action_env=PATH --jobs=1 //:example_format_check
mise run --raw in-devcontainer example format
mise run --raw generate-bazel-build
EOF
  cmp expected-calls format-calls
}

@test "precommit checks formatted projects without applying before project checks" {
  touch example/main.txt
  mkdir other
  cp example/.project.yaml other/.project.yaml
  touch other/main.txt
  git add example/main.txt other/main.txt

  run bash .scripts/precommit.sh

  [ "$status" -eq 0 ]
  grep 'bazel build' "$MOCK_LOG" > bazel-calls
  cat > expected-calls << 'EOF'
mise run --raw bazel build --action_env=PATH --jobs=1 //:example_format_check
mise run --raw bazel build --action_env=PATH --jobs=1 //:other_format_check
mise run --raw bazel build --action_env=PATH --jobs=1 //:example_check //:other_check
mise run --raw bazel build --action_env=PATH --jobs=1 //:shellcheck
EOF
  cmp expected-calls bazel-calls
  run -1 grep -F 'example_test' "$MOCK_LOG"
  run -1 grep -F 'in-devcontainer' "$MOCK_LOG"
}

@test "precommit propagates failures of its Bazel checks" {
  touch root.txt
  git add root.txt

  run env BAZEL_STATUS=27 bash .scripts/precommit.sh

  [ "$status" -eq 27 ]
}

@test "precommit applies only unformatted projects and rechecks their formatted state" {
  touch example/main.txt
  git add example/main.txt

  run env UNFORMATTED=true bash .scripts/precommit.sh

  [ "$status" -eq 0 ]
  grep -E 'generate-bazel-build|bazel build.*format_check|in-devcontainer.*format$' "$MOCK_LOG" > format-calls
  cat > expected-calls << 'EOF'
mise run --raw generate-bazel-build
mise run --raw bazel build --action_env=PATH --jobs=1 //:example_format_check
mise run --raw in-devcontainer example format
mise run --raw generate-bazel-build
mise run --raw bazel build --action_env=PATH --jobs=1 //:example_format_check
EOF
  cmp expected-calls format-calls
  : > "$MOCK_LOG"

  run env UNFORMATTED=true bash .scripts/precommit.sh

  [ "$status" -eq 0 ]
  run -1 grep -F 'in-devcontainer' "$MOCK_LOG"
}

@test "precommit does not apply after formatter or Bazel errors" {
  touch example/main.txt
  git add example/main.txt

  run env BAZEL_STATUS=27 bash .scripts/precommit.sh

  [ "$status" -eq 27 ]
  run -1 grep -F 'in-devcontainer' "$MOCK_LOG"
}

@test "precommit propagates apply failures and does not recheck" {
  touch example/main.txt
  git add example/main.txt

  run env UNFORMATTED=true APPLY_STATUS=19 bash .scripts/precommit.sh

  [ "$status" -eq 19 ]
  [ "$(grep -c 'bazel build.*format_check' "$MOCK_LOG")" -eq 1 ]
}
