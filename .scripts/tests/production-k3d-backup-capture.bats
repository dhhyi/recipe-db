#!/usr/bin/env bats
# Test-local environment overrides are intentional; MOCK_LOG comes from test_helper.
# shellcheck disable=SC2030,SC2031,SC2153

load production-k3d-setup

load production-k3d-backup-helpers

@test "one read-only Pod captures each selected volume exactly once before recovery" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/shared"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  jq -e '[.inventory[].service] | sort == ["images","recipes","tags"]' "$snapshot/manifest.json"
  jq -e --slurpfile manifest "$snapshot/manifest.json" '
    . as $pod | $manifest[0].inventory as $inventory |
    ($pod.spec.volumes | length) == ($inventory | length) and
    ($pod.spec.containers[0].volumeMounts | length) == ($inventory | length) and
    all($inventory[];
      . as $item |
      any($pod.spec.volumes[]; .name == $item.service and
        .persistentVolumeClaim.claimName == $item.pvc and .persistentVolumeClaim.readOnly == true) and
      any($pod.spec.containers[0].volumeMounts[]; .name == $item.service and
        .mountPath == ("/data/" + $item.service) and .readOnly == true))
  ' "$MOCK_LOG.copy-pod"
  [ "$(grep -c 'create -f .*copy-pod.json' "$MOCK_LOG")" -eq 1 ]
  [ "$(grep -c 'exec backup-copy-.*-- tar -C' "$MOCK_LOG")" -eq 3 ]
  grep -q 'wait --for=condition=Ready pod/backup-copy-.*--timeout=60s' "$MOCK_LOG"
  local service archive hash removed resumed
  while IFS= read -r service; do
    [ "$(grep -c "exec backup-copy-.*-- tar -C /data/$service -cf - ." "$MOCK_LOG")" -eq 1 ]
    archive="$snapshot/$service.tar"
    hash=$(sha256sum "$archive")
    [ "${hash%% *}" = "$(jq -r --arg service "$service" '.inventory[] | select(.service == $service) | .sha256' "$snapshot/manifest.json")" ]
  done < <(jq -r '.inventory[].service' "$snapshot/manifest.json")
  awk '/exec backup-copy-.*-- tar -C/ { if (copying) exit 1; copying=1; next }
       /^copy-complete / { if (!copying) exit 1; copying=0 }
       END { if (copying) exit 1 }' "$MOCK_LOG"
  removed=$(grep -n 'get pod backup-copy-.*--ignore-not-found' "$MOCK_LOG" | head -1 | cut -d: -f1)
  resumed=$(grep -n 'patch deployment/recipes .*"value":"production"' "$MOCK_LOG" | tail -1 | cut -d: -f1)
  [ -n "$removed" ] && [ -n "$resumed" ]
  [ "$removed" -lt "$resumed" ]
  run ! awk -v removed="$removed" -v resumed="$resumed" \
    'NR > removed && NR < resumed && /patch deployment\/.*"replicas":0/ {found=1}
     END {exit !found}' "$MOCK_LOG"
}

@test "unconfirmed helper disappearance retains the barrier and Lease" {
  export MOCK_BACKUP=true MOCK_COPY_GONE_FAIL=true
  local snapshot="$FIXTURE_ROOT/backups/helper-unconfirmed"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [ ! -e "$snapshot/manifest.json" ]
  [ -e "$MOCK_LOG.lease" ]
  jq -e '.status == "recovery-required"' "$snapshot/backup-state.json"
  jq -e 'all(.items[] | select(.metadata.name == "recipes" or .metadata.name == "images" or .metadata.name == "tags"); .spec.replicas == 0)' "$MOCK_LOG.deployments"
}

@test "standalone capture retains the barrier when recovery cannot inspect Pods" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/recovery-list-failure"
  export MOCK_RECOVERY_LIST_FAIL_AFTER_CAPTURE="$snapshot"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"snapshot copied but production recovery failed"* ]]
  [ -e "$MOCK_LOG.recovery-list-failed" ]
  [ -e "$snapshot/tags.tar" ]
  [ ! -e "$snapshot/manifest.json" ]
  [ -e "$MOCK_LOG.lease" ]
  jq -e '.status == "recovery-required"' "$snapshot/backup-state.json"
  run ! grep -q 'set env deployment/graphql MODE=production' "$MOCK_LOG"
}

@test "unsafe archive fails validation without publishing and recovers" {
  export MOCK_BACKUP=true
  ln -s /etc/passwd "$FIXTURE_ROOT/tar-data/recipes/unsafe-link"
  local snapshot="$FIXTURE_ROOT/backups/unsafe"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [ ! -e "$snapshot/manifest.json" ]
  [ ! -e "$MOCK_LOG.lease" ]
  [ "$(grep -c 'create -f .*copy-pod.json' "$MOCK_LOG")" -eq 1 ]
  jq -e '.status == "failed" and .phase == "safely-recovered"' "$snapshot/backup-state.json"
}

@test "bounded writer rejects exhausted headroom, prior staging usage, and write errors" {
  run python3 - .scripts/write-backup-archive.py "$FIXTURE_ROOT/archive.tar" << 'PY'
import importlib.util
import io
import sys
from types import SimpleNamespace
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("writer", sys.argv[1])
writer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(writer)
archive = sys.argv[2]
headroom = 64 * 1024 * 1024

def run_writer(existing, limit, free, fail_write=False, after_free=None):
    class FullDisk:
        def __enter__(self):
            return self
        def __exit__(self, *args):
            return False
        def fileno(self):
            return 1
        def write(self, data):
            raise OSError("No space left on device")

    input_stream = io.TextIOWrapper(io.BytesIO(b"x" * 100))
    with patch.object(sys, "argv", ["writer", archive, str(existing), str(limit)]), \
         patch.object(sys, "stdin", input_stream), \
         patch.object(writer.os, "fstatvfs", side_effect=[
             SimpleNamespace(f_bavail=free, f_frsize=1),
             SimpleNamespace(f_bavail=free if after_free is None else after_free, f_frsize=1),
         ]):
        if fail_write:
            with patch("builtins.open", return_value=FullDisk()):
                return writer.main()
        return writer.main()

assert run_writer(0, headroom + 100, headroom + 100) == 0
assert run_writer(0, headroom + 100, headroom + 99) == 1
assert run_writer(0, headroom + 100, headroom + 100, after_free=headroom - 1) == 1
assert run_writer(101, headroom + 200, headroom + 100) == 1
assert run_writer(0, headroom + 100, headroom + 100, True) == 1
PY
  [ "$status" -eq 0 ]
  [[ $output == *"64 MiB headroom"* ]]
  [[ $output == *"configured staging limit"* ]]
  [[ $output == *"No space left on device"* ]]
}

@test "capture propagates low filesystem headroom from the archive writer" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/low-filesystem-headroom"
  local real_python
  real_python=$(command -v python3)
  mkdir -p "$FIXTURE_ROOT/low-space-python"
  cat > "$FIXTURE_ROOT/low-space-python/sitecustomize.py" << 'PY'
import os


class StatVFS:
    f_bavail = 0
    f_frsize = 4096


os.fstatvfs = lambda _fd: StatVFS()
PY
  cat > "$FIXTURE_ROOT/python3" << 'SH'
#!/usr/bin/env bash
if [[ ${1:-} == */write-backup-archive.py ]]; then
  export PYTHONPATH="$FIXTURE_ROOT/low-space-python"
fi
exec "$REAL_PYTHON" "$@"
SH
  chmod 700 "$FIXTURE_ROOT/python3"
  export REAL_PYTHON="$real_python"
  PATH="$FIXTURE_ROOT:$PATH"
  export PATH

  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"snapshot filesystem lacks archive capacity plus 64 MiB headroom"* ]]
  [ ! -e "$snapshot/manifest.json" ]
  [ "$(grep -c 'create -f .*copy-pod.json' "$MOCK_LOG")" -eq 1 ]
  [ ! -e "$MOCK_LOG.copy-pod-active" ]
  [ ! -e "$MOCK_LOG.lease" ]
  jq -e '.status == "failed" and .phase == "safely-recovered"' "$snapshot/backup-state.json"
}

@test "helper readiness failure does not fall back or publish a manifest" {
  export MOCK_BACKUP=true MOCK_COPY_READY_FAIL=true
  local snapshot="$FIXTURE_ROOT/backups/not-ready"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [ ! -e "$snapshot/manifest.json" ]
  [ ! -e "$MOCK_LOG.lease" ]
  [ "$(grep -c 'create -f .*copy-pod.json' "$MOCK_LOG")" -eq 1 ]
  grep -q 'wait --for=condition=Ready pod/backup-copy-.*--timeout=60s' "$MOCK_LOG"
  run ! grep -q 'exec backup-copy-.*-- tar -C' "$MOCK_LOG"
}

@test "unschedulable shared helper fails closed without per-volume fallback" {
  export MOCK_BACKUP=true MOCK_COPY_SCHEDULE_FAIL=true
  local snapshot="$FIXTURE_ROOT/backups/unschedulable"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"selected PVCs cannot be mounted together"* ]]
  [ ! -e "$snapshot/manifest.json" ]
  [ "$(grep -c 'create -f .*copy-pod.json' "$MOCK_LOG")" -eq 1 ]
  [ ! -e "$MOCK_LOG.copy-pod-active" ]
  run ! grep -q 'exec backup-copy-.*-- tar -C' "$MOCK_LOG"
  jq -e '.status == "failed" and .phase == "safely-recovered"' "$snapshot/backup-state.json"
}

@test "selected PVC mount failure fails closed without per-volume fallback" {
  export MOCK_BACKUP=true MOCK_COPY_MOUNT_FAIL=true
  local snapshot="$FIXTURE_ROOT/backups/mount-failed"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"MountVolume.SetUp failed for a selected PVC"* ]]
  [ ! -e "$snapshot/manifest.json" ]
  [ "$(grep -c 'create -f .*copy-pod.json' "$MOCK_LOG")" -eq 1 ]
  [ ! -e "$MOCK_LOG.copy-pod-active" ]
  run ! grep -q 'exec backup-copy-.*-- tar -C' "$MOCK_LOG"
  jq -e '.status == "failed" and .phase == "safely-recovered"' "$snapshot/backup-state.json"
}

@test "Pi capture uses the same 60-second readiness bound and retains failure handling" {
  export MOCK_BACKUP=true MOCK_PI=true MOCK_LAN=true MOCK_HTTPS=true MOCK_COPY_READY_FAIL=true
  set_value '.target="pi" | .cluster="recipe-db-pi" | .context="explicit-pi" |
    .storageClass="recipe-db-retained" | .timeoutSeconds=8 |
    .piStorage={node:"recipe-db-pi",expectedRootUuid:"02f61d5e-92cb-4f9c-a781-099d97795020",dataRoot:"/srv/recipe-db"} |
    .origin="https://recipes.example.org" | .https={hostname:"recipes.example.org"} |
    .secrets."acme-account-email"=(.secrets."auth-accounts.json" | sub("auth-accounts.json$"; "acme-account-email"))'
  jq '. as $config | ["recipes","images","tags"] | to_entries | {
    items:map(("00000000-0000-0000-0000-00000000000"+(.key|tostring)) as $uid |
      {metadata:{name:.value,namespace:"recipe-db",uid:$uid,
         labels:{"app.kubernetes.io/part-of":"recipe-db"}},
       spec:{storageClassName:"local-path",volumeName:("pvc-"+$uid),
         accessModes:["ReadWriteOnce"],volumeMode:"Filesystem",
         resources:{requests:{storage:$config.volumes[.value]}}},
       status:{phase:"Bound",capacity:{storage:$config.volumes[.value]}}})}' "$VALUES" > "$MOCK_LOG.pvcs"
  jq '{items:[.items[] | {apiVersion:"v1",kind:"PersistentVolume",
    metadata:{name:.spec.volumeName,resourceVersion:"1"},
    spec:{storageClassName:"local-path",capacity:{storage:.spec.resources.requests.storage},
      accessModes:["ReadWriteOnce"],volumeMode:"Filesystem",persistentVolumeReclaimPolicy:"Retain",
      hostPath:{path:("/srv/recipe-db/storage/"+.spec.volumeName+"_recipe-db_"+.metadata.name)},
      claimRef:{namespace:"recipe-db",name:.metadata.name,uid:.metadata.uid},
      nodeAffinity:{required:{nodeSelectorTerms:[{
        matchExpressions:[{key:"kubernetes.io/hostname",operator:"In",values:["recipe-db-pi"]}]
      }]}}},status:{phase:"Bound"}}]}' "$MOCK_LOG.pvcs" > "$MOCK_LOG.pvs"
  local snapshot="$FIXTURE_ROOT/backups/pi-not-ready"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [ ! -e "$snapshot/manifest.json" ]
  grep -q 'wait --for=condition=Ready pod/backup-copy-.*--timeout=60s' "$MOCK_LOG"
  [ "$(grep -c 'create -f .*copy-pod.json' "$MOCK_LOG")" -eq 1 ]
  [ ! -e "$MOCK_LOG.lease" ]
}

@test "maintenance capture readiness failure retains its existing blocked operation" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/maintenance"
  run bash .scripts/production-k3d.sh maintenance-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  export MOCK_COPY_READY_FAIL=true
  run bash .scripts/production-k3d.sh backup-capture "$VALUES" "$snapshot"
  [ "$status" -ne 0 ]
  [ ! -e "$snapshot/manifest.json" ]
  [ -e "$MOCK_LOG.lease" ]
  [ "$(grep -c 'create -f .*copy-pod.json' "$MOCK_LOG")" -eq 1 ]
  grep -q 'wait --for=condition=Ready pod/backup-copy-.*--timeout=60s' "$MOCK_LOG"
  run ! grep -q 'set env deployment/graphql MODE=production' "$MOCK_LOG"
}

@test "helper removal failure retains barrier and Lease without publishing" {
  export MOCK_BACKUP=true MOCK_COPY_DELETE_FAIL=true
  local snapshot="$FIXTURE_ROOT/backups/helper-stuck"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [ ! -e "$snapshot/manifest.json" ]
  [ -e "$MOCK_LOG.lease" ]
  jq -e '.status == "recovery-required"' "$snapshot/backup-state.json"
  run ! grep -q 'set env deployment/graphql MODE=production' "$MOCK_LOG"
}

@test "capture archives unrecognized nested authoritative data without interpreting it" {
  export MOCK_BACKUP=true
  printf 'not a recognized application format\n' > "$FIXTURE_ROOT/tar-data/tags/tags.sqlite"
  mkdir -p "$FIXTURE_ROOT/tar-data/tags/nested" "$FIXTURE_ROOT/tar-data/tags/empty"
  printf '\000opaque data\n' > "$FIXTURE_ROOT/tar-data/tags/nested/data.bin"
  local snapshot="$FIXTURE_ROOT/backups/opaque"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  jq -e 'all(.inventory[]; has("layout") | not) and
    any(.inventory[] | select(.service == "tags").files[];
      .path == "nested/data.bin") and
    any(.inventory[] | select(.service == "tags").directories[]; . == "empty") and
    any(.inventory[] | select(.service == "tags").directoryMetadata[];
      .path == "empty" and (.mode | type == "number") and
      (.uid | type == "number") and (.gid | type == "number"))' "$snapshot/manifest.json"
  [ ! -e "$MOCK_LOG.lease" ]
}

@test "captured snapshot passes the uploader's real validation and packaging boundary" {
  export MOCK_BACKUP=true
  local snapshot="$FIXTURE_ROOT/backups/publisher-boundary"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -eq 0 ]
  mkdir -p provisioning/files "$FIXTURE_ROOT/package-stage"
  cp "$BATS_TEST_DIRNAME/../../provisioning/files/backup-upload.py" provisioning/files/
  run python3 - "$snapshot" "$FIXTURE_ROOT/package-stage" << 'PY'
import importlib.util
import pathlib
import sys

module_path = pathlib.Path("provisioning/files/backup-upload.py")
spec = importlib.util.spec_from_file_location("backup_upload", module_path)
upload = importlib.util.module_from_spec(spec)
spec.loader.exec_module(upload)
snapshot = pathlib.Path(sys.argv[1])
stage = pathlib.Path(sys.argv[2])
manifest = upload.validate_snapshot(snapshot)
package = upload.create_package(
    snapshot, stage, manifest, "pi-rehearsal", upload.DEFAULT_MAX_STAGING_BYTES)
assert (stage / package["manifest"]).is_file()
assert (stage / package["archive"]).is_file()
print(package["backupId"])
PY
  [ "$status" -eq 0 ]
  [ "$output" = "$(jq -r .backupId "$snapshot/manifest.json")" ]
}

@test "capture enforces staging limit on actual archive bytes" {
  export MOCK_BACKUP=true RECIPE_DB_BACKUP_MAX_SNAPSHOT_BYTES=$((67108864 + 5000))
  local snapshot="$FIXTURE_ROOT/backups/insufficient-archive-space"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"snapshot exceeds configured staging limit"* ]]
  [ ! -e "$snapshot/manifest.json" ]
  [ ! -e "$MOCK_LOG.lease" ]
  [ "$(grep -c 'exec backup-copy-.*-- tar -C' "$MOCK_LOG")" -eq 1 ]
}

@test "prior archives and state make an otherwise fitting archive exceed the limit" {
  export MOCK_BACKUP=true RECIPE_DB_BACKUP_MAX_SNAPSHOT_BYTES=$((67108864 + 20000))
  local snapshot="$FIXTURE_ROOT/backups/prior-limit" archive_bytes state_bytes
  archive_bytes=$(tar -C "$FIXTURE_ROOT/tar-data/images" -cf - . | wc -c)
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"snapshot exceeds configured staging limit"* ]]
  [ -s "$snapshot/recipes.tar" ]
  [ ! -e "$snapshot/manifest.json" ]
  [ ! -e "$MOCK_LOG.lease" ]
  [ "$(grep -c 'exec backup-copy-.*-- tar -C' "$MOCK_LOG")" -eq 2 ]
  state_bytes=$(stat -c '%s' "$snapshot/backup-state.json")
  [ "$((archive_bytes + state_bytes))" -le 20000 ]
  [ "$((archive_bytes + state_bytes + $(stat -c '%s' "$snapshot/recipes.tar")))" -gt 20000 ]
}

@test "capture counts state even when the first archive alone fits" {
  export MOCK_BACKUP=true RECIPE_DB_BACKUP_MAX_SNAPSHOT_BYTES
  local snapshot="$FIXTURE_ROOT/backups/state-limit" archive_bytes
  archive_bytes=$(tar -C "$FIXTURE_ROOT/tar-data/recipes" -cf - . | wc -c)
  RECIPE_DB_BACKUP_MAX_SNAPSHOT_BYTES=$((67108864 + archive_bytes))
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"snapshot exceeds configured staging limit"* ]]
  [ ! -e "$snapshot/manifest.json" ]
  [ ! -e "$MOCK_LOG.lease" ]
  [ "$(grep -c 'exec backup-copy-.*-- tar -C' "$MOCK_LOG")" -eq 1 ]
}

@test "archive writer failure propagates through capture without publishing" {
  export MOCK_BACKUP=true MOCK_REAL_PYTHON
  MOCK_REAL_PYTHON=$(command -v python3)
  cat > "$FIXTURE_ROOT/bin/python3" << 'EOF'
#!/usr/bin/env bash
if [[ ${1:-} == */write-backup-archive.py ]]; then
  cat > /dev/null
  printf 'production: simulated archive write error: No space left on device\n' >&2
  exit 1
fi
exec "$MOCK_REAL_PYTHON" "$@"
EOF
  chmod +x "$FIXTURE_ROOT/bin/python3"
  local snapshot="$FIXTURE_ROOT/backups/write-error"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"No space left on device"* ]]
  [ ! -e "$snapshot/manifest.json" ]
  [ ! -e "$MOCK_LOG.lease" ]
  [ "$(grep -c 'create -f .*copy-pod.json' "$MOCK_LOG")" -eq 1 ]
  grep -q 'get pod backup-copy-.*--ignore-not-found' "$MOCK_LOG"
  jq -e '.status == "failed" and .phase == "safely-recovered"' "$snapshot/backup-state.json"
}

@test "capture counts prior archives and expanded sparse data against the staging limit" {
  export MOCK_BACKUP=true RECIPE_DB_BACKUP_MAX_SNAPSHOT_BYTES=$((67108864 + 65536))
  truncate -s 262144 "$FIXTURE_ROOT/tar-data/tags/sparse"
  local snapshot="$FIXTURE_ROOT/backups/sparse-limit"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"snapshot exceeds configured staging limit"* ]]
  [ -s "$snapshot/recipes.tar" ]
  [ -s "$snapshot/images.tar" ]
  [ ! -e "$snapshot/manifest.json" ]
  [ ! -e "$MOCK_LOG.lease" ]
  [ "$(grep -c 'exec backup-copy-.*-- tar -C' "$MOCK_LOG")" -eq 3 ]
}

@test "maintenance entry refuses insufficient capacity before blocking writes" {
  export MOCK_BACKUP=true
  yq -i '.volumes.recipes = "99999999Gi"' "$VALUES"
  local snapshot="$FIXTURE_ROOT/backups/maintenance"
  run bash .scripts/production-k3d.sh maintenance-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"snapshot filesystem needs selected PVC capacity"* ]]
  [ ! -e "$snapshot" ]
  [ ! -e "$MOCK_LOG.lease" ]
  run ! grep -Eq ' (scale|set env|patch) deployment/' "$MOCK_LOG"
}

@test "capture respects the publisher staging bound before copying a PVC archive" {
  export MOCK_BACKUP=true RECIPE_DB_BACKUP_MAX_SNAPSHOT_BYTES=1
  local snapshot="$FIXTURE_ROOT/backups/staging-limit"
  run bash .scripts/production-k3d.sh backup-run "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"snapshot exceeds configured staging limit"* ]]
  [ ! -e "$snapshot/manifest.json" ]
  [ ! -e "$snapshot/recipes.tar" ]
  [ ! -e "$MOCK_LOG.lease" ]
  run ! grep -q 'exec backup-copy-.*-- tar -C' "$MOCK_LOG"
}
