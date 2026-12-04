#!/bin/sh
set -eu

project=$1
script_path=$(realpath "$0")
workspace_root=$(cd -- "$(dirname -- "$script_path")/.." && pwd -P)
output=$(realpath -m "$2")
cd "$workspace_root"
task_stdout=$(mktemp "$output.stdout.XXXXXX")
task_stderr=$(mktemp "$output.stderr.XXXXXX")
trap 'rm -f -- "$task_stdout" "$task_stderr"' EXIT
if mise run --raw in-devcontainer "$project" format-check > "$task_stdout" 2> "$task_stderr"; then
  touch "$output"
else
  cat "$task_stdout"
  cat "$task_stderr" >&2
  printf 'PROJECT_FORMAT_UNFORMATTED:%s\n' "$project" >&2
  exit 3
fi
