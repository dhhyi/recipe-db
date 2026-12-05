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
  removed=$(grep -n 'get pod backup-copy-.*--ignore-not-found' "$MOCK_LOG" | head -1 | cut -d: -f1)
  resumed=$(grep -n 'scale deployment/recipes --replicas=1' "$MOCK_LOG" | tail -1 | cut -d: -f1)
  [ "$removed" -lt "$resumed" ]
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

@test "maintenance entry refuses insufficient capacity before blocking writes" {
  export MOCK_BACKUP=true
  yq -i '.volumes.recipes = "99999999Gi"' "$VALUES"
  local snapshot="$FIXTURE_ROOT/backups/maintenance"
  run bash .scripts/production-k3d.sh maintenance-enter "$VALUES" "$ARTIFACT" "$snapshot"
  [ "$status" -ne 0 ]
  [[ $output == *"snapshot filesystem needs selected PVC capacity"* ]]
  [ ! -e "$snapshot" ]
  [ ! -e "$MOCK_LOG.lease" ]
  run ! grep -Eq ' (scale|set env) deployment/' "$MOCK_LOG"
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
