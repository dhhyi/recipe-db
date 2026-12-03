#!/usr/bin/env bats
# shellcheck disable=SC2030,SC2031

load test_helper

setup() {
  setup_fixture generate-production-build-metadata.sh
  mkdir -p .scripts/lib
  cp "$BATS_TEST_DIRNAME/../lib/project-metadata.sh" .scripts/lib/
  cp "$BATS_TEST_DIRNAME/../lib/release-validation.sh" .scripts/lib/
  cp "$BATS_TEST_DIRNAME/../migrator-manifest.schema.json" .scripts/
  cp "$BATS_TEST_DIRNAME/../create-production-release-inventory.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../validate-production-release.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../validate-production-image-index.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../check-production-release.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../publish-production-release.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../publish-production-github-release.sh" .scripts/
  cp "$BATS_TEST_DIRNAME/../smoke-production-image.sh" .scripts/
  use_mise_tools
  unset BUILD_CACHE_MODE PR_NUMBER
  setup_mock_bin
  printf '%s\n' '[env]' '_.path = ["bin"]' > mise.local.toml
  export MISE_TRUSTED_CONFIG_PATHS="$FIXTURE_ROOT:$BATS_TEST_DIRNAME/../.."
  printf '%s\n' '{"repository":"github:dhhyi/recipe-db"}' > package.json

  for project in backend api frontend test job static; do
    mkdir -p "$project"
    case "$project" in
      api)
        cat > "$project/.project.yaml" << 'EOF'
devcontainer:
  build:
    args:
      VERSION: 7
---
category: api
dockerContext: .
EOF
        ;;
      *)
        cat > "$project/.project.yaml" << EOF
devcontainer: {}
---
category: $project
EOF
        ;;
    esac
  done
  mkdir authoritative
  cat > authoritative/.project.yaml << 'EOF'
devcontainer: {}
---
category: test
backupRole: authoritative-read-only
storageVersion: 1
EOF
  REVISION=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  export REVISION
}

write_valid_migrator() {
  mkdir -p migrators/images-copy
  cat > migrators/images-copy/migration.json << 'EOF'
{
  "service": "authoritative",
  "fromVersion": 1,
  "toVersion": 2,
  "timeoutSeconds": 300
}
EOF
  printf '%s\n' 'FROM scratch' > migrators/images-copy/Dockerfile
}

write_valid_release() {
  jq -n --arg revision "$REVISION" '
    {
      schemaVersion: 1,
      revision: $revision,
      images: {
        api: "ghcr.io/dhhyi/recipe-db-api@sha256:" + ("a" * 64),
        backend: "ghcr.io/dhhyi/recipe-db-backend@sha256:" + ("b" * 64),
        frontend: "ghcr.io/dhhyi/recipe-db-frontend@sha256:" + ("c" * 64)
      }
    }
  ' > release.json
}

write_valid_release_v2() {
  write_valid_release
  jq \
    --arg revision "$REVISION" \
    '.schemaVersion = 2
     | .migrations = [{
         service: "authoritative",
         fromVersion: 1,
         toVersion: 2,
         timeoutSeconds: 300,
         image: "ghcr.io/dhhyi/recipe-db-migrator-images-copy@sha256:" + ("d" * 64)
       }]' \
    release.json > release-v2.json
}

write_valid_release_v3() {
  write_valid_release
  jq '.schemaVersion = 3 | .migrations = [] |
    .smokeTest = "ghcr.io/dhhyi/recipe-db-smoke-test@sha256:" + ("f" * 64)' \
    release.json > release-v3.json
}

mock_public_image_verification() {
  cat > index.json << 'EOF'
{
  "schemaVersion": 2,
  "manifests": [
    {"platform":{"os":"linux","architecture":"amd64"},"digest":"sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"},
    {"platform":{"os":"linux","architecture":"arm64"},"digest":"sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"},
    {"platform":{"os":"unknown","architecture":"unknown"}}
  ]
}
EOF
  export MOCK_INDEX="$FIXTURE_ROOT/index.json"
  cat > bin/docker << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_LOG"
case "$*" in
  "buildx imagetools inspect --raw "*)
    case "$*" in *recipe-db-smoke-test@*) [ "${MOCK_SMOKE_INSPECT_FAIL:-0}" != 1 ] || exit 1 ;; esac
    cat "$MOCK_INDEX"
    ;;
  "pull --platform "*)
    case "$*" in *recipe-db-smoke-test@*) [ "${MOCK_SMOKE_PULL_FAIL:-0}" != 1 ] || exit 1 ;; esac
    exit 0
    ;;
  *'image inspect --format {{ index .Config.Labels "org.opencontainers.image.revision" }} '*)
    case "$*" in *recipe-db-smoke-test@*) printf '%s\n' "${MOCK_SMOKE_REVISION:-$REVISION}"; exit 0 ;; esac
    printf '%s\n' "$REVISION"
    ;;
  *'image inspect --format {{ index .Config.Labels "org.opencontainers.image.source" }} '*)
    printf '%s\n' 'https://github.com/dhhyi/recipe-db'
    ;;
  *'image inspect --format {{ index .Config.Labels "org.opencontainers.image.kind" }} '*)
    printf '%s\n' migrator
    ;;
  *'image inspect --format {{ index .Config.Labels "io.dhhyi.recipe-db.migration.service" }} '*)
    printf '%s\n' "${MOCK_MIGRATION_SERVICE:-authoritative}"
    ;;
  *'image inspect --format {{ index .Config.Labels "io.dhhyi.recipe-db.migration.from-version" }} '*)
    printf '%s\n' "${MOCK_MIGRATION_FROM_VERSION:-1}"
    ;;
  *'image inspect --format {{ index .Config.Labels "io.dhhyi.recipe-db.migration.to-version" }} '*)
    printf '%s\n' "${MOCK_MIGRATION_TO_VERSION:-2}"
    ;;
  *) exit 1 ;;
esac
EOF
  chmod +x bin/docker
}

@test "build metadata selects application categories and preserves build inputs" {
  run sh .scripts/generate-production-build-metadata.sh "$REVISION" linux/arm64 metadata.json true

  [ "$status" -eq 0 ]
  jq -e --arg revision "$REVISION" '
    (.target | keys | sort) == ["api", "backend", "frontend"]
    and .target.api.context == "."
    and .target.api.dockerfile == "api/Dockerfile"
    and .target.api.args.VERSION == "7"
    and .target.api.tags == ["ghcr.io/dhhyi/recipe-db-api:sha-" + $revision + "-arm64"]
    and .target.api.platforms == ["linux/arm64"]
    and .target.api["cache-from"] == ["type=registry,ref=ghcr.io/dhhyi/recipe-db-api-cache-arm64"]
    and .target.api["cache-to"] == ["type=registry,mode=max,ignore-error=true,ref=ghcr.io/dhhyi/recipe-db-api-cache-arm64"]
    and .target.api.labels["org.opencontainers.image.revision"] == $revision
    and .target.api.labels["org.opencontainers.image.source"] == "https://github.com/dhhyi/recipe-db"
  ' metadata.json
}

@test "build metadata omits cache writes for validation builds" {
  run sh .scripts/generate-production-build-metadata.sh "$REVISION" linux/amd64 metadata.json

  [ "$status" -eq 0 ]
  jq -e '
    all(.target[]; has("cache-to") | not)
    and .target.backend.platforms == ["linux/amd64"]
    and .target.backend["cache-from"] == ["type=registry,ref=ghcr.io/dhhyi/recipe-db-backend-cache"]
  ' metadata.json
}

@test "build metadata includes the smoke verifier as a non-deployed job for both platforms" {
  mkdir smoke-test
  cat > smoke-test/.project.yaml << 'EOF'
devcontainer: {}
---
category: job
EOF

  for architecture in amd64 arm64; do
    run env BUILD_CACHE_MODE=pr PR_NUMBER=42 \
      sh .scripts/generate-production-build-metadata.sh "$REVISION" "linux/$architecture" metadata.json false
    [ "$status" -eq 0 ]
    jq -e --arg revision "$REVISION" --arg architecture "$architecture" '
      .target["smoke-test"] as $smoke
      | (.group.default.targets | index("smoke-test")) != null
      and $smoke.context == "smoke-test"
      and $smoke.dockerfile == "Dockerfile"
      and $smoke.args == {}
      and $smoke.tags == ["ghcr.io/dhhyi/recipe-db-smoke-test:sha-" + $revision + "-" + $architecture]
      and $smoke.platforms == ["linux/" + $architecture]
      and $smoke.labels["org.opencontainers.image.revision"] == $revision
      and $smoke.labels["org.opencontainers.image.source"] == "https://github.com/dhhyi/recipe-db"
      and $smoke["cache-to"] == ["type=gha,mode=max,ignore-error=true,scope=pr-42-smoke-test-" + $architecture]
    ' metadata.json
  done

  sed -i 's/category: job/category: backend/' smoke-test/.project.yaml
  run --separate-stderr sh .scripts/generate-production-build-metadata.sh "$REVISION" linux/amd64 metadata.json false
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"smoke-test must be a job project"* ]]
}

@test "pull-request application builds use scoped Actions caches without GHCR writes" {
  write_valid_migrator

  run env BUILD_CACHE_MODE=pr PR_NUMBER=42 \
    sh .scripts/generate-production-build-metadata.sh "$REVISION" linux/arm64 metadata.json false

  [ "$status" -eq 0 ]
  jq -e '
    all(.target | to_entries[] | select(.key != "migrator-images-copy");
      . as $target
      | $target.value["cache-from"] == [
          "type=registry,ref=ghcr.io/dhhyi/recipe-db-" + $target.key + "-cache-arm64",
          "type=gha,scope=pr-42-" + $target.key + "-arm64"
        ]
      and $target.value["cache-to"] == [
          "type=gha,mode=max,ignore-error=true,scope=pr-42-" + $target.key + "-arm64"
        ]
    )
    and .target["migrator-images-copy"]["cache-from"] == [
      "type=registry,ref=ghcr.io/dhhyi/recipe-db-migrator-images-copy-cache-arm64"
    ]
    and (.target["migrator-images-copy"] | has("cache-to") | not)
    and all(.target | to_entries[] | select(.key != "migrator-images-copy") | .value["cache-to"][];
      startswith("type=gha,") and (startswith("type=registry,") | not)
    )
  ' metadata.json
}

@test "build metadata discovers standalone migrators from an explicit root" {
  MIGRATOR_ROOT="$BATS_TEST_TMPDIR/migrator-root"
  mkdir -p "$MIGRATOR_ROOT/.scripts" "$MIGRATOR_ROOT/authoritative" "$MIGRATOR_ROOT/migrators/images-copy"
  cp "$BATS_TEST_DIRNAME/../migrator-manifest.schema.json" "$MIGRATOR_ROOT/.scripts/"
  printf '%s\n' '{"repository":"github:dhhyi/recipe-db"}' > "$MIGRATOR_ROOT/package.json"
  cat > "$MIGRATOR_ROOT/authoritative/.project.yaml" << 'EOF'
devcontainer: {}
---
backupRole: authoritative-read-only
storageVersion: 1
EOF
  cat > "$MIGRATOR_ROOT/migrators/images-copy/migration.json" << 'EOF'
{
  "service": "authoritative",
  "fromVersion": 1,
  "toVersion": 2,
  "timeoutSeconds": 300
}
EOF
  printf '%s\n' 'FROM scratch' > "$MIGRATOR_ROOT/migrators/images-copy/Dockerfile"

  run sh .scripts/generate-production-build-metadata.sh "$REVISION" linux/arm64 metadata.json true "$MIGRATOR_ROOT"

  [ "$status" -eq 0 ]
  jq -e --arg revision "$REVISION" --arg context "$MIGRATOR_ROOT/migrators/images-copy" '
    (.target | keys) == ["migrator-images-copy"]
    and .target["migrator-images-copy"].context == $context
    and .target["migrator-images-copy"].dockerfile == "Dockerfile"
    and .target["migrator-images-copy"].tags == ["ghcr.io/dhhyi/recipe-db-migrator-images-copy:sha-" + $revision + "-arm64"]
    and .target["migrator-images-copy"].platforms == ["linux/arm64"]
    and .target["migrator-images-copy"].labels["org.opencontainers.image.revision"] == $revision
    and .target["migrator-images-copy"].labels["org.opencontainers.image.source"] == "https://github.com/dhhyi/recipe-db"
    and .target["migrator-images-copy"].labels["org.opencontainers.image.kind"] == "migrator"
    and .target["migrator-images-copy"].labels["io.dhhyi.recipe-db.migration.service"] == "authoritative"
    and .target["migrator-images-copy"].labels["io.dhhyi.recipe-db.migration.from-version"] == "1"
    and .target["migrator-images-copy"].labels["io.dhhyi.recipe-db.migration.to-version"] == "2"
    and .target["migrator-images-copy"]["cache-to"] == ["type=registry,mode=max,ignore-error=true,ref=ghcr.io/dhhyi/recipe-db-migrator-images-copy-cache-arm64"]
  ' metadata.json
}

@test "build metadata allows migrators for versioned cleanup participants" {
  mkdir cleanup
  cat > cleanup/.project.yaml << 'EOF'
devcontainer: {}
---
category: backend
backupRole: cleanup-participant
storageVersion: 1
EOF
  mkdir -p migrators/tags-1-to-2
  cat > migrators/tags-1-to-2/migration.json << 'EOF'
{
  "service": "cleanup",
  "fromVersion": 1,
  "toVersion": 2,
  "timeoutSeconds": 300
}
EOF
  printf '%s\n' 'FROM scratch' > migrators/tags-1-to-2/Dockerfile

  run sh .scripts/generate-production-build-metadata.sh "$REVISION" linux/amd64 metadata.json false

  [ "$status" -eq 0 ]
  jq -e '
    .target["migrator-tags-1-to-2"].labels["io.dhhyi.recipe-db.migration.service"] == "cleanup"
    and .target["migrator-tags-1-to-2"].labels["io.dhhyi.recipe-db.migration.from-version"] == "1"
    and .target["migrator-tags-1-to-2"].labels["io.dhhyi.recipe-db.migration.to-version"] == "2"
  ' metadata.json
}

@test "migrator discovery rejects unsafe paths, invalid manifests, owners and duplicate transitions" {
  mkdir -p migrators/Unsafe
  printf '%s\n' '{}' > migrators/Unsafe/migration.json
  printf '%s\n' 'FROM scratch' > migrators/Unsafe/Dockerfile

  run --separate-stderr sh .scripts/generate-production-build-metadata.sh "$REVISION" linux/amd64 metadata.json false "$FIXTURE_ROOT"

  [ "$status" -eq 1 ]
  [[ "$stderr" == *"unsafe migrator directory name"* ]]

  rm -rf migrators
  write_valid_migrator
  rm migrators/images-copy/Dockerfile
  run --separate-stderr sh .scripts/generate-production-build-metadata.sh "$REVISION" linux/amd64 metadata.json false "$FIXTURE_ROOT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"regular sibling Dockerfile"* ]]
  printf '%s\n' 'FROM scratch' > migrators/images-copy/Dockerfile
  jq '.extra = true' migrators/images-copy/migration.json > invalid.json
  mv invalid.json migrators/images-copy/migration.json
  run --separate-stderr sh .scripts/generate-production-build-metadata.sh "$REVISION" linux/amd64 metadata.json false "$FIXTURE_ROOT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"invalid migrator manifest schema"* ]]

  write_valid_migrator
  jq '.service = "missing"' migrators/images-copy/migration.json > invalid.json
  mv invalid.json migrators/images-copy/migration.json
  run --separate-stderr sh .scripts/generate-production-build-metadata.sh "$REVISION" linux/amd64 metadata.json false "$FIXTURE_ROOT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"not a versioned storage owner"* ]]

  jq '.service = "authoritative" | .fromVersion = 1 | .toVersion = 3' migrators/images-copy/migration.json > invalid.json
  mv invalid.json migrators/images-copy/migration.json
  run --separate-stderr sh .scripts/generate-production-build-metadata.sh "$REVISION" linux/amd64 metadata.json false "$FIXTURE_ROOT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"advance exactly one storage version"* ]]

  jq '.service = "authoritative" | .fromVersion = 2 | .toVersion = 3' migrators/images-copy/migration.json > invalid.json
  mv invalid.json migrators/images-copy/migration.json
  mkdir -p migrators/another-copy
  cp migrators/images-copy/migration.json migrators/another-copy/migration.json
  cp migrators/images-copy/Dockerfile migrators/another-copy/Dockerfile
  run --separate-stderr sh .scripts/generate-production-build-metadata.sh "$REVISION" linux/amd64 metadata.json false "$FIXTURE_ROOT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"duplicate service/version transition"* ]]
}

@test "release validation accepts the complete category-derived inventory" {
  write_valid_release

  run sh .scripts/validate-production-release.sh release.json "$REVISION"

  [ "$status" -eq 0 ]
}

@test "release validation accepts schema 2 migration inventory derived from manifests" {
  write_valid_migrator
  write_valid_release_v2

  run sh .scripts/validate-production-release.sh release-v2.json "$REVISION" "$FIXTURE_ROOT"

  [ "$status" -eq 0 ]
}

@test "release validation accepts schema 2 inventories with no migrators" {
  write_valid_release
  jq '.schemaVersion = 2 | .migrations = []' release.json > release-v2.json

  run sh .scripts/validate-production-release.sh release-v2.json "$REVISION" "$FIXTURE_ROOT"

  [ "$status" -eq 0 ]
}

@test "release validation requires a strictly pinned verifier in schema 3" {
  write_valid_release_v3
  run sh .scripts/validate-production-release.sh release-v3.json "$REVISION" "$FIXTURE_ROOT"
  [ "$status" -eq 0 ]

  for expression in \
    'del(.smokeTest)' \
    '.smokeTest = null' \
    '.smokeTest = 42' \
    '.smokeTest = "ghcr.io/dhhyi/recipe-db-smoke-test:latest"' \
    '.smokeTest = "ghcr.io/other/recipe-db-smoke-test@sha256:" + ("f" * 64)' \
    '.smokeTest = "ghcr.io/dhhyi/recipe-db-smoke-test@sha256:" + ("F" * 64)' \
    '.smokeTest += "\n"'; do
    jq "$expression" release-v3.json > invalid.json
    run --separate-stderr sh .scripts/validate-production-release.sh invalid.json "$REVISION" "$FIXTURE_ROOT"
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"immutable smokeTest image"* ]]
  done
  jq '.schemaVersion = 2' release-v3.json > invalid.json
  run --separate-stderr sh .scripts/validate-production-release.sh invalid.json "$REVISION" "$FIXTURE_ROOT"
  [ "$status" -eq 1 ]
}

@test "release validation rejects mismatched schema 2 migration inventory" {
  write_valid_migrator
  write_valid_release_v2
  jq '.migrations[0].timeoutSeconds = 301' release-v2.json > invalid.json

  run --separate-stderr sh .scripts/validate-production-release.sh invalid.json "$REVISION" "$FIXTURE_ROOT"

  [ "$status" -eq 1 ]
  [[ "$stderr" == *"migrations do not match validated migrator manifests"* ]]
  jq '.schemaVersion = 3 | .smokeTest = "ghcr.io/dhhyi/recipe-db-smoke-test@sha256:" + ("f" * 64)' invalid.json > invalid-v3.json
  run --separate-stderr sh .scripts/validate-production-release.sh invalid-v3.json "$REVISION" "$FIXTURE_ROOT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"migrations do not match validated migrator manifests"* ]]
}

@test "inventory generation publishes schema 3 verifier and deterministic migration entries" {
  write_valid_migrator
  cat > bin/oras << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_LOG"
case "$*" in
  *recipe-db-migrator-*) printf '%s\n' '{"digest":"sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"}' ;;
  *recipe-db-smoke-test*) printf '%s\n' '{"digest":"sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"}' ;;
  *) printf '%s\n' '{"digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}' ;;
esac
EOF
  chmod +x bin/oras

  run sh .scripts/create-production-release-inventory.sh "$REVISION" generated.json "$FIXTURE_ROOT"

  [ "$status" -eq 0 ]
  grep -Fx "manifest fetch --descriptor ghcr.io/dhhyi/recipe-db-smoke-test:sha-$REVISION" "$MOCK_LOG"
  jq -e --arg revision "$REVISION" '
    .schemaVersion == 3
    and .revision == $revision
    and .smokeTest == "ghcr.io/dhhyi/recipe-db-smoke-test@sha256:" + ("f" * 64)
    and (.migrations == [{
      service: "authoritative",
      fromVersion: 1,
      toVersion: 2,
      timeoutSeconds: 300,
      image: "ghcr.io/dhhyi/recipe-db-migrator-images-copy@sha256:" + ("d" * 64)
    }])
    and (.images | keys | sort) == ["api", "backend", "frontend"]
  ' generated.json
}

@test "inventory generation emits an empty migrations array when no migrators exist" {
  cat > bin/oras << 'EOF'
#!/bin/sh
printf '%s\n' '{"digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}'
EOF
  chmod +x bin/oras

  run sh .scripts/create-production-release-inventory.sh "$REVISION" generated.json "$FIXTURE_ROOT"

  [ "$status" -eq 0 ]
  jq -e '.schemaVersion == 3 and .migrations == []' generated.json
}

@test "inventory generation fails instead of omitting an unavailable or malformed verifier" {
  cat > bin/oras << 'EOF'
#!/bin/sh
case "$*" in
  *recipe-db-smoke-test*) [ "${INVALID_DESCRIPTOR:-0}" = 1 ] && { echo '{"digest":"sha256:bad"}'; exit 0; }; exit 1 ;;
  *) echo '{"digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}' ;;
esac
EOF
  chmod +x bin/oras
  run --separate-stderr sh .scripts/create-production-release-inventory.sh "$REVISION" generated.json "$FIXTURE_ROOT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"could not inspect published smoke-test image"* ]]
  [ ! -e generated.json ]
  export INVALID_DESCRIPTOR=1
  run --separate-stderr sh .scripts/create-production-release-inventory.sh "$REVISION" generated.json "$FIXTURE_ROOT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"invalid smoke-test image digest"* ]]
  [ ! -e generated.json ]
}

@test "release validation rejects unsupported schema versions" {
  write_valid_release
  jq '.schemaVersion = 4' release.json > invalid.json

  run --separate-stderr sh .scripts/validate-production-release.sh invalid.json "$REVISION"

  [ "$status" -eq 1 ]
  [[ "$stderr" == *"unsupported release schemaVersion: 4"* ]]
}

@test "release validation rejects missing category-selected images" {
  write_valid_release
  jq 'del(.images.frontend)' release.json > invalid.json

  run --separate-stderr sh .scripts/validate-production-release.sh invalid.json "$REVISION"

  [ "$status" -eq 1 ]
  [[ "$stderr" == *"membership does not match"* ]]
}

@test "release validation rejects changed project categories" {
  write_valid_release
  sed -i 's/category: frontend/category: static/' frontend/.project.yaml

  run --separate-stderr sh .scripts/validate-production-release.sh release.json "$REVISION"

  [ "$status" -eq 1 ]
  [[ "$stderr" == *"membership does not match"* ]]
}

@test "release validation rejects mutable or malformed image references" {
  write_valid_release
  jq '.images.backend = "ghcr.io/dhhyi/recipe-db-backend:latest"' release.json > invalid.json

  run --separate-stderr sh .scripts/validate-production-release.sh invalid.json "$REVISION"

  [ "$status" -eq 1 ]
  [[ "$stderr" == *"immutable sha256 digest"* ]]
}

@test "release validation rejects a revision different from the requested commit" {
  write_valid_release
  jq '.revision = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"' release.json > invalid.json

  run --separate-stderr sh .scripts/validate-production-release.sh invalid.json "$REVISION"

  [ "$status" -eq 1 ]
  [[ "$stderr" == *"requested revision"* ]]
}

@test "release validation rejects abbreviated revision arguments" {
  write_valid_release

  run --separate-stderr sh .scripts/validate-production-release.sh release.json aaaaaaaa

  [ "$status" -eq 1 ]
  [[ "$stderr" == *"full 40-character"* ]]
}

@test "index validation accepts required platforms and ignores attestation descriptors" {
  cat > index.json << 'EOF'
{
  "schemaVersion": 2,
  "manifests": [
    {"platform":{"os":"linux","architecture":"amd64"}},
    {"platform":{"os":"linux","architecture":"arm64"}},
    {"platform":{"os":"unknown","architecture":"unknown"}}
  ]
}
EOF

  run sh .scripts/validate-production-image-index.sh index.json

  [ "$status" -eq 0 ]
}

@test "index validation rejects an incomplete platform set" {
  cat > index.json << 'EOF'
{
  "schemaVersion": 2,
  "manifests": [
    {"platform":{"os":"linux","architecture":"amd64"}},
    {"platform":{"os":"unknown","architecture":"unknown"}}
  ]
}
EOF

  run --separate-stderr sh .scripts/validate-production-image-index.sh index.json

  [ "$status" -eq 1 ]
  [[ "$stderr" == *"linux/amd64 and linux/arm64"* ]]
}

@test "release lookup treats a missing OCI tag as absent" {
  cat > bin/oras << 'EOF'
#!/bin/sh
echo 'Error: response status code 404: MANIFEST_UNKNOWN' >&2
exit 1
EOF
  chmod +x bin/oras

  run sh .scripts/check-production-release.sh "$REVISION"

  [ "$status" -eq 0 ]
  [ "$output" = absent ]
}

@test "release lookup does not treat registry access errors as absence" {
  cat > bin/oras << 'EOF'
#!/bin/sh
echo 'Error: response status code 401: UNAUTHORIZED' >&2
exit 1
EOF
  chmod +x bin/oras

  run --separate-stderr sh .scripts/check-production-release.sh "$REVISION"

  [ "$status" -eq 1 ]
  [[ "$stderr" == *"401: UNAUTHORIZED"* ]]
  [[ "$stderr" == *"could not check existing release inventory"* ]]
}

@test "release lookup treats the ORAS missing reference response as absent" {
  cat > bin/oras << 'EOF'
#!/bin/sh
printf 'Error response from registry: failed to find "%s": %s: not found\n' "$4" "$4" >&2
exit 1
EOF
  chmod +x bin/oras

  run sh .scripts/check-production-release.sh "$REVISION"

  [ "$status" -eq 0 ]
  [ "$output" = absent ]
}

@test "release lookup does not treat transport or local not found errors as absence" {
  cat > bin/oras << 'EOF'
#!/bin/sh
printf '%s\n' "$ORAS_ERROR" >&2
exit 1
EOF
  chmod +x bin/oras

  for error in \
    'Error response from registry: failed to find "ghcr.io/dhhyi/recipe-db-releases:sha-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa": dial tcp: lookup ghcr.io: no such host' \
    'Error: credential helper: executable file not found' \
    'Error response from registry: failed to find "another-reference": another-reference: not found'; do
    export ORAS_ERROR="$error"

    run --separate-stderr sh .scripts/check-production-release.sh "$REVISION"

    [ "$status" -eq 1 ]
    [[ "$stderr" == *"$error"* ]]
    [[ "$stderr" == *"could not check existing release inventory"* ]]
  done
}

@test "release lookup verifies an existing artifact with anonymous ORAS credentials" {
  write_valid_release_v3
  mock_public_image_verification
  export MOCK_RELEASE="$FIXTURE_ROOT/release-v3.json"
  export MOCK_ARTIFACT="$FIXTURE_ROOT/artifact.json"
  jq -n --arg revision "$REVISION" '{
    artifactType: "application/vnd.dhhyi.recipe-db.release.v1+json",
    annotations: {
      "org.opencontainers.image.source": "https://github.com/dhhyi/recipe-db",
      "org.opencontainers.image.revision": $revision
    },
    layers: [{mediaType: "application/json"}]
  }' > "$MOCK_ARTIFACT"
  cat > bin/oras << 'EOF'
#!/bin/sh
set -eu
case "$*" in
  "manifest fetch --descriptor "*)
    printf '%s\n' '{"digest":"sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"}'
    ;;
  "manifest fetch "*)
    [ "$(cat "$DOCKER_CONFIG/config.json")" = '{}' ]
    [ -d "$HOME" ]
    cat "$MOCK_ARTIFACT"
    ;;
  "pull "*)
    [ "$(cat "$DOCKER_CONFIG/config.json")" = '{}' ]
    [ -d "$HOME" ]
    cp "$MOCK_RELEASE" "$4/release.json"
    ;;
  *) exit 99 ;;
esac
EOF
  chmod +x bin/oras

  export MOCK_SMOKE_INSPECT_FAIL=1
  run --separate-stderr sh .scripts/check-production-release.sh "$REVISION" verified.json
  [ "$status" -ne 0 ]
  [[ "$stderr" == *"could not anonymously inspect ghcr.io/dhhyi/recipe-db-smoke-test"* ]]
  [ ! -e verified.json ]
  unset MOCK_SMOKE_INSPECT_FAIL
  run --separate-stderr sh .scripts/check-production-release.sh "$REVISION" verified.json

  [ "$status" -eq 0 ]
  [ "$output" = found:sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd ]
  [[ "$stderr" == *"Verified anonymous release artifact"* ]]
  cmp release-v3.json verified.json
}

@test "rerunning a completed release reuses its inventory without pushing" {
  write_valid_release
  mock_public_image_verification
  cat > .scripts/check-production-release.sh << 'EOF'
#!/bin/sh
cp release.json "$2"
echo found:sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd
EOF
  cat > bin/oras << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_LOG"
exit 99
EOF
  chmod +x bin/oras

  run sh .scripts/publish-production-release.sh release.json "$REVISION"

  [ "$status" -eq 0 ]
  [[ "$output" == *"Reusing release inventory:"* ]]
  run grep -q '^push ' "$MOCK_LOG"
  [ "$status" -eq 1 ]
}

@test "publication refuses a new legacy inventory without a verifier" {
  write_valid_release
  mock_public_image_verification
  cat > .scripts/check-production-release.sh << 'EOF'
#!/bin/sh
echo absent
EOF
  cat > bin/oras << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_LOG"
exit 99
EOF
  chmod +x bin/oras
  run --separate-stderr sh .scripts/publish-production-release.sh release.json "$REVISION"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"new release inventories must include a schemaVersion 3 smokeTest"* ]]
  run grep -q '^push ' "$MOCK_LOG"
  [ "$status" -eq 1 ]
}

@test "publication rejects a broken declared verifier before pushing" {
  write_valid_release_v3
  mock_public_image_verification
  export MOCK_SMOKE_PULL_FAIL=1
  cat > bin/oras << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_LOG"
exit 99
EOF
  chmod +x bin/oras
  run --separate-stderr sh .scripts/publish-production-release.sh release-v3.json "$REVISION"
  [ "$status" -ne 0 ]
  [[ "$stderr" == *"could not anonymously pull linux/amd64 image ghcr.io/dhhyi/recipe-db-smoke-test"* ]]
  run grep -q '^push ' "$MOCK_LOG"
  [ "$status" -eq 1 ]
}

@test "anonymous verification pulls and inspects distinct platform manifests" {
  write_valid_release
  mock_public_image_verification
  source .scripts/lib/release-validation.sh

  run verify_release_images_anonymously release.json "$REVISION" "$PWD"

  [ "$status" -eq 0 ]
  for project in api backend frontend; do
    for architecture in amd64 arm64; do
      case "$architecture" in
        amd64) digest=dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd ;;
        arm64) digest=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee ;;
      esac
      image="ghcr.io/dhhyi/recipe-db-$project@sha256:$digest"
      grep -Fx "pull --platform linux/$architecture $image" "$MOCK_LOG"
      grep -Fx "image inspect --format {{ index .Config.Labels \"org.opencontainers.image.revision\" }} $image" "$MOCK_LOG"
    done
  done
  run grep -F 'pull --platform linux/amd64 ghcr.io/dhhyi/recipe-db-api@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' "$MOCK_LOG"
  [ "$status" -eq 1 ]
}

@test "anonymous verification checks migrator platform and OCI labels" {
  write_valid_release_v2
  mock_public_image_verification
  source .scripts/lib/release-validation.sh

  run verify_release_images_anonymously release-v2.json "$REVISION" "$PWD"

  [ "$status" -eq 0 ]
  for architecture in amd64 arm64; do
    digest=dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd
    [ "$architecture" != arm64 ] || digest=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
    image="ghcr.io/dhhyi/recipe-db-migrator-images-copy@sha256:$digest"
    grep -Fx "pull --platform linux/$architecture $image" "$MOCK_LOG"
    grep -Fx "image inspect --format {{ index .Config.Labels \"io.dhhyi.recipe-db.migration.service\" }} $image" "$MOCK_LOG"
  done
}

@test "anonymous verification checks the declared verifier on both platforms" {
  write_valid_release_v3
  mock_public_image_verification
  source .scripts/lib/release-validation.sh
  run verify_release_images_anonymously release-v3.json "$REVISION" "$PWD"
  [ "$status" -eq 0 ]
  grep -Fx "buildx imagetools inspect --raw ghcr.io/dhhyi/recipe-db-smoke-test@sha256:$(printf 'f%.0s' {1..64})" "$MOCK_LOG"
  for entry in "amd64 d" "arm64 e"; do
    read -r architecture digit <<< "$entry"
    digest=$(printf "$digit%.0s" {1..64})
    image="ghcr.io/dhhyi/recipe-db-smoke-test@sha256:$digest"
    grep -Fx "pull --platform linux/$architecture $image" "$MOCK_LOG"
    grep -Fx "image inspect --format {{ index .Config.Labels \"org.opencontainers.image.revision\" }} $image" "$MOCK_LOG"
  done
}

@test "anonymous verification fails for broken declared verifier images" {
  write_valid_release_v3
  mock_public_image_verification
  source .scripts/lib/release-validation.sh
  for failure in inspect pull revision; do
    unset MOCK_SMOKE_INSPECT_FAIL MOCK_SMOKE_PULL_FAIL MOCK_SMOKE_REVISION
    case "$failure" in
      inspect) export MOCK_SMOKE_INSPECT_FAIL=1 ;;
      pull) export MOCK_SMOKE_PULL_FAIL=1 ;;
      revision) export MOCK_SMOKE_REVISION=incorrect ;;
    esac
    run --separate-stderr verify_release_images_anonymously release-v3.json "$REVISION" "$PWD"
    [ "$status" -ne 0 ]
    [[ "$stderr" == *"recipe-db-smoke-test"* ]]
  done
}

@test "anonymous verification rejects missing platform manifest digests" {
  write_valid_release
  mock_public_image_verification
  jq 'del(.manifests[0].digest)' index.json > invalid-index.json
  export MOCK_INDEX="$FIXTURE_ROOT/invalid-index.json"
  source .scripts/lib/release-validation.sh

  run --separate-stderr verify_release_images_anonymously release.json "$REVISION" "$PWD"

  [ "$status" -eq 1 ]
  [[ "$stderr" == *"must contain exactly one valid manifest digest for linux/amd64"* ]]
  run grep -q '^pull ' "$MOCK_LOG"
  [ "$status" -eq 1 ]
}

@test "failed artifact publication does not report a complete release" {
  write_valid_release_v3
  mock_public_image_verification
  cat > .scripts/check-production-release.sh << 'EOF'
#!/bin/sh
echo absent
EOF
  cat > bin/oras << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_LOG"
exit 42
EOF
  chmod +x bin/oras

  run sh .scripts/publish-production-release.sh release-v3.json "$REVISION"

  [ "$status" -eq 42 ]
  [[ "$output" != *"Published release inventory:"* ]]
  run grep -F "push --artifact-type application/vnd.dhhyi.recipe-db.release.v1+json" "$MOCK_LOG"
  [ "$status" -eq 0 ]
}

@test "artifact publication uploads an absolute inventory path as a relative filename" {
  write_valid_release_v3
  mock_public_image_verification
  export UPLOAD_DIRECTORY="$BATS_TEST_TMPDIR/payload"
  mkdir "$UPLOAD_DIRECTORY"
  cp release-v3.json "$UPLOAD_DIRECTORY/release.json"
  cat > .scripts/check-production-release.sh << 'EOF'
#!/bin/sh
if [ -f "$UPLOAD_DIRECTORY/uploaded" ]; then
  echo found:sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd
else
  echo absent
fi
EOF
  cat > bin/oras << 'EOF'
#!/bin/sh
set -eu
[ "$PWD" = "$UPLOAD_DIRECTORY" ]
for argument do
  case "$argument" in
    /* | --disable-path-validation) exit 99 ;;
    release.json:application/json) test -f release.json; touch uploaded ;;
  esac
done
test -f uploaded
EOF
  chmod +x bin/oras

  run sh .scripts/publish-production-release.sh "$UPLOAD_DIRECTORY/release.json" "$REVISION"

  [ "$status" -eq 0 ]
  [[ "$output" == *"Published release inventory:"* ]]
  [ -f "$UPLOAD_DIRECTORY/uploaded" ]
}

@test "production image smoke check starts the image and cleans up its container" {
  cat > bin/docker << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_LOG"
EOF
  cat > bin/curl << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_LOG"
count=0
[ ! -f "$CURL_COUNT" ] || count=$(cat "$CURL_COUNT")
count=$((count + 1))
printf '%s\n' "$count" > "$CURL_COUNT"
[ "$count" -gt "${CURL_FAILURES:-0}" ]
EOF
  cat > bin/sleep << 'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x bin/docker bin/curl bin/sleep
  export CURL_COUNT="$FIXTURE_ROOT/curl-count"
  export CURL_FAILURES=2

  run sh .scripts/smoke-production-image.sh ghcr.io/dhhyi/recipe-db-design@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

  [ "$status" -eq 0 ]
  [ "$(cat "$CURL_COUNT")" -eq 3 ]
  grep -F 'run --detach --name production-image-smoke --publish 127.0.0.1:18080:80 ghcr.io/dhhyi/recipe-db-design@sha256:' "$MOCK_LOG"
  grep -F 'http://127.0.0.1:18080/health' "$MOCK_LOG"
  grep -F 'rm --force production-image-smoke' "$MOCK_LOG"
}

@test "production image smoke check cleans up when health verification fails" {
  cat > bin/docker << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_LOG"
if [ "$1" = logs ]; then
  echo 'nginx failed to start'
fi
EOF
  cat > bin/curl << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_LOG"
exit 22
EOF
  chmod +x bin/docker bin/curl

  run --separate-stderr sh .scripts/smoke-production-image.sh example/image:tag

  [ "$status" -eq 1 ]
  [[ "$stderr" == *"failed its /health smoke check"* ]]
  [[ "$stderr" == *"nginx failed to start"* ]]
  grep -F 'rm --force production-image-smoke' "$MOCK_LOG"
}

mock_github_releases() {
  export MOCK_GH_LOG="$FIXTURE_ROOT/gh.log"
  export MOCK_RELEASES="$FIXTURE_ROOT/releases.json"
  export MOCK_RELEASE_VIEW="$FIXTURE_ROOT/release-view.json"
  printf '[]\n' > "$MOCK_RELEASES"
  cat > bin/gh << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MOCK_GH_LOG"
[[ $1 == release ]] || exit 2
case "$2" in
  list)
    cat "$MOCK_RELEASES"
    ;;
  view)
    cat "$MOCK_RELEASE_VIEW"
    ;;
  create)
    tag=$3
    shift 3
    revision=
    notes_file=
    while (($#)); do
      case "$1" in
        --target) revision=$2; shift 2 ;;
        --notes-file) notes_file=$2; shift 2 ;;
        *) shift ;;
      esac
    done
    [[ -n $revision && -n $notes_file ]] || exit 2
    jq -n --arg tag "$tag" --arg revision "$revision" \
      --rawfile body "$notes_file" --arg url "https://github.com/dhhyi/recipe-db/releases/tag/$tag" \
      '{tagName:$tag,targetCommitish:$revision,body:$body,url:$url,
        isDraft:false,isPrerelease:false,publishedAt:"2026-11-10T12:00:00Z"}' \
      > "$MOCK_RELEASE_VIEW"
    jq -n --slurpfile current "$MOCK_RELEASES" --arg tag "$tag" '
      $current[0] + [{tagName:$tag,isDraft:false,isPrerelease:false,
        publishedAt:"2026-11-10T12:00:00Z"}]
    ' > "$MOCK_RELEASES.next"
    mv "$MOCK_RELEASES.next" "$MOCK_RELEASES"
    ;;
  *)
    exit 2
    ;;
esac
EOF
  chmod +x bin/gh
}

write_release_notes() {
  local digest=${1##*@}
  cat > release-notes.md << EOF
## Accepted gates
Release gates passed and operator accepted the release.

## Website checks
Operator checked the changed public recipe feature.

## Backup result
Verified upload and scheduled capture aligned.

## Storage versions/migrations
Recorded actual service markers and migration result.

## Release features
Recipe import improvements.

Artifact: $1
Artifact link: https://ghcr.io/v2/dhhyi/recipe-db-releases/manifests/$digest
EOF
}

write_release_acceptance() {
  jq -n --arg revision "$REVISION" --arg artifact "$1" '{
    status:"release-accepted",phase:"operator-accepted",
    candidate:{revision:$revision,artifact:$artifact},
    acceptedAt:"2026-11-10T12:00:00Z",websiteCheck:{outcome:"passed"},
    postReleaseBackup:{revision:$revision,artifact:$artifact,status:"verified-upload",
      storageVersions:[{service:"recipes",version:2}]}
  }' > acceptance.json
}

@test "GitHub release publisher creates the next sequential release from authored notes and retries safely" {
  local artifact=ghcr.io/dhhyi/recipe-db-releases@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  local mise
  mise=$(command -v mise)
  mock_github_releases
  write_release_notes "$artifact"
  write_release_acceptance "$artifact"

  run env PATH="$FIXTURE_ROOT/bin:/usr/bin:/bin" "$mise" exec -- \
    .scripts/publish-production-github-release.sh "$REVISION" "$artifact" release-notes.md acceptance.json
  [ "$status" -eq 0 ]
  [[ $output == *"v1 https://github.com/dhhyi/recipe-db/releases/tag/v1"* ]]
  [ "$(grep -c 'release create v1' "$MOCK_GH_LOG")" -eq 1 ]
  run grep -q -- '--generate-notes' "$MOCK_GH_LOG"
  [ "$status" -ne 0 ]

  run env PATH="$FIXTURE_ROOT/bin:/usr/bin:/bin" "$mise" exec -- \
    .scripts/publish-production-github-release.sh "$REVISION" "$artifact" release-notes.md acceptance.json
  [ "$status" -eq 0 ]
  [ "$(grep -c 'release create v1' "$MOCK_GH_LOG")" -eq 1 ]
}

@test "GitHub release publisher rejects missing evidence and non-sequential existing releases" {
  local artifact=ghcr.io/dhhyi/recipe-db-releases@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  mock_github_releases
  write_release_acceptance "$artifact"
  printf 'Only an artifact %s\n' "$artifact" > release-notes.md
  run bash .scripts/publish-production-github-release.sh "$REVISION" "$artifact" release-notes.md acceptance.json
  [ "$status" -ne 0 ]
  [ ! -s "$MOCK_GH_LOG" ]

  write_release_notes "$artifact"
  printf '[{"tagName":"v2","isDraft":false,"isPrerelease":false,"publishedAt":"2026-11-10T12:00:00Z"}]\n' \
    > "$MOCK_RELEASES"
  run bash .scripts/publish-production-github-release.sh "$REVISION" "$artifact" release-notes.md acceptance.json
  [ "$status" -ne 0 ]
  [[ $output == *"not contiguous"* ]]
  run grep -q 'release create' "$MOCK_GH_LOG"
  [ "$status" -ne 0 ]
}

@test "GitHub release publisher rejects absent failed and mismatched acceptance before GitHub calls" {
  local artifact=ghcr.io/dhhyi/recipe-db-releases@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  mock_github_releases
  write_release_notes "$artifact"
  run bash .scripts/publish-production-github-release.sh "$REVISION" "$artifact" release-notes.md missing.json
  [ "$status" -ne 0 ]
  [ ! -s "$MOCK_GH_LOG" ]

  local invalid
  for invalid in \
    '.status="access-open"' \
    '.websiteCheck.outcome="failed"' \
    '.postReleaseBackup.status="verified-unchanged"' \
    '.candidate.revision="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"' \
    '.candidate.artifact="different"' \
    '.postReleaseBackup.artifact="different"' \
    '.postReleaseBackup.storageVersions=[]' \
    'del(.acceptedAt)'; do
    write_release_acceptance "$artifact"
    jq "$invalid" acceptance.json > invalid.json
    run bash .scripts/publish-production-github-release.sh "$REVISION" "$artifact" release-notes.md invalid.json
    [ "$status" -ne 0 ]
    [[ $output == *"acceptance and verified-upload evidence are required"* ]]
    [ ! -s "$MOCK_GH_LOG" ]
  done
}
