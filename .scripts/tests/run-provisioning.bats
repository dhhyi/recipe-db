#!/usr/bin/env bats

load test_helper

setup() {
  setup_fixture run-provisioning.sh
  setup_mock_bin
  install_mock devcontainer-docker.sh docker
  install_mock devcontainer-cli.sh devcontainer
  export HOME="$FIXTURE_ROOT/operator home"
  config="$HOME/.config/recipe-db"
  mkdir -p "$config" provisioning
  export CONTAINER_MOUNTS="[{\"Type\":\"bind\",\"Source\":\"$config\",\"Destination\":\"/home/vscode/.config/recipe-db\"}]"
}

@test "operator session mounts a portable private root and opens SSH-agent Bash without loading keys" {
  run sh .scripts/run-provisioning.sh

  [ "$status" -eq 0 ]
  grep -Fx "docker ps -a --filter label=recipe-db.session=operator --filter label=recipe-db.operator-workstation=$(hostname) --filter label=recipe-db.private-config-source=$config --format {{.ID}} {{.State}}" "$MOCK_LOG"
  grep -F "devcontainer up --workspace-folder $FIXTURE_ROOT/provisioning --id-label recipe-db.session=operator --id-label recipe-db.operator-workstation=$(hostname) --id-label recipe-db.private-config-source=$config --id-label recipe-db.operator-invocation=" "$MOCK_LOG"
  grep -F -- "--mount type=bind,source=$config,target=/home/vscode/.config/recipe-db" "$MOCK_LOG"
  grep -Fx "devcontainer exec --container-id started-container --workspace-folder $FIXTURE_ROOT/provisioning ssh-agent bash" "$MOCK_LOG"
  [ "$(tail -n 1 "$MOCK_LOG")" = "docker rm -f started-container" ]
  run -1 grep -E 'ssh-add|flock|docker stop|devcontainer.config_file=' "$MOCK_LOG"
  [ ! -e provisioning/.devcontainer/.lifecycle.lock ]
}

@test "canonical private roots retain their identity through symlinked homes" {
  ln -s "$HOME" "$FIXTURE_ROOT/linked-home"

  run env HOME="$FIXTURE_ROOT/linked-home" sh .scripts/run-provisioning.sh

  [ "$status" -eq 0 ]
  grep -F -- "--filter label=recipe-db.private-config-source=$config" "$MOCK_LOG"
  grep -F -- "--mount type=bind,source=$config,target=" "$MOCK_LOG"
  run -1 grep -F linked-home "$MOCK_LOG"
}

@test "operator automation forwards optional Bash arguments through SSH-agent" {
  run sh .scripts/run-provisioning.sh -c 'printf "%s\n" "a path with spaces"'

  [ "$status" -eq 0 ]
  grep -Fx "devcontainer exec --container-id started-container --workspace-folder $FIXTURE_ROOT/provisioning ssh-agent bash -c printf \"%s\\n\" \"a path with spaces\"" "$MOCK_LOG"
}

@test "running and stopped operator competitors are reported without reuse or removal" {
  for state in running exited; do
    : > "$MOCK_LOG"
    run env OPERATOR_CONTAINERS="existing-operator $state" sh .scripts/run-provisioning.sh

    [ "$status" -eq 1 ]
    [[ "$output" == *"existing-operator $state"* ]]
    [[ "$output" == *"explicitly remove"* ]]
    [ "$(wc -l < "$MOCK_LOG")" -eq 1 ]
    run -1 grep -E 'devcontainer|docker (rm|stop|inspect)' "$MOCK_LOG"
  done
}

@test "operator discovery failure is fatal before startup" {
  run env PS_STATUS=12 sh .scripts/run-provisioning.sh

  [ "$status" -eq 1 ]
  [[ "$output" == *"Failed to query existing operator containers"* ]]
  [ "$(wc -l < "$MOCK_LOG")" -eq 1 ]
}

@test "operator startup refuses missing private configuration and unrepresentable mount paths" {
  for home in "$FIXTURE_ROOT/missing" "$FIXTURE_ROOT/comma,home"; do
    : > "$MOCK_LOG"
    if [[ $home == *,* ]]; then
      mkdir -p "$home/.config/recipe-db"
    fi
    run env HOME="$home" sh .scripts/run-provisioning.sh

    [ "$status" -eq 1 ]
    if [[ $home == *,* ]]; then
      [[ "$output" == *"cannot contain a comma"* ]]
    else
      [[ "$output" == *"Missing private configuration directory"* ]]
    fi
    [ ! -s "$MOCK_LOG" ]
  done
}

@test "operator command failures preserve status and remove only the newly created container" {
  run env EXEC_STATUS=17 RUNNING_CONTAINER=development-container STOPPED_CONTAINER=unrelated-container \
    sh .scripts/run-provisioning.sh

  [ "$status" -eq 17 ]
  [[ "$output" == *"Operator session command failed in container started-container (exit 17)"* ]]
  [ "$(tail -n 1 "$MOCK_LOG")" = "docker rm -f started-container" ]
  run -1 grep -E '(rm|exec).* (development-container|unrelated-container)' "$MOCK_LOG"
}

@test "cleanup failures are actionable and fail even after a successful session" {
  run env CLEANUP_STATUS=9 sh .scripts/run-provisioning.sh

  [ "$status" -eq 1 ]
  [[ "$output" == *"Failed to remove operator container started-container"* ]]
}

@test "startup failures clean their returned container and report the original status" {
  run env UP_STATUS=19 sh .scripts/run-provisioning.sh

  [ "$status" -eq 19 ]
  [[ "$output" == *"Failed to start operator provisioning container"* ]]
  [ "$(tail -n 1 "$MOCK_LOG")" = "docker rm -f started-container" ]
  run -1 grep -F 'devcontainer exec' "$MOCK_LOG"
}

@test "incomplete startup discovers only its own invocation for cleanup" {
  for result in '' 'invalid-json' '{}'; do
    : > "$MOCK_LOG"
    run env UP_JSON="$result" UP_STATUS=20 ORPHAN_CONTAINER=own-partial-container \
      RUNNING_CONTAINER=unrelated-container sh .scripts/run-provisioning.sh

    [ "$status" -eq 20 ]
    invocation=$(grep '^devcontainer up ' "$MOCK_LOG" | sed 's/.*--id-label \(recipe-db.operator-invocation=[^ ]*\).*/\1/')
    grep -Fx "docker ps -a --filter label=$invocation --format {{.ID}}" "$MOCK_LOG"
    [ "$(tail -n 1 "$MOCK_LOG")" = "docker rm -f own-partial-container" ]
    run -1 grep -E 'devcontainer exec|docker rm.*unrelated-container' "$MOCK_LOG"
  done
}

@test "successful startup with no container ID fails and cleans its partial container" {
  run env UP_JSON='{}' ORPHAN_CONTAINER=own-partial-container sh .scripts/run-provisioning.sh

  [ "$status" -eq 1 ]
  [[ "$output" == *"Failed to start"* ]]
  [ "$(tail -n 1 "$MOCK_LOG")" = "docker rm -f own-partial-container" ]
}

@test "Docker Desktop translated bind sources are accepted through the original source label" {
  run env \
    CONTAINER_MOUNTS='[{"Type":"bind","Source":"/run/desktop/mapped-source","Destination":"/home/vscode/.config/recipe-db"}]' \
    CONTAINER_LABELS="{\"recipe-db.private-config-source\":\"$config\"}" \
    sh .scripts/run-provisioning.sh

  [ "$status" -eq 0 ]
  grep -F 'devcontainer exec' "$MOCK_LOG"
}

@test "a label cannot replace a bind mount and a different translated source is rejected" {
  for invalid in missing volume destination source; do
    : > "$MOCK_LOG"
    export CONTAINER_LABELS="{\"recipe-db.private-config-source\":\"$config\"}"
    case $invalid in
      missing) export CONTAINER_MOUNTS='[]' ;;
      volume) export CONTAINER_MOUNTS='[{"Type":"volume","Destination":"/home/vscode/.config/recipe-db"}]' ;;
      destination) export CONTAINER_MOUNTS='[{"Type":"bind","Destination":"/another/path"}]' ;;
      source)
        export CONTAINER_MOUNTS='[{"Type":"bind","Source":"/run/desktop/mapped-source","Destination":"/home/vscode/.config/recipe-db"}]'
        export CONTAINER_LABELS='{"recipe-db.private-config-source":"/another/operator/config"}'
        ;;
    esac

    run sh .scripts/run-provisioning.sh

    [ "$status" -eq 1 ]
    [[ "$output" == *"lacks the expected private configuration bind mount"* ]]
    run -1 grep -F 'devcontainer exec' "$MOCK_LOG"
    [ "$(tail -n 1 "$MOCK_LOG")" = "docker rm -f started-container" ]
  done
}

@test "inspection failure refuses the shell and cleans the new container" {
  run env INSPECT_STATUS=5 sh .scripts/run-provisioning.sh

  [ "$status" -eq 1 ]
  run -1 grep -F 'devcontainer exec' "$MOCK_LOG"
  [ "$(tail -n 1 "$MOCK_LOG")" = "docker rm -f started-container" ]
}
