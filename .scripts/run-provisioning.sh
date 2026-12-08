#!/bin/sh
set -eu

project_root=$(cd "$(dirname "$0")/.." && pwd -P)
project_dir=$project_root/provisioning
if [ "$#" -ne 0 ]; then
  echo "Usage: mise run --raw provisioning (opens SSH-agent Bash; load keys explicitly with ssh-add)" >&2
  exit 1
fi
if [ -z "${HOME:-}" ] || [ ! -d "$HOME/.config/recipe-db" ]; then
  echo "Missing private configuration directory: ~/.config/recipe-db; prepare operator configuration before starting provisioning" >&2
  exit 1
fi
private_config_dir=$(cd "$HOME/.config/recipe-db" && pwd -P)
case $private_config_dir in
  *,*)
    echo "The provisioning configuration path cannot contain a comma" >&2
    exit 1
    ;;
esac
workstation=$(hostname)
session_label=recipe-db.session=operator
workstation_label=recipe-db.operator-workstation=$workstation
source_label=recipe-db.private-config-source=$private_config_dir
if ! containers=$(docker ps -a --filter "label=$session_label" \
  --filter "label=$workstation_label" --filter "label=$source_label" \
  --format '{{.ID}} {{.State}}'); then
  echo "Failed to query existing operator containers; provisioning was not started" >&2
  exit 1
fi
if [ -n "$containers" ]; then
  printf 'Existing operator container(s) (ID STATE):\n%s\n' "$containers" >&2
  echo "Exit the existing session or inspect and explicitly remove its container before retrying; no containers were changed" >&2
  exit 1
fi

# The per-invocation identity prevents devcontainer up from reusing a racing session.
invocation_label=recipe-db.operator-invocation=$workstation-$$-$(date +%s)
container_id=
# shellcheck disable=SC2329 # Invoked by the EXIT trap.
cleanup() {
  status=$?
  trap - EXIT
  if [ -z "$container_id" ]; then
    # Startup can fail after Docker creates a container but before the CLI returns its ID.
    if ! container_id=$(docker ps -a --filter "label=$invocation_label" --format '{{.ID}}'); then
      echo "Failed to find the operator container after startup failure; inspect Docker label $invocation_label" >&2
      exit 1
    fi
  fi
  if [ -n "$container_id" ]; then
    echo "Removing operator container $container_id" >&2
    if ! docker rm -f "$container_id" >&2; then
      echo "Failed to remove operator container $container_id; inspect and remove it explicitly before retrying" >&2
      status=1
    fi
  fi
  exit "$status"
}
trap 'cleanup' EXIT
trap 'exit 129' 1
trap 'exit 130' 2
trap 'exit 131' 3
trap 'exit 143' 15

echo "Starting disposable operator provisioning container" >&2
startup_status=0
container_result=$(devcontainer up --workspace-folder "$project_dir" \
  --id-label "$session_label" --id-label "$workstation_label" \
  --id-label "$source_label" --id-label "$invocation_label" \
  --mount "type=bind,source=$private_config_dir,target=/home/vscode/.config/recipe-db") || startup_status=$?
container_id=$(printf '%s\n' "$container_result" | jq -er '.containerId // empty') || container_id=
if [ "$startup_status" -ne 0 ] || [ -z "$container_id" ]; then
  echo "Failed to start operator provisioning container" >&2
  [ "$startup_status" -ne 0 ] || startup_status=1
  exit "$startup_status"
fi

# Docker Desktop may translate bind sources; retain the requested path as a label.
if ! docker inspect "$container_id" | jq -e --arg source "$private_config_dir" '
  .[0] | .Config.Labels["recipe-db.private-config-source"] as $requested_source |
  any(.Mounts[]?;
    .Type == "bind" and .Destination == "/home/vscode/.config/recipe-db"
    and (.Source == $source or $requested_source == $source))
' > /dev/null; then
  echo "Operator container $container_id lacks the expected private configuration bind mount" >&2
  exit 1
fi
echo "Opening SSH-agent Bash in operator container $container_id; load keys explicitly with ssh-add" >&2
command_status=0
devcontainer exec --container-id "$container_id" --workspace-folder "$project_dir" \
  ssh-agent bash || command_status=$?
if [ "$command_status" -ne 0 ]; then
  echo "Operator session command failed in container $container_id (exit $command_status)" >&2
fi
exit "$command_status"
