#!/bin/sh
set -eu
export PYTHONDONTWRITEBYTECODE=1

project_root=$(cd "$(dirname "$(realpath "$0")")/../.." && pwd -P)
migrator="$project_root/migrators/tags-2-to-3"
test_id="recipe-db-tags-migrator-$$"
image="$test_id"
work="$project_root/.generated/tags-migrator-test-$$"
mkdir -p "$project_root/.generated"
mkdir "$work"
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
    printf 'tags migration diagnostics retained in %s\n' "$work" >&2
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

data="$work/data"
mkdir "$data"
. "$project_root/.scripts/lib/project-metadata.sh"
migrator_metadata_to_jsonl "$project_root" "$work/migrators.jsonl"
jq -s -e '
  any(.[]; .directory == "tags-1-to-2" and .service == "tags" and .fromVersion == 1 and .toVersion == 2)
  and any(.[]; .directory == "tags-2-to-3" and .service == "tags" and .fromVersion == 2 and .toVersion == 3)
' "$work/migrators.jsonl" > /dev/null
mise exec -- yq eval-all -e 'select(documentIndex == 1) | .storageVersion == 3' \
  "$project_root/tags/.project.yaml" > /dev/null
python3 "$migrator/test_migration.py" --create-fixture "$data"
image_built=true
docker build --tag "$image" "$migrator"
docker run --rm --name "$test_id" \
  --user "$(id -u):$(id -g)" \
  --network none \
  --mount "type=bind,src=$data,dst=/data" "$image"
python3 "$migrator/test_migration.py" --verify "$data"
if docker run --rm --name "$test_id" \
  --user "$(id -u):$(id -g)" \
  --network none \
  --mount "type=bind,src=$data,dst=/data" "$image"; then
  echo "Migration unexpectedly succeeded for version 3" >&2
  exit 1
fi
python3 "$migrator/test_migration.py" --verify "$data"
docker run --rm --name "$test_id" \
  --user "$(id -u):$(id -g)" \
  --network none \
  --env PYTHONDONTWRITEBYTECODE=1 \
  --mount "type=bind,src=$project_root,dst=/workspace,readonly" \
  --mount "type=bind,src=$work,dst=/workspace/.generated" \
  --workdir /workspace --entrypoint python3 "$image" \
  -m unittest discover -s /workspace/migrators/tags-2-to-3 -p 'test_*.py'
