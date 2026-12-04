#!/bin/sh
set -eu

project=$1
action=$2
case "$action" in
  check | test) ;;
  *)
    echo "Expected check or test action" >&2
    exit 2
    ;;
esac
script_path=$(realpath "$0")
workspace_root=$(cd -- "$(dirname -- "$script_path")/.." && pwd -P)
output=$(realpath -m "$3")
if [ "$#" -gt 3 ]; then
  input=$(realpath "$4")
fi

cd "$workspace_root"
if [ "$#" -gt 3 ]; then
  tar -xf "$input"
fi
task_stdout=$(mktemp "$output.stdout.XXXXXX")
task_stderr=$(mktemp "$output.stderr.XXXXXX")
trap 'rm -f -- "$task_stdout" "$task_stderr"' EXIT
if mise run --raw in-devcontainer "$project" "$action" > "$task_stdout" 2> "$task_stderr"; then
  touch "$output"
else
  status=$?
  cat "$task_stdout"
  cat "$task_stderr" >&2
  exit "$status"
fi
