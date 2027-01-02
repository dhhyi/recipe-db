#!/usr/bin/env bats

load test_helper
load generate-bazel-build-setup

setup() {
  setup_bazel_build_fixture
}

@test "script test rules contain only suite inputs and group targets aggregate suite outputs" {
  run bash .scripts/generate-bazel-build.sh

  [ "$status" -eq 0 ]
  sed -n '/name = "test_scripts_suite_example"/,/^)/p' BUILD.bazel > test-rule
  for file in .scripts/tests/example.bats .scripts/tests/groups.yaml \
    .scripts/tests/test_helper.bash .scripts/templates/example.yml \
    .scripts/templates/kubernetes-migration-job-test.yml .scripts/templates/kubernetes.lib.yml \
    .scripts/test-scripts.sh .scripts/run-script-test.sh mise.toml \
    .mise/config.toml .mise/tasks/script-tests.toml .bazelversion; do
    grep -Fx "        \"$file\"," test-rule
  done
  grep -Fx '    srcs = [' test-rule
  grep -Fx '        ".scripts/run-script-test.sh",' test-rule
  grep -Fx '    args = [".scripts/tests/example.bats"],' test-rule
  grep -Fx '    timeout = "moderate",' test-rule
  grep -Fx '    tags = ["no-sandbox", "no-remote"],' test-rule

  sed -n '/name = "test_scripts_suite_other"/,/^)/p' BUILD.bazel > test-rule
  for file in .scripts/generate-bazel-build.sh .scripts/tests/other.bats \
    example/.project.yaml deploy/local.yaml deploy/pi.yaml .scripts/tests/groups.yaml \
    .scripts/tests/test_helper.bash .scripts/test-scripts.sh .scripts/run-script-test.sh \
    graphql/.project.yaml mise.toml .mise/config.toml .mise/tasks/script-tests.toml \
    .bazelversion; do
    grep -Fx "        \"$file\"," test-rule
  done
  grep -Fx '    args = [".scripts/tests/other.bats"],' test-rule
  grep -Fx '    timeout = "moderate",' test-rule

  sed -n '/name = "test_scripts_compose"/,/^)/p' BUILD.bazel > aggregate-rule
  grep -Fx '        ":test_scripts_suite_example",' aggregate-rule
  sed -n '/name = "test_scripts_tooling"/,/^)/p' BUILD.bazel > aggregate-rule
  grep -Fx '        ":test_scripts_suite_other",' aggregate-rule

  sed -n '/name = "test_scripts"/,/^)/p' BUILD.bazel > aggregate-rule
  cat > expected-rule << 'EOF'
test_suite(
    name = "test_scripts",
    tests = [
        ":test_scripts_compose",
        ":test_scripts_tooling",
    ],
)
EOF
  {
    printf '%s\n' 'test_suite('
    cat aggregate-rule
  } > generated-rule
  cmp expected-rule generated-rule

  sed -n '/name = "shellcheck"/,/^)/p' BUILD.bazel > lint-rule
  grep -Fx '        ".scripts/tests/example.bats",' lint-rule
  grep -Fx '    tools = ["mise.toml", ".mise/config.toml"],' lint-rule
}

@test "script tests include explicitly declared ignored generated files and reject missing ones" {
  mkdir -p example/.devcontainer
  printf '%s\n' '.devcontainer/' > example/.gitignore
  printf '%s\n' '{}' > example/.devcontainer/devcontainer.json
  yq -i '.compose.suite_inputs[".scripts/tests/example.bats"] += ["example/.devcontainer/devcontainer.json"]' .scripts/tests/groups.yaml
  run git check-ignore example/.devcontainer/devcontainer.json
  [ "$status" -eq 0 ]

  run bash .scripts/generate-bazel-build.sh
  [ "$status" -eq 0 ]
  sed -n '/name = "test_scripts_suite_example"/,/^)/p' BUILD.bazel > test-rule
  grep -Fx '        "example/.devcontainer/devcontainer.json",' test-rule

  cp BUILD.bazel generated-build
  rm example/.devcontainer/devcontainer.json
  run --separate-stderr bash .scripts/generate-bazel-build.sh
  [ "$status" -eq 1 ]
  [ "$stderr" = "Script test suite .scripts/tests/example.bats input pattern matches no files: example/.devcontainer/devcontainer.json" ]
  cmp generated-build BUILD.bazel
}

@test "script runner dereferences runfiles, preserves Bats status and cleans its workspace" {
  mkdir -p runfiles/_main/.scripts/tests bin temporary
  ln -s "$FIXTURE_ROOT/.scripts/tests/example.bats" runfiles/_main/.scripts/tests/example.bats
  cat > bin/bats << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == --print-output-on-failure && "$2" == .scripts/tests/example.bats ]]
[[ -f "$2" && ! -L "$2" ]]
pwd -P > "$WORKSPACE_REPORT"
exit "$BATS_STATUS"
EOF
  chmod +x bin/bats

  for bats_status in 0 23; do
    run env PATH="$FIXTURE_ROOT/bin:$PATH" TMPDIR="$FIXTURE_ROOT/temporary" \
      TEST_SRCDIR="$FIXTURE_ROOT/runfiles" TEST_WORKSPACE=_main \
      WORKSPACE_REPORT="$FIXTURE_ROOT/workspace-report" BATS_STATUS="$bats_status" \
      bash .scripts/run-script-test.sh .scripts/tests/example.bats
    [ "$status" -eq "$bats_status" ]
    [[ "$(cat workspace-report)" == "$FIXTURE_ROOT/temporary/"* ]]
    [ ! -e "$(cat workspace-report)" ]
  done
}

@test "all rules allow disk caching while disabling sandboxing and remote execution" {
  printf '\ngenerate:\n  - echo generated\n' >> example/.project.yaml

  run bash .scripts/generate-bazel-build.sh

  [ "$status" -eq 0 ]
  for target in example_generate example_format_check example_check example_precommit shellcheck test_scripts_suite_example test_scripts_suite_other; do
    sed -n "/name = \"$target\"/,/^)/p" BUILD.bazel > target-rule
    grep -Fx '    tags = ["no-sandbox", "no-remote"],' target-rule
  done
  run -1 grep -F '"local"' BUILD.bazel
}

@test "project actions keep mixed output inside group markers and preserve failures" {
  printf '\ngenerate:\n  - echo generated\n' >> example/.project.yaml
  for script in generate-bazel format-bazel bazel-project-action; do
    cat > ".scripts/$script.sh" << 'EOF'
#!/bin/sh
printf '%s\n' '::group::example' >&2
printf '%s\n' 'stdout output'
printf '%s\n' 'stderr output' >&2
printf '%s\n' '::endgroup::' >&2
exit "${ACTION_STATUS:-0}"
EOF
  done
  bash .scripts/generate-bazel-build.sh

  for target in example_generate example_format_check example_check example_precommit; do
    command=$(sed -n "/name = \"$target\"/,/^)/p" BUILD.bazel \
      | sed -n 's/^    cmd = \(.*\),$/\1/p' | jq -r . \
      | sed "s/\$(location \([^)]*\))/\1/g")
    for action_status in 0 23; do
      run --separate-stderr env ACTION_STATUS="$action_status" bash -c "$command" action output
      [ "$status" -eq "$action_status" ]
      [ -z "$stderr" ]
      [ "$output" = "$(printf '%s\n' '::group::example' 'stdout output' 'stderr output' '::endgroup::')" ]
    done
  done
}

@test "project test targets are independent and depend on declared generation outputs" {
  mkdir test-only
  mkdir -p test-only/.devcontainer
  cat > test-only/.project.yaml << 'EOF'
name: test-only
---
test: echo tested
generate:
  - command: echo generated
    output: generated.txt
EOF
  touch test-only/source.txt
  touch test-only/.devcontainer/devcontainer.json test-only/.devcontainer/Dockerfile

  run bash .scripts/generate-bazel-build.sh

  [ "$status" -eq 0 ]
  sed -n '/name = "test-only_generate"/,/^)/p' BUILD.bazel > generate-rule
  sed -n '/name = "test-only_test"/,/^)/p' BUILD.bazel > test-rule
  [ -s generate-rule ]
  grep -Fx '        ":test-only_generate",' test-rule
  grep -Fx '        "test-only/.project.yaml",' test-rule
  grep -Fx '        "test-only/source.txt",' test-rule
  grep -Fx '        "test-only/.devcontainer/devcontainer.json",' test-rule
  grep -Fx '        "test-only/.devcontainer/Dockerfile",' test-rule
  grep -Fx '        ".scripts/bazel-project-action.sh",' test-rule
  grep -Fx "    cmd = \"sh \$(location .scripts/bazel-project-action.sh) test-only test \$@ \$(location :test-only_generate) 2>&1\"," test-rule
  run -1 grep -F 'name = "test-only_check"' BUILD.bazel
  run -1 grep -F 'name = "test-only_precommit"' BUILD.bazel
}

@test "Playwright consumers refresh ignored local profiles and track canonical and generator inputs" {
  printf '%s\n' '/*/playwright-profiles.js' > .gitignore
  printf '%s\n' 'export const profile = "canonical";' > playwright-profiles.js
  for project in browser-test e2e-test unrelated-test; do
    mkdir "$project"
    cat > "$project/.project.yaml" << EOF
name: $project
---
category: test
check: echo checked
test: echo tested
integration: echo integrated
integrationDependencies: []
EOF
  done
  touch browser-test/playwright.config.js e2e-test/playwright.config.js
  printf '%s\n' stale > browser-test/playwright-profiles.js

  run bash .scripts/generate-bazel-build.sh

  [ "$status" -eq 0 ]
  for project in browser-test e2e-test unrelated-test; do
    for target in "${project}_check" "${project}_precommit" "${project}_test" "integration_suite_$project"; do
      sed -n "/name = \"$target\"/,/^)/p" BUILD.bazel > target-rule
      if [[ "$project" == unrelated-test ]]; then
        run -1 grep -F 'playwright-profiles' target-rule
      else
        for file in playwright-profiles.js .scripts/sync-playwright-profiles.sh "$project/playwright-profiles.js"; do
          grep -Fx "        \"$file\"," target-rule
        done
      fi
    done
  done
  sed '1d' browser-test/playwright-profiles.js > actual
  cmp playwright-profiles.js actual
  cmp browser-test/playwright-profiles.js e2e-test/playwright-profiles.js

  printf '%s\n' 'export const profile = "changed";' > playwright-profiles.js
  run bash .scripts/generate-bazel-build.sh
  [ "$status" -eq 0 ]
  sed '1d' browser-test/playwright-profiles.js > actual
  cmp playwright-profiles.js actual
}

@test "integration targets track transitive metadata, identities and selective NATS configuration" {
  mkdir -p suite-test frontend-app backend-service suite-empty suite-nats unrelated message-bus
  printf '%s\n' 'name: graphql' '---' 'category: api' > graphql/.project.yaml
  cat > suite-test/.project.yaml << 'EOF'
name: suite-test
---
category: test
integration: echo suite
integrationDependencies:
  - frontend-app
EOF
  cat > frontend-app/.project.yaml << 'EOF'
name: frontend-app
---
category: frontend
integrationDependencies:
  - backend
  - graphql
EOF
  cat > backend-service/.project.yaml << 'EOF'
name: backend-service
---
category: backend
EOF
  cat > suite-empty/.project.yaml << 'EOF'
name: suite-empty
---
category: test
integration: echo empty
integrationDependencies: []
EOF
  cat > suite-nats/.project.yaml << 'EOF'
name: suite-nats
---
category: test
integration: echo nats
integrationDependencies:
  - nats
EOF
  cat > unrelated/.project.yaml << 'EOF'
name: unrelated
---
category: api
EOF
  touch message-bus/nats.conf

  run bash .scripts/generate-bazel-build.sh

  [ "$status" -eq 0 ]
  sed -n '/name = "integration_suite_suite-test"/,/^)/p' BUILD.bazel > suite-rule
  grep -Fx '        ".generated/integration-identities/suite-test.json",' suite-rule
  grep -Fx '        "suite-test/.project.yaml",' suite-rule
  grep -Fx '        "frontend-app/.project.yaml",' suite-rule
  grep -Fx '        "backend-service/.project.yaml",' suite-rule
  grep -Fx '        "graphql/.project.yaml",' suite-rule
  grep -Fx '        ".scripts/create-auth-accounts.sh",' suite-rule
  grep -Fx '        ".scripts/create-auth-test-fixture.sh",' suite-rule
  for file in .scripts/templates/docker-compose-template.yml \
    .scripts/templates/oauth2-proxy-alpha-template.yml \
    .scripts/templates/service-template.lib.yml \
    .scripts/templates/fixtures-service-template.lib.yml \
    .scripts/templates/traefik-service-template.lib.yml \
    .scripts/templates/nats-service-template.lib.yml \
    .scripts/templates/browse-maintenance-template.lib.yml; do
    grep -Fx "        \"$file\"," suite-rule
  done
  run -1 grep -F '.scripts/templates/kubernetes.lib.yml' suite-rule
  grep -Fx '        ".mise/tasks/repository-sync.toml",' suite-rule
  grep -Fx '    tags = ["manual", "no-sandbox", "no-remote"],' suite-rule
  grep -Fx '    cmd = "INTEGRATION_BAZEL_ACTION=true bash .scripts/run-integration-suite.sh suite-test && touch $@",' suite-rule
  run -1 grep -F 'unrelated/.project.yaml' suite-rule
  run -1 grep -F 'message-bus/nats.conf' suite-rule

  sed -n '/name = "integration_suite_suite-empty"/,/^)/p' BUILD.bazel > empty-rule
  grep -Fx '    tags = ["manual", "no-sandbox", "no-remote", "no-cache"],' empty-rule
  grep -Fx '        ".generated/integration-identities/suite-empty.json",' empty-rule

  sed -n '/name = "integration_suite_suite-nats"/,/^)/p' BUILD.bazel > nats-rule
  grep -Fx '        "message-bus/nats.conf",' nats-rule
  run -1 grep -F '.scripts/create-auth-' nats-rule
  run -1 grep -F '.secrets/' suite-rule

  cp BUILD.bazel generated-build
  rm message-bus/nats.conf
  run --separate-stderr bash .scripts/generate-bazel-build.sh
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"Validation target message_bus_validation input pattern matches no files: message-bus/nats.conf"* ]]
  cmp generated-build BUILD.bazel
}

@test "project check targets depend on devcontainer build inputs" {
  mkdir -p example/.devcontainer
  touch example/.devcontainer/devcontainer.json example/.devcontainer/Dockerfile

  run bash .scripts/generate-bazel-build.sh

  [ "$status" -eq 0 ]
  sed -n '/name = "example_check"/,/^)/p' BUILD.bazel > check-rule
  grep -Fx '        "example/.devcontainer/devcontainer.json",' check-rule
  grep -Fx '        "example/.devcontainer/Dockerfile",' check-rule
}

@test "Design check tracks declared Tailwind sources and their metadata" {
  mkdir -p design example/templates
  printf '%s\n' 'name: design' '---' 'check: echo checked' > design/.project.yaml
  printf '%s\n' 'tailwind: {sources: [templates]}' >> example/.project.yaml
  touch example/templates/page.html

  run bash .scripts/generate-bazel-build.sh

  [ "$status" -eq 0 ]
  sed -n '/name = "design_check"/,/^)/p' BUILD.bazel > check-rule
  grep -Fx '        "example/.project.yaml",' check-rule
  grep -Fx '        "example/templates/page.html",' check-rule
}

@test "cached validations discover independent source and fixture inputs" {
  run bash .scripts/generate-bazel-build.sh
  [ "$status" -eq 0 ]
  sed -n '/name = "message_bus_validation"/,/^)/p' BUILD.bazel > message-bus-rule
  sed -n '/name = "migrator_packaging_validation"/,/^)/p' BUILD.bazel > migrator-rule
  sed -n '/name = "migrator_tests_validation"/,/^)/p' BUILD.bazel > migrator-tests-rule
  cp message-bus-rule original-message-bus-rule
  cp migrator-rule original-migrator-rule
  cp migrator-tests-rule original-migrator-tests-rule

  for file in .scripts/test-message-bus.sh deploy/local.yaml message-bus/nats.conf \
    graphql/.project.yaml graphql/.devcontainer/devcontainer.json graphql/.devcontainer/Dockerfile \
    graphql/Cargo.toml graphql/Cargo.lock graphql/src/main.rs graphql/testdata/events.json \
    .scripts/run-bazel-validation.sh .scripts/run-in-devcontainer.sh \
    .mise/tasks/validation.toml .mise/tasks/project-actions.toml; do
    grep -Fx "        \"$file\"," message-bus-rule
  done
  for file in .scripts/test-migrator-packaging.sh .scripts/templates/kubernetes.lib.yml \
    .scripts/templates/kubernetes-migration-job-test.yml \
    .scripts/tests/fixtures/migrator-packaging/fixture.json \
    .scripts/migrator-manifest.schema.json .scripts/run-bazel-validation.sh; do
    grep -Fx "        \"$file\"," migrator-rule
  done
  grep -Fx '    cmd = "sh .scripts/run-bazel-validation.sh test-message-bus && touch $@",' message-bus-rule
  grep -Fx '    cmd = "sh .scripts/run-bazel-validation.sh test-migrator-packaging && touch $@",' migrator-rule
  for file in .scripts/run-migrator-tests.sh .scripts/lib/project-metadata.sh \
    .scripts/migrator-manifest.schema.json mise.toml .mise/config.toml \
    example/.project.yaml graphql/.project.yaml migrators/tags-1-to-2/test-migrator.sh; do
    grep -Fx "        \"$file\"," migrator-tests-rule
  done
  grep -Fx '    cmd = "bash .scripts/run-migrator-tests.sh && touch $@",' migrator-tests-rule
  grep -Fx '    tags = ["manual", "no-sandbox", "no-remote"],' migrator-tests-rule
  run -1 grep -F 'README.md' message-bus-rule migrator-rule

  touch migrators/tags-1-to-2/new-file.py graphql/src/new-test.rs \
    .scripts/tests/fixtures/migrator-packaging/new-fixture.json
  run bash .scripts/generate-bazel-build.sh
  [ "$status" -eq 0 ]
  sed -n '/name = "message_bus_validation"/,/^)/p' BUILD.bazel > message-bus-rule
  sed -n '/name = "migrator_packaging_validation"/,/^)/p' BUILD.bazel > migrator-rule
  sed -n '/name = "migrator_tests_validation"/,/^)/p' BUILD.bazel > migrator-tests-rule
  grep -Fx '        "graphql/src/new-test.rs",' message-bus-rule
  grep -Fx '        "migrators/tags-1-to-2/new-file.py",' migrator-tests-rule
  grep -Fx '        ".scripts/tests/fixtures/migrator-packaging/new-fixture.json",' migrator-rule
  run -1 grep -F 'graphql/src/new-test.rs' migrator-rule migrator-tests-rule
  run -1 grep -F 'migrators/tags-1-to-2/new-file.py' message-bus-rule migrator-rule
  run -1 grep -F '.scripts/tests/fixtures/migrator-packaging/new-fixture.json' message-bus-rule migrator-tests-rule

  rm migrators/tags-1-to-2/new-file.py graphql/src/new-test.rs \
    .scripts/tests/fixtures/migrator-packaging/new-fixture.json
  touch unrelated.txt
  run bash .scripts/generate-bazel-build.sh
  [ "$status" -eq 0 ]
  sed -n '/name = "message_bus_validation"/,/^)/p' BUILD.bazel > message-bus-rule
  sed -n '/name = "migrator_packaging_validation"/,/^)/p' BUILD.bazel > migrator-rule
  sed -n '/name = "migrator_tests_validation"/,/^)/p' BUILD.bazel > migrator-tests-rule
  cmp original-message-bus-rule message-bus-rule
  cmp original-migrator-rule migrator-rule
  cmp original-migrator-tests-rule migrator-tests-rule
}

@test "project documentation is excluded without losing Markdown data or site inputs" {
  mkdir -p example/docs demo-data documentation
  cp example/.project.yaml demo-data/.project.yaml
  for project in example demo-data; do
    cat >> "$project/.project.yaml" << 'EOF'
test: echo tested
generate:
  - command: echo generated
    output: generated.txt
EOF
  done
  cat > documentation/.project.yaml << 'EOF'
name: documentation
---
check: echo checked
EOF
  touch example/README.md example/AGENTS.md example/docs/guide.md \
    demo-data/README.md demo-data/recipe1.method.md

  run bash .scripts/generate-bazel-build.sh

  [ "$status" -eq 0 ]
  for target in example_generate example_format_check example_check example_precommit example_test; do
    sed -n "/name = \"$target\"/,/^)/p" BUILD.bazel > "$BATS_TEST_TMPDIR/$target"
    run -1 grep -E 'example/(README.md|AGENTS.md|docs/guide.md)' "$BATS_TEST_TMPDIR/$target"
  done
  for target in demo-data_generate demo-data_check demo-data_precommit demo-data_test; do
    sed -n "/name = \"$target\"/,/^)/p" BUILD.bazel > "$BATS_TEST_TMPDIR/$target"
    grep -Fx '        "demo-data/recipe1.method.md",' "$BATS_TEST_TMPDIR/$target"
    run -1 grep -F 'demo-data/README.md' "$BATS_TEST_TMPDIR/$target"
  done
  sed -n '/name = "documentation_check"/,/^)/p' BUILD.bazel > "$BATS_TEST_TMPDIR/documentation-check"
  for file in example/README.md example/AGENTS.md example/docs/guide.md \
    demo-data/README.md demo-data/recipe1.method.md; do
    grep -Fx "        \"$file\"," "$BATS_TEST_TMPDIR/documentation-check"
  done
}

@test "documentation project and link validation track distinct repository inputs" {
  mkdir -p documentation/.devcontainer docs/assets private
  cat > documentation/.project.yaml << 'EOF'
name: documentation
---
check: echo checked
EOF
  printf '%s\n' '.devcontainer/' 'private/' > .gitignore
  printf '%s\n' 'ignored.md' > docs/.gitignore
  touch documentation/.devcontainer/devcontainer.json documentation/.devcontainer/Dockerfile \
    documentation/site.js docs/page.MD docs/ignored.md docs/assets/photo.jpg private/secret.md example/asset.svg
  git add -f docs/ignored.md private/secret.md

  run bash .scripts/generate-bazel-build.sh
  [ "$status" -eq 0 ]
  for target in documentation_check documentation_precommit documentation_links_validation; do
    sed -n "/name = \"$target\"/,/^)/p" BUILD.bazel > "$BATS_TEST_TMPDIR/$target"
    for file in documentation/.project.yaml documentation/site.js \
      documentation/.devcontainer/devcontainer.json documentation/.devcontainer/Dockerfile \
      docs/page.MD docs/assets/photo.jpg docs/.gitignore .gitignore .scripts/run-in-devcontainer.sh; do
      [ "$(grep -Fxc "        \"$file\"," "$BATS_TEST_TMPDIR/$target")" -eq 1 ]
    done
    run -1 grep -E 'docs/ignored.md|private/secret.md|BUILD.bazel' "$BATS_TEST_TMPDIR/$target"
  done
  for target in documentation_check documentation_precommit; do
    run -1 grep -F 'example/asset.svg' "$BATS_TEST_TMPDIR/$target"
  done
  grep -Fx '        "example/asset.svg",' "$BATS_TEST_TMPDIR/documentation_links_validation"
  grep -Fx '        ".scripts/run-bazel-validation.sh",' "$BATS_TEST_TMPDIR/documentation_links_validation"
  grep -Fx '    cmd = "sh .scripts/run-bazel-validation.sh check-documentation-links && touch $@",' "$BATS_TEST_TMPDIR/documentation_links_validation"
  grep -Fx '    tags = ["no-sandbox", "no-remote"],' "$BATS_TEST_TMPDIR/documentation_links_validation"

  touch docs/new.md example/new.svg
  run bash .scripts/generate-bazel-build.sh
  [ "$status" -eq 0 ]
  sed -n '/name = "documentation_check"/,/^)/p' BUILD.bazel > "$BATS_TEST_TMPDIR/check-added"
  sed -n '/name = "documentation_links_validation"/,/^)/p' BUILD.bazel > "$BATS_TEST_TMPDIR/links-added"
  grep -Fx '        "docs/new.md",' "$BATS_TEST_TMPDIR/check-added"
  run -1 grep -F 'example/new.svg' "$BATS_TEST_TMPDIR/check-added"
  grep -Fx '        "docs/new.md",' "$BATS_TEST_TMPDIR/links-added"
  grep -Fx '        "example/new.svg",' "$BATS_TEST_TMPDIR/links-added"

  rm docs/new.md example/new.svg
  run bash .scripts/generate-bazel-build.sh
  [ "$status" -eq 0 ]
  sed -n '/name = "documentation_check"/,/^)/p' BUILD.bazel > "$BATS_TEST_TMPDIR/check-removed"
  sed -n '/name = "documentation_links_validation"/,/^)/p' BUILD.bazel > "$BATS_TEST_TMPDIR/links-removed"
  cmp "$BATS_TEST_TMPDIR/documentation_check" "$BATS_TEST_TMPDIR/check-removed"
  cmp "$BATS_TEST_TMPDIR/documentation_links_validation" "$BATS_TEST_TMPDIR/links-removed"
}

@test "includes new untracked tests but excludes ignored files" {
  printf '%s\n' '.scripts/tests/ignored.bats' > .gitignore
  touch .scripts/tests/ignored.bats .scripts/tests/new.bats
  yq -i '.compose.tests += [".scripts/tests/new.bats"] | .compose.suite_inputs[".scripts/tests/new.bats"] = [".scripts/templates/**"]' .scripts/tests/groups.yaml

  run bash .scripts/generate-bazel-build.sh

  [ "$status" -eq 0 ]
  grep -Fx '        ".scripts/tests/new.bats",' BUILD.bazel
  run -1 grep -F ignored.bats BUILD.bazel
}

@test "unassigned script tests fail without replacing the build file" {
  touch .scripts/tests/new.bats
  printf '%s\n' sentinel > BUILD.bazel

  run --separate-stderr bash .scripts/generate-bazel-build.sh

  [ "$status" -eq 1 ]
  [ "$stderr" = "Script test is not assigned to a group: .scripts/tests/new.bats" ]
  [ "$(cat BUILD.bazel)" = sentinel ]
}

@test "duplicate script test assignments fail" {
  yq -i '.tooling.tests += [".scripts/tests/example.bats"]' .scripts/tests/groups.yaml
  yq -i '.tooling.suite_inputs[".scripts/tests/example.bats"] = [".scripts/templates/**"]' .scripts/tests/groups.yaml

  run --separate-stderr bash .scripts/generate-bazel-build.sh

  [ "$status" -eq 1 ]
  [ "$stderr" = "Script test assigned more than once: .scripts/tests/example.bats" ]
}

@test "stale input patterns fail without replacing the build file" {
  yq -i '.compose.suite_inputs[".scripts/tests/example.bats"] += [".scripts/missing-*.sh"]' .scripts/tests/groups.yaml
  printf '%s\n' sentinel > BUILD.bazel

  run --separate-stderr bash .scripts/generate-bazel-build.sh

  [ "$status" -eq 1 ]
  [ "$stderr" = "Script test suite .scripts/tests/example.bats input pattern matches no files: .scripts/missing-*.sh" ]
  [ "$(cat BUILD.bazel)" = sentinel ]
}

@test "glob pathspecs keep top-level script inputs from including independent libraries" {
  mkdir -p .scripts/lib
  touch .scripts/extra.sh .scripts/lib/independent.sh
  yq -i '.compose.suite_inputs[".scripts/tests/example.bats"] = [":(glob).scripts/*.sh"]' .scripts/tests/groups.yaml

  run bash .scripts/generate-bazel-build.sh

  [ "$status" -eq 0 ]
  sed -n '/name = "test_scripts_suite_example"/,/^)/p' BUILD.bazel > test-rule
  grep -Fx '        ".scripts/extra.sh",' test-rule
  run -1 grep -F '.scripts/lib/independent.sh' test-rule
}

@test "missing assigned script tests fail" {
  rm .scripts/tests/example.bats

  run --separate-stderr bash .scripts/generate-bazel-build.sh

  [ "$status" -eq 1 ]
  [ "$stderr" = "Missing or invalid script test: .scripts/tests/example.bats" ]
}

@test "mise test-scripts runs all suites, a group or a suite and propagates failures" {
  yq -p toml -o toml 'del(.tools, .hooks)' "$BATS_TEST_DIRNAME/../../mise.toml" > mise.toml
  mkdir -p .mise/tasks
  cp "$BATS_TEST_DIRNAME/../../.mise/tasks/script-tests.toml" .mise/tasks/
  export MISE_TRUSTED_CONFIG_PATHS="$FIXTURE_ROOT"
  export MISE_STATE_DIR="$BATS_TEST_TMPDIR/mise-state"
  export MISE_TASK_RUN_AUTO_INSTALL=false
  setup_mock_bin
  cat > bin/mise << 'EOF'
#!/bin/sh
  if [ "$1" = run ] && [ "$2" = --raw ] && [ "$3" = generate-bazel-build ]; then
    exit 0
  fi
if [ "$1" = run ] && [ "$2" = --raw ] && [ "$3" = test-scripts ]; then
  shift 3
  exec bash .scripts/test-scripts.sh "$@"
fi
if [ "$1" = run ] && [ "$2" = --raw ] && [ "$3" = bazel ]; then
  shift 3
  printf '<%s>\n' "$@" > "$MOCK_LOG"
  exit "${MISE_STATUS:-0}"
fi
exit 99
EOF
  chmod +x bin/mise

  run mise run --raw test-scripts
  [ "$status" -eq 0 ]
  [ "$(cat "$MOCK_LOG")" = $'<test>\n<--test_output=errors>\n<//:test_scripts>' ]

  run mise run --raw test-scripts compose
  [ "$status" -eq 0 ]
  [ "$(cat "$MOCK_LOG")" = $'<test>\n<--test_output=errors>\n<//:test_scripts_compose>' ]

  run mise run --raw test-scripts .scripts/tests/other.bats
  [ "$status" -eq 0 ]
  [ "$(cat "$MOCK_LOG")" = $'<test>\n<--test_output=errors>\n<//:test_scripts_suite_other>' ]

  yq -i '.tooling.tests += [".scripts/tests/two words.bats"]' .scripts/tests/groups.yaml
  run env MISE_STATUS=23 mise run --raw test-scripts tooling
  [ "$status" -eq 23 ]
  [ "$(cat "$MOCK_LOG")" = $'<test>\n<--test_output=errors>\n<//:test_scripts_tooling>' ]

  : > "$MOCK_LOG"
  run mise run --raw test-scripts missing
  [ "$status" -eq 2 ]
  [[ "$output" == *"Unknown script test group or suite: missing"* ]]
  [ ! -s "$MOCK_LOG" ]

  run mise run --raw test-scripts compose tooling
  [ "$status" -eq 2 ]
  [[ "$output" == *"usage:"* ]]
  [ ! -s "$MOCK_LOG" ]
}

@test "generation is deterministic and chains project precommit checks after read-only formatting" {
  run bash .scripts/generate-bazel-build.sh

  [ "$status" -eq 0 ]
  cp BUILD.bazel "$BATS_TEST_TMPDIR/expected.BUILD"
  sed -n '/name = "example_precommit"/,/^)/p' BUILD.bazel > "$BATS_TEST_TMPDIR/precommit-rule"
  grep -Fx '        ":example_format_check",' "$BATS_TEST_TMPDIR/precommit-rule"

  run bash .scripts/generate-bazel-build.sh

  [ "$status" -eq 0 ]
  cmp "$BATS_TEST_TMPDIR/expected.BUILD" BUILD.bazel
}

@test "missing generated schemas fail without replacing the existing build file" {
  printf '\ngraphqlSchema: schema\n' >> example/.project.yaml
  printf '%s\n' sentinel > BUILD.bazel

  run --separate-stderr bash .scripts/generate-bazel-build.sh

  [ "$status" -eq 1 ]
  [ "$stderr" = "Missing generated GraphQL schema: example/schema/recipe-db.graphqls (run mise run sync)" ]
  [ "$(cat BUILD.bazel)" = sentinel ]
  run find . -maxdepth 1 -name '.BUILD.bazel.*' -print -quit
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "format checks model source config command tool and file membership independently of docs" {
  mkdir other
  cp example/.project.yaml other/.project.yaml
  mkdir -p example/.devcontainer
  printf '%s\n' '.devcontainer/' > example/.gitignore
  touch example/.devcontainer/devcontainer.json example/.devcontainer/Dockerfile
  touch other/main.txt example/Dockerfile example/formatter.conf
  bash .scripts/generate-bazel-build.sh
  sed -n '/name = "example_format_check"/,/^)/p' BUILD.bazel > original-example
  sed -n '/name = "other_format_check"/,/^)/p' BUILD.bazel > original-other
  for input in example/main.txt example/.project.yaml example/Dockerfile example/formatter.conf \
    example/.devcontainer/devcontainer.json example/.devcontainer/Dockerfile \
    .scripts/format-files.sh .scripts/format-check.sh .scripts/run-in-devcontainer.sh mise.toml \
    .mise/config.toml .mise/tasks/project-actions.toml; do
    grep -Fx "        \"$input\"," original-example
  done
  run -1 grep -E 'tar|:example_generate|:example_format"' original-example

  touch README.md example/README.md other/README.md
  bash .scripts/generate-bazel-build.sh
  sed -n '/name = "example_format_check"/,/^)/p' BUILD.bazel > current-example
  cmp original-example current-example

  touch example/new.txt
  bash .scripts/generate-bazel-build.sh
  sed -n '/name = "example_format_check"/,/^)/p' BUILD.bazel > current-example
  grep -Fx '        "example/new.txt",' current-example
  sed -n '/name = "other_format_check"/,/^)/p' BUILD.bazel > current-other
  cmp original-other current-other

  rm example/new.txt
  bash .scripts/generate-bazel-build.sh
  sed -n '/name = "example_format_check"/,/^)/p' BUILD.bazel > current-example
  cmp original-example current-example
}
