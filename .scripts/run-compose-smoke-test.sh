#!/usr/bin/env bash
set -Eeuo pipefail

if [[ ${1:-} != --development || $# != 1 ]]; then
  echo "Usage: $0 --development (runs destructive smoke tests against the development stack)" >&2
  exit 2
fi

root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
cd "$root"
compose_config=$(docker compose --profile development config --format json)
if ! jq -e '
  (.services.traefik.ports // [] | any(.target == 3000 and .published == "3000"))
  and (.services["smoke-test"].image | type == "string" and length > 0)
' <<< "$compose_config" > /dev/null; then
  echo "The generated Compose configuration is not the development stack with smoke-test." >&2
  exit 2
fi
image=$(jq -r '.services["smoke-test"].image' <<< "$compose_config")
if ! docker image inspect "$image" > /dev/null 2>&1; then
  echo "The prepared smoke-test image is missing locally: $image." >&2
  exit 1
fi
tokens_file=e2e-test/.secrets/auth-tokens.json
if [[ ! -s $tokens_file ]] || ! owner_token=$(jq -er \
  '.owner | select(type == "string" and length > 0)' "$tokens_file"); then
  echo "Development owner token is missing or invalid; run mise run create-auth-test-fixture." >&2
  exit 1
fi

manifest_directory="$root/smoke-test/target/compose-smoke"
mkdir -p "$manifest_directory"
if [[ -e "$manifest_directory/fixtures.json" || -e "$manifest_directory/write.json" ]]; then
  echo "Smoke manifests already exist in $manifest_directory; retain them for investigation or explicit cleanup." >&2
  exit 1
fi

common=(--profile development run --no-deps --pull never
  --user "$(id -u):$(id -g)"
  -e SMOKE_BASE_URL=http://traefik -e SMOKE_ISOLATION_URL=http://traefik
  -v "$manifest_directory:/manifest")
prefix="recipe-db-compose-smoke-$$"
containers=()
run_smoke() {
  local command=$1
  shift
  local name="$prefix-$command"
  containers+=("$name")
  if [[ $command == read-only ]]; then
    env -u SMOKE_OWNER_TOKEN docker compose "${common[@]}" --name "$name" \
      smoke-test "$command" "$@"
  else
    export SMOKE_OWNER_TOKEN="$owner_token"
    docker compose "${common[@]}" --name "$name" -e SMOKE_OWNER_TOKEN \
      smoke-test "$command" "$@"
    unset SMOKE_OWNER_TOKEN
  fi
}

run_smoke seed --manifest /manifest/fixtures.json
run_smoke read-only --manifest /manifest/fixtures.json
run_smoke read-write --manifest /manifest/write.json
run_smoke unseed --manifest /manifest/fixtures.json
docker rm "${containers[@]}" > /dev/null
rm -f -- "$manifest_directory/fixtures.json"
