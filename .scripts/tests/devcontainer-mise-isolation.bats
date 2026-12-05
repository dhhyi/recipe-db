#!/usr/bin/env bats

@test "project devcontainers keep repository Mise tasks outside their workspace" {
  root=$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)
  checkout="$BATS_TEST_TMPDIR/checkout"
  mkdir -p "$checkout/.mise/tasks"
  printf '[repository-task]\nrun = "true"\n' > "$checkout/.mise/tasks/repository.toml"

  for project_file in "$root"/*/.project.yaml; do
    project=$(basename "$(dirname "$project_file")")
    workspace="$checkout/$project"
    mkdir -p "$workspace/.mise/tasks" "$workspace/nested"
    printf '[local-task]\nrun = "true"\n' > "$workspace/.mise/tasks/local.toml"
    ceiling=$(yq -r 'select(documentIndex == 0) | .devcontainer.environment.MISE_CEILING_PATHS // ""' "$project_file")
    [ -n "$ceiling" ] || {
      echo "Missing Mise ceiling: $project_file" >&2
      return 1
    }
    yq -e 'select(documentIndex == 0) | (.devcontainer.environment | has("MISE_IGNORED_CONFIG_PATHS") | not)' "$project_file" > /dev/null
    ceiling=${ceiling//\$\{containerWorkspaceFolder\}/$workspace}

    run env HOME="$BATS_TEST_TMPDIR" MISE_CONFIG_DIR="$BATS_TEST_TMPDIR/config" \
      MISE_STATE_DIR="$BATS_TEST_TMPDIR/state" MISE_CACHE_DIR="$BATS_TEST_TMPDIR/cache" \
      MISE_OFFLINE=true MISE_IGNORED_CONFIG_PATHS= MISE_TRUSTED_CONFIG_PATHS="$checkout" \
      MISE_CEILING_PATHS="$ceiling" mise -C "$workspace/nested" tasks ls --json
    [ "$status" -eq 0 ] || {
      echo "$project: $output" >&2
      return 1
    }
    printf '%s\n' "$output" | jq -e \
      'map(.name) | (index("local-task") != null and index("repository-task") == null)' > /dev/null \
      || {
        echo "Incorrect task isolation: $project_file" >&2
        return 1
      }
  done
}
