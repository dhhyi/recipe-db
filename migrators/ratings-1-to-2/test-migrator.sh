#!/bin/sh
set -eu
export PYTHONDONTWRITEBYTECODE=1

project_root=$(cd "$(dirname "$(realpath "$0")")/../.." && pwd -P)
migrator="$project_root/migrators/ratings-1-to-2"
test_id="recipe-db-ratings-migrator-$$"
image="$test_id"
work="$project_root/.generated/ratings-migrator-test-$$"
image_built=false

cleanup() {
  status=$?
  trap - 0
  if [ "$image_built" = true ]; then
    docker image rm "$image" > /dev/null 2>&1 || status=1
  fi
  if [ "$status" -eq 0 ]; then
    rm -rf "$work" || status=1
  else
    printf 'ratings migration diagnostics retained in %s\n' "$work" >&2
  fi
  exit "$status"
}
trap cleanup 0
trap 'exit 130' 2
trap 'exit 143' 15

if docker image inspect "$image" > /dev/null 2>&1; then
  printf 'Refusing to reuse existing test image: %s\n' "$image" >&2
  exit 1
fi
if docker container inspect "$test_id" > /dev/null 2>&1; then
  printf 'Refusing to reuse existing test container: %s\n' "$test_id" >&2
  exit 1
fi

mkdir -p "$project_root/.generated"
mkdir "$work"
data="$work/data"
mkdir "$data"
docker build --tag "$image" "$migrator"
image_built=true
docker run --rm --name "$test_id" \
  --user "$(id -u):$(id -g)" \
  --network none \
  --mount "type=bind,src=$data,dst=/data" \
  --entrypoint python3 "$image" /test_migration.py --create-fixture /data
docker run --rm --name "$test_id" \
  --user "$(id -u):$(id -g)" \
  --network none \
  --mount "type=bind,src=$data,dst=/data" "$image"
docker run --rm --name "$test_id" \
  --user "$(id -u):$(id -g)" \
  --network none \
  --mount "type=bind,src=$data,dst=/data" \
  --entrypoint python3 "$image" /test_migration.py --verify /data
if docker run --rm --name "$test_id" \
  --user "$(id -u):$(id -g)" \
  --network none \
  --mount "type=bind,src=$data,dst=/data" "$image"; then
  echo "Migration unexpectedly succeeded for version 2" >&2
  exit 1
fi
docker run --rm --name "$test_id" \
  --user "$(id -u):$(id -g)" \
  --network none \
  --env TEST_ROOT=/test-data/test-cases \
  --mount "type=bind,src=$work,dst=/test-data" \
  --entrypoint python3 "$image" /test_migration.py
