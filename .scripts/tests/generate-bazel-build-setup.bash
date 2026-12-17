setup_bazel_build_fixture() {
  setup_fixture generate-bazel-build.sh
  git init -q
  mkdir -p example deploy .scripts/tests .scripts/templates .scripts/lib .mise/tasks message-bus \
    graphql/src graphql/testdata graphql/.devcontainer .scripts/tests/fixtures/migrator-packaging \
    migrators/tags-1-to-2
  cat > example/.project.yaml << 'EOF'
name: example
---
format:
  - check: echo checked
    apply: echo formatted
    files: ["**/*.txt"]
check: echo checked
EOF
  cp "$BATS_TEST_DIRNAME/../test-scripts.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../run-script-test.sh" .scripts/
  chmod +x .scripts/run-script-test.sh
  cp "$BATS_TEST_DIRNAME/../format-files.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../bazel-project-action.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../integration-dependencies.py" .scripts/
  cp "$BATS_TEST_DIRNAME/../project-schema.json" .scripts/
  cp "$BATS_TEST_DIRNAME/../sync-playwright-profiles.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../bazel.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../run-integration-tests.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../run-integration-suite.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../build-integration-images.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../prepare-integration-identities.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../integration-identities.py" .scripts/
  cp "$BATS_TEST_DIRNAME/../generate-docker-compose.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../refresh-render-inputs.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../create-auth-accounts.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../create-auth-test-fixture.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../lib/project-metadata.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../lib/project-documentation.sh" .scripts/lib/
  touch example/main.txt .scripts/tests/example.bats .scripts/tests/other.bats .scripts/tests/test_helper.bash
  touch .scripts/templates/example.yml deploy/local.yaml deploy/pi.yaml .bazelversion mise.toml \
    package.json \
    .mise/config.toml .mise/tasks/project-actions.toml .mise/tasks/script-tests.toml \
    .mise/tasks/bazel.toml .mise/tasks/compose.toml .mise/tasks/development.toml \
    .mise/tasks/repository-sync.toml \
    .mise/tasks/validation.toml .mise/tasks/development.toml .mise/tasks/compose.toml \
    .scripts/run-bazel-validation.sh .scripts/run-in-devcontainer.sh \
    .scripts/test-message-bus.sh .scripts/test-migrator-packaging.sh \
    message-bus/nats.conf graphql/.project.yaml graphql/.devcontainer/devcontainer.json \
    graphql/.devcontainer/Dockerfile graphql/Cargo.toml graphql/Cargo.lock graphql/src/main.rs \
    graphql/testdata/events.json .scripts/generate-production-build-metadata.sh \
    .scripts/create-production-release-inventory.sh .scripts/validate-production-release.sh \
    .scripts/lib/project-metadata.sh .scripts/migrator-manifest.schema.json \
    .scripts/templates/kubernetes.lib.yml .scripts/templates/kubernetes-migration-job-test.yml \
    .scripts/templates/docker-compose-template.yml \
    .scripts/templates/oauth2-proxy-alpha-template.yml \
    .scripts/templates/service-template.lib.yml \
    .scripts/templates/fixtures-service-template.lib.yml \
    .scripts/templates/traefik-service-template.lib.yml \
    .scripts/templates/nats-service-template.lib.yml \
    .scripts/templates/browse-maintenance-template.lib.yml \
    .scripts/tests/fixtures/migrator-packaging/fixture.json
  touch .scripts/run-migrator-tests.sh migrators/tags-1-to-2/test-migrator.sh
  cat > .scripts/tests/groups.yaml << 'EOF'
compose:
  tests:
    - .scripts/tests/example.bats
  suite_inputs:
    .scripts/tests/example.bats:
      - .scripts/templates/example.yml
      - .scripts/templates/kubernetes-migration-job-test.yml
      - .scripts/templates/kubernetes.lib.yml
tooling:
  tests:
    - .scripts/tests/other.bats
  suite_inputs:
    .scripts/tests/other.bats:
      - .scripts/generate-bazel-build.sh
      - deploy/**
      - "*/.project.yaml"
EOF
}
