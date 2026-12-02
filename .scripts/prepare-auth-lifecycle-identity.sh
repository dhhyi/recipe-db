#!/usr/bin/env bash
set -euo pipefail

if (($# != 1)); then
  echo "usage: prepare-auth-lifecycle-identity.sh output" >&2
  exit 2
fi

platform=$(docker info --format '{{.OSType}}/{{.Architecture}}')
case "$platform" in
  linux/aarch64) platform=linux/arm64 ;;
  linux/x86_64) platform=linux/amd64 ;;
esac
if [[ "$platform" != linux/* ]]; then
  printf 'Unsupported authentication lifecycle platform: %s\n' "$platform" >&2
  exit 1
fi

browse=$(docker image inspect ghcr.io/dhhyi/recipe-db-browse:latest --format '{{json .}}')
graphql=$(docker image inspect ghcr.io/dhhyi/recipe-db-graphql:latest --format '{{json .}}')
mkdir -p "$(dirname "$1")"
temporary=$(mktemp "${1}.tmp.XXXXXX")
trap 'rm -f "$temporary"' EXIT
jq -en --arg platform "$platform" --argjson browse "$browse" --argjson graphql "$graphql" '
  [$browse, $graphql] as $images
  | if all($images[]; (.Id | type == "string" and test("^sha256:[0-9a-f]{64}$"))
      and (.Os + "/" + .Architecture == $platform))
    then {platform:$platform, images:[
      {name:"browse", digest:$browse.Id}, {name:"graphql", digest:$graphql.Id}
    ]}
    else error("application image ID or platform is invalid")
    end
' > "$temporary"
mv "$temporary" "$1"
