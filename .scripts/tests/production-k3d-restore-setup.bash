#!/usr/bin/env bash

restore_fixture() {
  export MOCK_RESTORE=true MOCK_BACKUP=false
  export MOCK_RELEASE_SCHEMA_3=true
  : > "$FIXTURE_ROOT/calls.log.restore-pods"
  export RESTORE_ID=backup-20261031123456-42
  export RESTORE_MANIFEST="$FIXTURE_ROOT/backup-package.json" RESTORE_ARCHIVE="$FIXTURE_ROOT/package.tar"
  export RESTORE_STATE="$FIXTURE_ROOT/backups/restore"
  printf '1\n' > "$FIXTURE_ROOT/tar-data/images/storage-version"
  printf '{"anonymous":{"role":"anonymous"},"tokens":[{"id":"restore-owner","secret":"private-restore-token","role":"owner"}],"googleAccounts":{}}\n' > auth-accounts.json
  rm -rf "$FIXTURE_ROOT/tar-data/recipes"
  mkdir -p "$FIXTURE_ROOT/tar-data/recipes/nested"
  printf '\000opaque recipe volume data\n' \
    > "$FIXTURE_ROOT/tar-data/recipes/nested/data.bin"
  chmod 751 "$FIXTURE_ROOT/tar-data/recipes/nested"
  chmod 640 "$FIXTURE_ROOT/tar-data/recipes/nested/data.bin"
  if [[ ${MOCK_RESTORE_IMAGE:-false} == true ]]; then
    printf 'restored-full-image\n' > image-full
    printf 'restored-thumbnail\n' > image-thumb
    cp image-full "$FIXTURE_ROOT/tar-data/images/public/full.bin"
    cp image-thumb "$FIXTURE_ROOT/tar-data/images/public/thumb.bin"
  fi
  : > restore-archives.jsonl
  for name in recipes images tags; do
    tar --owner="$EUID" --group="$(id -g)" --numeric-owner \
      -C "$FIXTURE_ROOT/tar-data/$name" -cf "$FIXTURE_ROOT/$name.tar" .
    python3 .scripts/validate-backup-snapshot.py "$FIXTURE_ROOT/$name.tar" > "$name-files.json"
    jq -cn --arg name "$name" --slurpfile files "$name-files.json" \
      '{service:$name,archive:($name+".tar"),files:$files[0]}' >> restore-archives.jsonl
  done
  jq -n --arg id "$RESTORE_ID" --arg artifact "$ARTIFACT" --arg revision "$MOCK_REVISION" \
    --arg capturedAt "2026-10-31T12:34:56Z" \
    --slurpfile archives restore-archives.jsonl \
    '{backupId:$id,capturedAt:$capturedAt,source:{artifact:$artifact,revision:$revision},inventory:$archives}' \
    > "$RESTORE_MANIFEST"
  printf 'package-fixture\n' > "$RESTORE_ARCHIVE"
  cat > .scripts/validate-backup-package.py << 'PY'
import json, os, pathlib, shutil, sys
if os.environ.get("MOCK_RESTORE_PACKAGE_FAIL") == "true":
    print("production: package validation failed", file=sys.stderr)
    sys.exit(1)
manifest, archive, output, projects, expected = sys.argv[1:6]
max_staging_bytes = sys.argv[6] if len(sys.argv) > 6 else "8589934592"
package = json.loads(pathlib.Path(manifest).read_text())
assert package["backupId"] == expected
assert pathlib.Path(archive).is_file() and pathlib.Path(projects).is_file()
pathlib.Path(os.environ["FIXTURE_ROOT"], "package-validation-limit").write_text(max_staging_bytes)
with pathlib.Path(os.environ["FIXTURE_ROOT"], "package-validation-limits").open("a") as limits:
    limits.write(max_staging_bytes + "\n")
pathlib.Path(output).mkdir()
for item in package["inventory"]:
    shutil.copy(pathlib.Path(manifest).parent / item["archive"], pathlib.Path(output) / item["archive"])
print(json.dumps(package))
PY
  cat > bin/curl << 'EOF'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "$MOCK_LOG"
  if [[ $* == *"api/http/services"* ]]; then
    if [[ -s $MOCK_LOG.kubernetes-routes ]]; then
      yq -o=json -I=0 '.' "$MOCK_LOG.kubernetes-routes" |
        jq -sc --arg ns recipe-db \
          --arg backendDrift "${MOCK_RESTORE_CRD_SERVICE_BACKEND_DRIFT:-false}" '
          [.[] | select(.metadata.namespace == $ns and .kind == "IngressRoute") as $route
            | select(any($route.spec.entryPoints[]?; . == "web" or . == "websecure"))
            | $route.spec.routes[]?.services[]? |
              . + {routerName:$route.metadata.name}] as $backends |
          [
            $backends[] as $backend |
            ($ns + "-" + $backend.routerName + "-mock") as $name |
            {name:($name + "@kubernetescrd"),provider:"kubernetescrd",
              type:"loadbalancer",status:"enabled",
              loadBalancer:{servers:[{url:(($backend.scheme // "http") + "://" +
                (if $backendDrift == "true" then "10.0.0.2" else "10.0.0.1" end) +
                ":" + ($backend.port | tostring))}]}}
          ] | unique_by(.name)
        '
    else echo '[]'; fi
    exit
  fi
if [[ $* == *"api/http/routers"* ]]; then
  if [[ ${MOCK_RESTORE_ROUTE_STALE:-false} == true && -f $MOCK_LOG.restore-routes ]] \
    && jq -e '.http.routers["restore-public-barrier"] == null' "$MOCK_LOG.restore-routes" > /dev/null; then
    echo '[{"name":"restore-public-barrier@file","status":"enabled","entryPoints":["web"]}]'
  elif [[ -f $MOCK_LOG.restore-routes ]]; then
    file_routers=$(jq '[.http.routers | to_entries[] |
      (.value.entrypoints // ["web"]) as $entrypoints |
      select(any($entrypoints[]; . == "web" or . == "websecure")) |
      {name:(.key + "@file"),status:"enabled",rule:.value.rule,
        service:.value.service,entryPoints:$entrypoints,
        priority:(.value.priority // (.value.rule | utf8bytelength)),
        middlewares:(["identity-strip@file"] +
          [(.value.middlewares // [])[] | if contains("@") then . else . + "@file" end])}]' \
      "$MOCK_LOG.restore-routes")
    crd_routers='[]'
    if [[ -s $MOCK_LOG.kubernetes-routes ]]; then
      crd_routers=$(yq -o=json -I=0 '.' "$MOCK_LOG.kubernetes-routes" \
        | jq -sc --arg ns recipe-db '
          [
            .[] | select(.metadata.namespace == $ns and .kind == "IngressRoute") as $route
            | $route.spec as $spec
            | select(any($spec.entryPoints[]?; . == "web" or . == "websecure"))
            | $spec.routes[0] as $routeSpec
            | ($ns + "-" + $route.metadata.name + "-mock") as $name
            | {name:($name + "@kubernetescrd"),status:"enabled",rule:$routeSpec.match,
                service:$name,
                priority:($routeSpec.priority // ($routeSpec.match | utf8bytelength)),
                entryPoints:$spec.entryPoints,
                middlewares:(["identity-strip@file"] +
                  [($routeSpec.middlewares // [])[] | .name])}
          ]')
    fi
    jq -n --argjson file "$file_routers" --argjson crd "$crd_routers" \
      --arg fileUnexpected "${MOCK_RESTORE_ROUTE_UNEXPECTED:-false}" \
      --arg middlewareDrift "${MOCK_RESTORE_ROUTE_MIDDLEWARE_DRIFT:-false}" \
      --arg ruleDrift "${MOCK_RESTORE_CRD_ROUTE_RULE_DRIFT:-false}" \
      --arg priorityDrift "${MOCK_RESTORE_CRD_ROUTE_PRIORITY_DRIFT:-false}" \
      --arg serviceDrift "${MOCK_RESTORE_CRD_ROUTE_SERVICE_DRIFT:-false}" \
      --arg missingRoute "${MOCK_RESTORE_CRD_ROUTE_MISSING:-false}" \
      --arg crdUnexpected "${MOCK_RESTORE_CRD_ROUTE_UNEXPECTED:-false}" '
      ($file + $crd) as $routers |
      (if $missingRoute == "true" then
        [$routers[] | select((.name | startswith("recipe-db-route-recipes-public-")) | not)]
       else $routers end) as $present |
      (if $middlewareDrift == "true" then
        [$present[] | if .name | startswith("recipe-db-route-recipes-public-")
          then .middlewares += ["spoof@file"] else . end]
       else $present end) as $withMiddleware |
      (if $ruleDrift == "true" then
        [$withMiddleware[] | if .name | startswith("recipe-db-route-recipes-public-")
          then .rule = "PathPrefix(`/unexpected`)" else . end]
       else $withMiddleware end) as $withRule |
      (if $priorityDrift == "true" then
        [$withRule[] | if .name | startswith("recipe-db-route-recipes-public-")
          then .priority += 1 else . end]
       else $withRule end) as $withPriority |
      (if $serviceDrift == "true" then
        [$withPriority[] | if .name | startswith("recipe-db-route-recipes-public-")
          then .service = "unexpected-service" else . end]
       else $withPriority end) as $withService |
      $withService
      + (if $fileUnexpected == "true" then
          [{name:"unexpected@file",status:"enabled",rule:"Host(`public.example.test`)",
            service:"unexpected",entryPoints:["web"]}]
         else [] end)
      + (if $crdUnexpected == "true" then
          [{name:"recipe-db-route-unexpected-mock@kubernetescrd",status:"enabled",
            rule:"PathPrefix(`/unexpected`)",service:"recipe-db-route-unexpected-mock",
            priority:30,entryPoints:["web"],middlewares:["identity-strip@file"]}]
         else [] end)
    '
  else echo '[]'; fi
  exit
fi
if [[ ${MOCK_RESTORE_HTTP_FAIL:-false} == true ]]; then exit 1; fi
if [[ $* == *"/public/"* ]]; then
  url="${*: -1}"; name="${url##*/}"
  previous=
  for argument in "$@"; do
    if [[ $previous == --output ]]; then output=$argument; fi
    previous=$argument
  done
  if [[ ${MOCK_RESTORE_POST_ROUTE_FAIL:-false} == true &&
    $(cat "$MOCK_LOG.internal-port" 2>/dev/null || printf 3000) == 8000 ]]; then
    printf 404
    exit 22
  fi
  cat "$FIXTURE_ROOT/tar-data/images/public/$name" > "$output"
  printf 200
  exit
fi
if [[ $* == *"18082"* ]]; then
  previous=
  for argument in "$@"; do
    if [[ $previous == --dump-header ]]; then printf 'ETag: "cached"\r\n' > "$argument"; fi
    previous=$argument
  done
  echo Old; exit
fi
file=
for argument in "$@"; do case "$argument" in @*) file="${argument#@}" ;; esac; done
query=$(jq -r .query "$file")
output= previous=
for argument in "$@"; do
  if [[ $previous == --output ]]; then output=$argument; fi
  previous=$argument
done
if [[ -n $output ]]; then
  exec 3>&1
  exec > "$output"
  trap 'printf 200 >&3' EXIT
fi
if [[ ${MOCK_RESTORE_POST_ROUTE_TRANSIENT:-false} == true &&
  $(cat "$MOCK_LOG.latest-forward-target-traefik" 2>/dev/null || printf 3000) == 8000 &&
  ! -e $MOCK_LOG.post-route-transient ]]; then
  touch "$MOCK_LOG.post-route-transient"
  printf 'Service Unavailable\n'
  exit
fi
if [[ ${MOCK_RESTORE_EMPTY:-false} == true ]]; then
  printf 'graphql %s\n' "$query" >> "$MOCK_LOG"
fi
case "$query" in
  *"mutation"* | *"createRecipe"* | *"updateRecipe"* | *"deleteRecipe"*)
    touch "$MOCK_LOG.restore-mutation-attempt"
    echo '{"errors":[{"message":"restore verification must be read-only"}]}' ;;
  *"query { maintenance }"*)
    if [[ -n ${MOCK_REOPEN_DRIFT:-} && ! -e $MOCK_LOG.reopen-drift ]]; then
      jq "$MOCK_REOPEN_DRIFT" "$MOCK_LOG.restore-deployments" > "$MOCK_LOG.restore-deployments.next"
      mv "$MOCK_LOG.restore-deployments.next" "$MOCK_LOG.restore-deployments"
      touch "$MOCK_LOG.reopen-drift"
    fi
    mode=$(jq -r '[.items[] | select(.metadata.name == "graphql") |
      .spec.template.spec.containers[] | select(.name == "graphql") |
      .env[]? | select(.name == "MODE") | .value][0] // "backup"' \
      "$MOCK_LOG.restore-deployments")
    if [[ $mode == maintenance ]]; then
      echo '{"data":{"maintenance":true}}'
    else echo '{"data":{"maintenance":false}}'; fi ;;
  *"maintenance"*"recipes"*)
    if [[ ${MOCK_RESTORE_PAUSE_READS:-false} == true ]]; then
      touch "$MOCK_LOG.reads-paused"
      sleep 2
    fi
    if [[ ${MOCK_RESTORE_READ_FAIL:-false} == true ]]; then
      echo '{"errors":[{"message":"synthetic read check failure"}]}'
    elif [[ ${MOCK_RESTORE_EMPTY:-false} == true ]]; then
      echo '{"data":{"maintenance":true,"recipes":[]}}'
    else echo '{"data":{"maintenance":true,"recipes":[{"id":"old","name":"Old"}]}}'; fi ;;
  *"searchRecipes"*)
    if [[ $(jq -r '.variables.options.filter_by // empty' "$file") == 'id:=`old`' ]]; then
      echo '{"data":{"searchRecipes":{"recipes":[{"id":"old","name":"Old"}],"found":1}}}'
    else echo '{"data":{"searchRecipes":{"recipes":[],"found":0}}}'; fi ;;
  *"recipe(id"*)
    if [[ ${MOCK_RESTORE_IMAGE:-false} == true ]]; then
      echo '{"data":{"recipe":{"id":"old","name":"Old","image":{"url":"/public/full.bin","thumbUrl":"/public/thumb.bin"},"rating":{"count":0}}}}'
    else echo '{"data":{"recipe":{"id":"old","name":"Old","image":null,"rating":{"count":0}}}}'; fi ;;
  *) echo '{"data":{"recipes":[{"id":"old","name":"Old"}]}}' ;;
esac
EOF
  chmod +x bin/curl
}

pi_https_restore_values() {
  export MOCK_PI=true MOCK_LAN=true MOCK_HTTPS=true
  set_value '.target="pi" | .cluster="recipe-db-pi" | .context="explicit-pi" |
    .storageClass="recipe-db-retained" |
    .timeoutSeconds=8 |
    .piStorage={node:"recipe-db-pi",expectedRootUuid:"02f61d5e-92cb-4f9c-a781-099d97795020",dataRoot:"/srv/recipe-db"} |
    .origin="https://recipes.example.org" |
    .https={hostname:"recipes.example.org"} |
    .secrets."acme-account-email"=(.secrets."auth-accounts.json" | sub("auth-accounts.json$"; "acme-account-email"))'
}

run_restore() {
  local max_staging_bytes=${1:-}
  local arguments=()
  [[ -z $max_staging_bytes ]] || arguments+=("$max_staging_bytes")
  run bash .scripts/production-k3d.sh restore "$VALUES" "$RESTORE_MANIFEST" \
    "$RESTORE_ARCHIVE" "$RESTORE_ID" "$RESTORE_STATE" "RESTORE-$RESTORE_ID" "${arguments[@]}"
}

restore_real_package_fixture() {
  restore_fixture
  cp "$BATS_TEST_DIRNAME/../validate-backup-package.py" .scripts/
  mkdir -p provisioning/files capture
  chmod 700 capture
  cp "$BATS_TEST_DIRNAME/../../provisioning/files/backup-upload.py" provisioning/files/
  rm -rf "$FIXTURE_ROOT/tar-data/tags"
  mkdir -p "$FIXTURE_ROOT/tar-data/tags"
  printf '\000opaque nested service data\n' \
    > "$FIXTURE_ROOT/tar-data/tags/opaque.bin"
  python3 - "$FIXTURE_ROOT" "$RESTORE_ID" "$ARTIFACT" "$MOCK_REVISION" << 'PY'
import hashlib, importlib.util, json, pathlib, sys, tarfile
root, backup_id, artifact, revision = sys.argv[1:]
root = pathlib.Path(root)
spec = importlib.util.spec_from_file_location("upload", root / "provisioning/files/backup-upload.py")
upload = importlib.util.module_from_spec(spec)
spec.loader.exec_module(upload)
spec = importlib.util.spec_from_file_location("snapshot", root / ".scripts/validate-backup-snapshot.py")
snapshot = importlib.util.module_from_spec(spec)
spec.loader.exec_module(snapshot)
inventory = []
for name in ("recipes", "tags", "images"):
    archive = root / "capture" / f"{name}.tar"
    with tarfile.open(archive, "w", format=tarfile.USTAR_FORMAT) as output:
        output.add(root / "tar-data" / name, arcname=".")
    archive.chmod(0o600)
    files = snapshot.validate(archive)
    inventory.append({"service":name,
                      "role":"authoritative-read-only" if name == "recipes" else "cleanup-participant",
                      "pvc":name, "archive":archive.name, "sizeBytes":archive.stat().st_size,
                      "sha256":hashlib.sha256(archive.read_bytes()).hexdigest(),
                      "fileCount":len(files), "files":files})
manifest = {"format":upload.FORMAT,"formatVersion":1,"backupId":backup_id,
            "capturedAt":"2026-10-31T12:34:56Z",
            "source":{"target":"local","cluster":"recipe-db-rehearsal",
                      "context":"k3d-recipe-db-rehearsal","namespace":"recipe-db",
                      "artifact":artifact,"revision":revision},"inventory":inventory}
path = root / "capture/manifest.json"
path.write_bytes(upload.json_bytes(manifest))
path.chmod(0o600)
package = upload.create_package(root / "capture", root, manifest, "local-fixture", upload.DEFAULT_MAX_STAGING_BYTES)
(root / package["archive"]).chmod(0o600)
(root / "real-package-paths.json").write_text(json.dumps(package))
PY
  RESTORE_MANIFEST="$FIXTURE_ROOT/$(jq -r .manifest real-package-paths.json)"
  RESTORE_ARCHIVE="$FIXTURE_ROOT/$(jq -r .archive real-package-paths.json)"
}

restore_alternate_real_package() {
  local backup_id=$1 captured_at=$2
  python3 - "$FIXTURE_ROOT" "$backup_id" "$captured_at" << 'PY'
import importlib.util
import json
import pathlib
import sys
root = pathlib.Path(sys.argv[1])
spec = importlib.util.spec_from_file_location(
    "upload", root / "provisioning/files/backup-upload.py")
upload = importlib.util.module_from_spec(spec)
spec.loader.exec_module(upload)
snapshot = root / "capture"
manifest = json.loads((snapshot / "manifest.json").read_text())
manifest["backupId"] = sys.argv[2]
manifest["capturedAt"] = sys.argv[3]
(snapshot / "manifest.json").write_bytes(upload.json_bytes(manifest))
package = upload.create_package(
    snapshot, root, manifest, "local-fixture", upload.DEFAULT_MAX_STAGING_BYTES)
for name in (package["manifest"], package["archive"]):
    (root / name).chmod(0o600)
(root / "alternate-package-paths.json").write_text(json.dumps(package))
PY
  RESTORE_ALT_MANIFEST="$FIXTURE_ROOT/$(jq -r .manifest alternate-package-paths.json)"
  RESTORE_ALT_ARCHIVE="$FIXTURE_ROOT/$(jq -r .archive alternate-package-paths.json)"
  export RESTORE_ALT_MANIFEST RESTORE_ALT_ARCHIVE
}
