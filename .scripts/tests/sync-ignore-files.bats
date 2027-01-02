#!/usr/bin/env bats

load test_helper

setup() {
  setup_fixture sync-ignore-files.sh
  git init -q
  mkdir -p .scripts/lib
  cp "$BATS_TEST_DIRNAME/../lib/ignore-rules.sh" .scripts/lib/
  cp "$BATS_TEST_DIRNAME/../sync-documentation-context.sh" .scripts/
  use_mise_tools
  mkdir -p example no-extra config-only
  printf '%s\n' node_modules recipe-db.graphqls '/*/playwright-profiles.js' > .gitignore
  cat > example/.project.yaml << 'EOF'
name: example
---
storageVersion: 1
prettier:
  ignore:
    - generated/
docker:
  ignore:
    - "**/*_test.go"
    - "!src/keep_test.go"
EOF
  printf '%s\n' 'name: no-extra' '---' '{}' > no-extra/.project.yaml
  printf '%s\n' 'name: config-only' '---' '{}' > config-only/.project.yaml
  touch example/Dockerfile no-extra/Dockerfile
  cat > example/.gitignore << 'EOF'
# project ignores
/target
*.log
assets/cache
cache/
!keep.log
!/target/keep
EOF
}

@test "prefixes anchored, unanchored, nested and negated project ignores" {
  run sh .scripts/sync-ignore-files.sh

  [ "$status" -eq 0 ]
  for rule in '/example/target' '/example/**/*.log' '/example/assets/cache' \
    '!/example/**/keep.log' '!/example/target/keep' '/example/**/generated/'; do
    grep -Fx -- "$rule" .prettierignore
  done
  grep -Fx '# project ignores' .prettierignore
  grep -Fx node_modules .prettierignore
}

@test "project Docker ignores retain generated schemas and Playwright profiles and include local rules" {
  run sh .scripts/sync-ignore-files.sh

  [ "$status" -eq 0 ]
  grep -Fx recipe-db.graphqls .dockerignore
  run -1 grep -Fx recipe-db.graphqls example/.dockerignore
  grep -Fx '/*/playwright-profiles.js' .dockerignore
  grep -Fx '/*/playwright-profiles.js' .prettierignore
  run -1 grep -Fx '/*/playwright-profiles.js' example/.dockerignore
  grep -Fx node_modules example/.dockerignore
  grep -Fx /target example/.dockerignore
  grep -Fx .project.yaml example/.dockerignore
  grep -Fx .gitignore example/.dockerignore
  grep -Fx README.md example/.dockerignore
  grep -Fx Dockerfile example/.dockerignore
  grep -Fx Dockerfile no-extra/.dockerignore
  [ "$(grep -A 1 -Fx '**/*_test.go' example/.dockerignore)" = "$(printf '%s\n' '**/*_test.go' '!src/keep_test.go')" ]
  run -1 grep -Fx '**/*_test.go' no-extra/.dockerignore
  run -1 grep -Fx '**/*_test.go' .dockerignore
  [ ! -e config-only/.dockerignore ]
}

@test "root Docker contexts apply project Git ignores and preserve negations" {
  mkdir -p example/nested/deeper example/node_modules/dependency example/dist example/private-tree
  printf '%s\n' '*.png' '!public.png' > example/nested/deeper/.gitignore
  printf '%s\n' '!must-not-reinclude' > example/node_modules/dependency/.gitignore
  printf '%s\n' '!must-not-reinclude' > example/dist/.gitignore
  printf '%s\n' private-tree/ >> example/.gitignore
  printf '%s\n' '!ignored-rule-must-not-reinclude' > example/private-tree/.gitignore
  git add -f example/private-tree/.gitignore

  run sh .scripts/sync-ignore-files.sh

  [ "$status" -eq 0 ]
  for rule in '/example/target' '/example/**/*.log' '/example/assets/cache' \
    '/example/**/cache/' '!/example/**/keep.log' '!/example/target/keep'; do
    grep -Fx -- "$rule" .dockerignore
  done
  [ "$(grep -n -Fx '/example/**/*.log' .dockerignore | cut -d: -f1)" \
    -lt "$(grep -n -Fx '!/example/**/keep.log' .dockerignore | cut -d: -f1)" ]
  grep -Fx '/example/nested/deeper/**/*.png' .dockerignore
  grep -Fx '!/example/nested/deeper/**/public.png' .dockerignore
  run -1 grep -F 'must-not-reinclude' .dockerignore
}

@test "removes obsolete project prettier ignores and regenerates deterministically" {
  touch example/.prettierignore config-only/.prettierignore

  run sh .scripts/sync-ignore-files.sh

  [ "$status" -eq 0 ]
  [ ! -e example/.prettierignore ]
  [ ! -e config-only/.prettierignore ]
  cp .prettierignore expected-prettierignore
  cp example/.dockerignore expected-dockerignore

  run sh .scripts/sync-ignore-files.sh

  [ "$status" -eq 0 ]
  cmp expected-prettierignore .prettierignore
  cmp expected-dockerignore example/.dockerignore
}

@test "documentation context uses wildcards and retains ordered root and nested exclusions" {
  mkdir -p documentation example/nested
  touch documentation/Dockerfile
  printf '%s\n' '/.secrets' '/data/' >> .gitignore
  printf '%s\n' '*.md' '!keep.md' '!public.txt' > example/nested/.gitignore

  run sh .scripts/sync-documentation-context.sh

  [ "$status" -eq 0 ]
  context=documentation/Dockerfile.dockerignore
  for rule in '**' '!**/*.[mM][dD]' '!**/.gitignore' '!/documentation' '!/documentation/**' \
    '!/docs' '!/docs/assets' '!/docs/assets/**/*.[jJ][pP][gG]' \
    '!/docs/assets/**/*.[jJ][pP][eE][gG]' '!/docs/assets/**/*.[pP][nN][gG]' \
    '!/docs/assets/**/*.[wW][eE][bB][pP]' \
    '!/design' '!/design/src' '!/design/src/assets' '!/design/src/assets/banner.svg' \
    '/.secrets' '/.secrets/**' '/data/' '/data/**' \
    '/example/nested/**/*.md' '/example/nested/**/*.md/**' \
    '!/example/nested/**/keep.md' '!/example/nested/**/keep.md/**' \
    '!/example/nested/**/public.txt' '**/node_modules/**'; do
    grep -Fx -- "$rule" "$context"
  done
  expected_design_negations=$(printf '%s\n' \
    '!/design' '!/design/src' '!/design/src/assets' '!/design/src/assets/banner.svg')
  actual_design_negations=$(grep -E '^!/design(/|$)' "$context")
  [ "$actual_design_negations" = "$expected_design_negations" ]
  [ "$(grep -n -Fx '!/documentation/**' "$context" | cut -d: -f1)" \
    -lt "$(grep -n -Fx '/.secrets' "$context" | cut -d: -f1)" ]
  [ "$(grep -n -Fx '/example/nested/**/*.md' "$context" | cut -d: -f1)" \
    -lt "$(grep -n -Fx '!/example/nested/**/keep.md' "$context" | cut -d: -f1)" ]
}

@test "documentation context is deterministic without enumerating Markdown or changing other contexts" {
  mkdir -p documentation
  touch documentation/Dockerfile
  sh .scripts/sync-ignore-files.sh
  cp .dockerignore expected-root-dockerignore
  cp example/.dockerignore expected-project-dockerignore
  sh .scripts/sync-documentation-context.sh
  cp documentation/Dockerfile.dockerignore expected-documentation-dockerignore
  mkdir -p example/new/deep
  touch example/new/deep/untracked.MD

  run sh .scripts/sync-documentation-context.sh

  [ "$status" -eq 0 ]
  cmp expected-documentation-dockerignore documentation/Dockerfile.dockerignore
  cmp expected-root-dockerignore .dockerignore
  cmp expected-project-dockerignore example/.dockerignore
}

@test "documentation context keeps private storage exclusions after Git negations" {
  mkdir -p documentation
  touch documentation/Dockerfile
  printf '%s\n' '!/.secrets/public.md' '!nested/.private/public.md' >> .gitignore

  run sh .scripts/sync-documentation-context.sh

  [ "$status" -eq 0 ]
  context=documentation/Dockerfile.dockerignore
  last_negation=$(grep -n '^!' "$context" | sed -n '$s/:.*//p')
  for private in /.cache /.local /.generated /data /devcontainercli-runner \
    /.restore-test-work '/.production-k3d.*' '**/.git' '**/.docker' '**/.secrets' \
    '**/.private' '**/.backups'; do
    line=$(grep -n -Fx "$private/**" "$context" | sed -n '$s/:.*//p')
    [ "$line" -gt "$last_negation" ]
  done
}

@test "documentation context propagates generation failures without replacing the last good output" {
  mkdir -p documentation
  touch documentation/Dockerfile
  printf '%s\n' last-good-output > documentation/Dockerfile.dockerignore
  cp documentation/Dockerfile.dockerignore expected-documentation-dockerignore
  cat >> .scripts/lib/ignore-rules.sh << 'EOF'
root_docker_ignores() {
  echo partial
  return 23
}
EOF

  run sh .scripts/sync-documentation-context.sh

  [ "$status" -eq 23 ]
  cmp expected-documentation-dockerignore documentation/Dockerfile.dockerignore
  [ -z "$(find .local -mindepth 1 -print)" ]

  cat > .scripts/lib/ignore-rules.sh << 'EOF'
root_docker_ignores() { echo ignored-rule; }
EOF
  setup_mock_bin
  printf '%s\n' '#!/bin/sh' 'exit 42' > bin/awk
  chmod +x bin/awk

  run sh .scripts/sync-documentation-context.sh

  [ "$status" -eq 42 ]
  cmp expected-documentation-dockerignore documentation/Dockerfile.dockerignore
  [ -z "$(find .local -mindepth 1 -print)" ]
}

@test "documentation context propagates Git enumeration and ignore-check failures atomically" {
  mkdir -p documentation
  touch documentation/Dockerfile
  printf '%s\n' last-good-output > documentation/Dockerfile.dockerignore
  cp documentation/Dockerfile.dockerignore expected-documentation-dockerignore
  actual_git=$(command -v git)
  export ACTUAL_GIT="$actual_git"
  setup_mock_bin
  cat > bin/git << 'EOF'
#!/bin/sh
if [ "$1" = "$FAILED_GIT_COMMAND" ]; then
  exit 43
fi
exec "$ACTUAL_GIT" "$@"
EOF
  chmod +x bin/git

  for command in ls-files check-ignore; do
    run env FAILED_GIT_COMMAND="$command" sh .scripts/sync-documentation-context.sh

    [ "$status" -eq 43 ]
    cmp expected-documentation-dockerignore documentation/Dockerfile.dockerignore
    [ -z "$(find .local -mindepth 1 -print)" ]
  done
}
