#!/usr/bin/env bats
# Test-local lifecycle globals are intentionally reused across isolated Bats tests.
# shellcheck disable=SC2030,SC2031,SC2034,SC2329

load test_helper

setup() {
  setup_fixture backup-recovery-k3d.sh
  mkdir -p .scripts/lib
  cp "$BATS_TEST_DIRNAME/../lib/rehearsal-k3d.sh" \
    "$BATS_TEST_DIRNAME/../lib/production-restore.sh" .scripts/lib/
  export FAKE_RCLONE_ROOT="$FIXTURE_ROOT/fake-remote"
  export result_directory="$FIXTURE_ROOT/results"
  sed -n '/^release_lifecycle() {/,/^}/p' .scripts/backup-recovery-k3d.sh > release-lifecycle-function.sh
  # shellcheck source=/dev/null
  source ./release-lifecycle-function.sh
}

@test "immutable-source lifecycle dispatch preserves arguments for renders backups releases and restores" {
  local driver="$FIXTURE_ROOT/driver with spaces.sh" operation
  bash() { printf '%s\n' "$@"; }
  for operation in render backup-run maintenance-enter backup-enter backup-capture backup-exit \
    release-stage release-migration-plan release-migration-next release-start release-reopen \
    release-readonly-result release-website-result release-backup-capture release-closeout \
    restore recovery-plan recovery-reset recovery-restore; do
    run release_lifecycle "$operation" "values with spaces.yaml" "immutable artifact"
    [ "$status" -eq 0 ]
    [ "$output" = "$driver"$'\n--release-sources-from-git\n'"$operation"$'\nvalues with spaces.yaml\nimmutable artifact' ]
  done
  # shellcheck disable=SC2016
  run grep -E 'bash "\$driver" (backup|release-|restore|recovery-)' .scripts/backup-recovery-k3d.sh
  [ "$status" -eq 1 ]
}

@test "preserved PVC inventory permits only journaled verifier additions and pins their identities" {
  sed -n '/^validate_preserved_pvcs() {/,/^}/p' .scripts/backup-recovery-k3d.sh > validate-pvcs.sh
  # shellcheck source=/dev/null
  source ./validate-pvcs.sh
  local run_id=0123456789abcdef01234567
  local verifier=smoke-aaaaaaaaaaaaaaaaaaaaaaaa-manifest
  printf '[{"name":"recipes","uid":"original","volume":"pv-original"}]\n' > previous.json
  printf 'pvc\t%s\n' "$verifier" > journal.tsv
  jq -n --arg run "$run_id" --arg name "$verifier" '{items:[
    {metadata:{name:"recipes",uid:"original"},spec:{volumeName:"pv-original"}},
    {metadata:{name:$name,uid:"verifier-uid",labels:{"app.kubernetes.io/part-of":"recipe-db",
      "recipe-db/smoke-run":$run}},spec:{volumeName:"pv-verifier"}}]}' > live.json
  run validate_preserved_pvcs live.json previous.json journal.tsv "$run_id"
  [ "$status" -eq 0 ]
  jq '[.items[] | {name:.metadata.name,uid:.metadata.uid,volume:.spec.volumeName}]' live.json > observed.json
  for mutation in missing missing-verifier replaced rebound unknown wrong-run wrong-owner unjournaled verifier-replaced; do
    jq --arg mutation "$mutation" '
      if $mutation == "missing" then .items |= map(select(.metadata.name != "recipes"))
      elif $mutation == "missing-verifier" then .items |= map(select(.metadata.name == "recipes"))
      elif $mutation == "replaced" then .items[0].metadata.uid="other"
      elif $mutation == "rebound" then .items[0].spec.volumeName="other"
      elif $mutation == "unknown" then .items += [{metadata:{name:"unexpected",uid:"uid"},
        spec:{volumeName:"pv"}}]
      elif $mutation == "wrong-run" then .items[1].metadata.labels["recipe-db/smoke-run"]="other"
      elif $mutation == "wrong-owner" then .items[1].metadata.labels["app.kubernetes.io/part-of"]="other"
      elif $mutation == "unjournaled" then .items[1].metadata.name="smoke-bbbbbbbbbbbbbbbbbbbbbbbb-manifest"
      else .items[1].metadata.uid="replacement" end' live.json > changed.json
    local prior=previous.json
    [[ $mutation != verifier-replaced ]] || prior=observed.json
    run validate_preserved_pvcs changed.json "$prior" journal.tsv "$run_id"
    [ "$status" -ne 0 ]
  done
}

@test "restore handoff checks status and requires a separate explicit reopening" {
  mkdir -p "$result_directory/logs" "$result_directory/state"
  local state="$result_directory/state/restore" calls="$result_directory/calls" driver=driver.sh
  mkdir -p "$state"
  jq -n '{backupId:"backup-123",holder:"restore-holder",leaseUid:"lease-uid",
    status:"awaiting-signoff",import:{status:"complete"},
    readChecks:{status:"passed"},writesMayHaveOpened:false}' \
    > "$state/restore-state.json"
  sed -n '/^approve_restore() {/,/^}/p' .scripts/backup-recovery-k3d.sh \
    > approve-restore-function.sh
  # shellcheck source=/dev/null
  source ./approve-restore-function.sh
  run_logged() {
    local log=$1
    shift
    printf '%s\n' "$*" >> "$calls"
    if [[ $2 == restore-status ]]; then
      jq -n '{
        savedProgress:{status:"awaiting-signoff",backupId:"backup-123",
          import:{status:"complete"},readChecks:{status:"passed"}},
        lease:{ownedByRestore:true},
        observed:{graphql:{mode:"maintenance",maintenanceQuery:true},
          publicRoutes:{normalRoutesObserved:true}},
        writesMayHaveOpened:false
      }' > "$log"
    elif [[ $2 == restore-reopen ]]; then
      jq '.status="succeeded" | .phase="operator-reopened" | .writesMayHaveOpened=true' \
        "$4/restore-state.json" > "$4/restore-state.next"
      mv "$4/restore-state.next" "$4/restore-state.json"
    fi
  }
  die() {
    printf '%s\n' "$*" >&2
    exit 1
  }
  bash() {
    printf '%s\n' "$*" >> "$calls"
    [[ $1 == "$driver" && $2 == kubectl ]] || return 1
    if [[ $* != *--ignore-not-found* ]]; then
      jq -n --arg uid "${LEASE_UID:-lease-uid}" \
        '{metadata:{uid:$uid},spec:{holderIdentity:"restore-holder"}}'
    elif [[ ${LEASE_REMAINS:-false} == true ]]; then
      jq -n '{metadata:{uid:"lease-uid"},spec:{holderIdentity:"restore-holder"}}'
    fi
  }
  local response="$result_directory/response.json"
  graphql_at() {
    printf '%s\n' "graphql $*" >> "$calls"
    [[ ${GRAPHQL_FAIL:-false} != true ]] || return 1
    jq -n --argjson maintenance "${MAINTENANCE:-false}" \
      '{data:{maintenance:$maintenance}}' > "$response"
  }
  approve_restore values.yaml "$state" backup-123 rehearsal
  grep -Fq "release_lifecycle restore-status values.yaml $state" "$calls"
  grep -Fq "release_lifecycle restore-reopen values.yaml $state OPEN-RESTORE-backup-123-restore-holder" "$calls"
  grep -Fq 'get lease recipe-db-deploy --ignore-not-found -o json' "$calls"
  grep -Fq 'graphql values.yaml query { maintenance }' "$calls"
  jq -e '.status == "succeeded" and .writesMayHaveOpened' "$state/restore-state.json"

  : > "$calls"
  LEASE_UID=other run approve_restore values.yaml "$state" backup-123 rehearsal
  [ "$status" -ne 0 ]
  [[ $output == *'Lease does not match'* ]]
  run ! grep -Fq 'restore-reopen' "$calls"

  LEASE_REMAINS=true run approve_restore values.yaml "$state" backup-123 rehearsal
  [ "$status" -ne 0 ]
  [[ $output == *'Lease still exists'* ]]

  MAINTENANCE=true run approve_restore values.yaml "$state" backup-123 rehearsal
  [ "$status" -ne 0 ]
  [[ $output == *'did not enter production mode'* ]]

  printf '%s\n' '{"data":{"maintenance":false}}' > "$response"
  GRAPHQL_FAIL=true run approve_restore values.yaml "$state" backup-123 rehearsal
  [ "$status" -ne 0 ]
  [[ $output == *'did not enter production mode'* ]]
}

@test "recovery restorations use the source release verifier before reopening and after writes open" {
  local result_directory="$FIXTURE_ROOT/results" target_values=values.yaml
  local reset_state=state package_manifest=manifest archive=archive backup_id=backup-123
  local release=source-release source_inventory=source-inventory preservation_manifest=manifest.json
  local manifest_seeded=true verifier_last_status=passed
  local phase label
  mkdir -p "$result_directory/logs"
  run_logged() {
    shift
    "$@"
  }
  preservation_manifest_argument() { printf '%s' "$preservation_manifest"; }
  release_lifecycle() { printf '%s\n' "$1" >> "$result_directory/calls"; }
  approve_restore() { printf 'approve %s\n' "$4" >> "$result_directory/calls"; }
  run_release_verifier() {
    printf '%s %s %s %s\n' "$3" "$1" "$4" "$5" >> "$result_directory/calls"
    verifier_last_status=passed
  }
  verify_preserved_storage() { printf 'storage\n' >> "$result_directory/calls"; }
  mark() { printf 'mark\n' >> "$result_directory/calls"; }
  for label in idle-site-recovery reset-again-recovery after-closeout-recovery; do
    sed -n "/^phase=$label-restore$/,/^mark$/p" .scripts/backup-recovery-k3d.sh > recovery-phase.sh
    : > "$result_directory/calls"
    # shellcheck source=/dev/null
    source ./recovery-phase.sh
    [ "$(cat "$result_directory/calls")" = \
      "recovery-restore"$'\n'"read-only source-inventory manifest.json $label"$'\n'"approve $label"$'\n'"read-write source-inventory $result_directory/verifier-manifests/$label.json $label"$'\n'"storage"$'\n'"mark" ]
  done
}

@test "failed release-selected read-only stops before restore reopening" {
  mkdir -p "$result_directory/logs"
  sed -n '/^phase=idle-site-recovery-restore$/,/^mark$/p' .scripts/backup-recovery-k3d.sh > recovery-phase.sh
  cat > recovery-failure.sh << 'SH'
set -e
target_values=values.yaml
reset_state=state
package_manifest=manifest
archive=archive
backup_id=backup-123
release=source-release
source_inventory=source-inventory
preservation_manifest=manifest.json
manifest_seeded=true
preservation_manifest_argument() { printf '%s' "$preservation_manifest"; }
run_logged() { shift; "$@"; }
release_lifecycle() { :; }
run_release_verifier() {
  [[ $3 == read-only ]] || return 1
  printf 'read-only failed\n'
  return 1
}
approve_restore() { printf 'unexpected reopen\n'; }
verify_preserved_storage() { printf 'unexpected storage check\n'; }
mark() { printf 'unexpected completion\n'; }
source ./recovery-phase.sh
SH
  run bash recovery-failure.sh
  [ "$status" -ne 0 ]
  [[ $output == *'read-only failed'* ]]
  [[ $output != *unexpected* ]]
}

@test "normal source cluster deploy retains its current-checkout contract without immutable-source flag" {
  mkdir -p "$result_directory"
  local driver=driver.sh source_values=source.yaml release=immutable-release
  sed -n '/^phase=source-cluster/,/^phase=source-ratings-readiness$/p' .scripts/backup-recovery-k3d.sh \
    | sed '$d' > source-cluster-steps.sh
  run_logged() {
    shift
    "$@"
  }
  bash() { printf '%s\n' "$*" >> "$result_directory/driver-operations"; }
  docker() { printf 'disposable-source-container'; }
  mark() { return 0; }
  # shellcheck source=/dev/null
  source ./source-cluster-steps.sh
  [ "$(cat "$result_directory/driver-operations")" = $'driver.sh create-new source.yaml\ndriver.sh deploy source.yaml immutable-release' ]
}

@test "target cluster creation refuses existing clusters" {
  mkdir -p "$result_directory"
  # shellcheck disable=SC2034
  local driver=driver.sh target_values=target.yaml target_cluster=target
  # shellcheck disable=SC2016
  sed -n '/^phase=nonempty-target-refusal/,/^\[\[ \$source_container !=/p' .scripts/backup-recovery-k3d.sh \
    | sed '$d' > target-cluster-steps.sh
  run_logged() {
    shift
    "$@"
  }
  bash() { printf '%s\n' "$*" >> "$result_directory/driver-operations"; }
  docker() { printf 'disposable-target-container'; }
  # shellcheck source=/dev/null
  source ./target-cluster-steps.sh
  [ "$(cat "$result_directory/driver-operations")" = 'driver.sh create-new target.yaml' ]
}

@test "source preflight rejects current-metadata incompatibility before create while historical candidate uses immutable sources" {
  use_mise_tools
  mkdir -p "$result_directory/logs"
  export driver=driver.sh source_values=source.yaml target_values=candidate.yaml
  export release=matching-source-artifact candidate_release=historical-candidate-artifact
  cat > preflight-guards.sh << 'SH'
set -e
source ./release-lifecycle-function.sh
source_http_port=22000
target_http_port=22001
source_api_port=32000
target_api_port=32001
source_inventory="$result_directory/source-inventory.json"
candidate_inventory="$result_directory/candidate-inventory.json"
source_artifact_manifest="$result_directory/source-artifact.json"
candidate_artifact_manifest="$result_directory/candidate-artifact.json"
fetch_release_inventory() {
  printf '{"revision":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}\n' > "$3"
}
bash() {
  case "$2" in
    render)
      printf 'ordinary-source-render\n' >> "$result_directory/driver-operations"
      [[ ${SOURCE_METADATA_COMPATIBLE:-true} == true ]] ;;
    --release-sources-from-git)
      [[ $3 == render && $4 == "$target_values" && $5 == "$candidate_release" ]]
      printf 'immutable-candidate-render\n' >> "$result_directory/driver-operations" ;;
    create-new | deploy) printf '%s\n' "$2" >> "$result_directory/driver-operations" ;;
    *) return 1 ;;
  esac
}
python3() { return 0; }
docker() { printf 'disposable-source-container'; }
mark() { return 0; }
SH
  {
    sed -n '/^run_logged() {/,/^}/p' .scripts/backup-recovery-k3d.sh
    sed -n "/^phase='release-preflight'/,/^phase=source-cluster$/p" \
      .scripts/backup-recovery-k3d.sh | sed '$d'
    sed -n '/^phase=source-cluster$/,/^phase=source-ratings-readiness$/p' \
      .scripts/backup-recovery-k3d.sh | sed '$d'
  } >> preflight-guards.sh
  SOURCE_METADATA_COMPATIBLE=false run bash preflight-guards.sh
  [ "$status" -ne 0 ]
  [ "$(cat "$result_directory/driver-operations")" = ordinary-source-render ]
  : > "$result_directory/driver-operations"
  run bash preflight-guards.sh
  [ "$status" -eq 0 ]
  [ "$(cat "$result_directory/driver-operations")" = $'ordinary-source-render\nimmutable-candidate-render\ncreate-new\ndeploy' ]
}

@test "k3d rehearsal rejects mutable artifacts before creating result files or invoking tools" {
  run bash .scripts/backup-recovery-k3d.sh ghcr.io/dhhyi/recipe-db-releases:latest \
    "$FIXTURE_ROOT/results"
  [ "$status" -ne 0 ]
  [[ $output == *"immutable recipe-db release artifact"* ]]
  [ ! -e "$FIXTURE_ROOT/results" ]
}

@test "complete rehearsal requires a distinct immutable candidate for a genuine failed release" {
  local release=ghcr.io/dhhyi/recipe-db-releases@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  run bash .scripts/backup-recovery-k3d.sh "$release" "$result_directory"
  [ "$status" -ne 0 ]
  [[ $output == *"distinct immutable candidate release"* ]]
  run bash .scripts/backup-recovery-k3d.sh "$release" "$result_directory" "$release"
  [ "$status" -ne 0 ]
  [[ $output == *"distinct immutable candidate release"* ]]
  [ ! -e "$result_directory" ]
}

@test "initialization interruption reports the retained result directory" {
  use_mise_tools
  setup_mock_bin
  cat > "$FIXTURE_ROOT/bin/mkdir" << 'SH'
#!/usr/bin/env bash
if [[ ${3:-} == */secrets ]]; then
  kill -TERM "$PPID"
  exit 1
fi
exec /bin/mkdir "$@"
SH
  chmod +x "$FIXTURE_ROOT/bin/mkdir"
  local release=ghcr.io/dhhyi/recipe-db-releases@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  local candidate=ghcr.io/dhhyi/recipe-db-releases@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  run bash .scripts/backup-recovery-k3d.sh "$release" "$result_directory" "$candidate"
  [ "$status" -ne 0 ]
  [ -d "$result_directory" ]
  [[ $output == *"stopped during initialization"*"$result_directory"* ]]
}

@test "interruption during result directory creation reports its location" {
  use_mise_tools
  setup_mock_bin
  cat > "$FIXTURE_ROOT/bin/mkdir" << 'SH'
#!/usr/bin/env bash
/bin/mkdir "$@" || exit
if [[ ${3:-} == "$result_directory" ]]; then kill -TERM "$PPID"; fi
SH
  chmod +x "$FIXTURE_ROOT/bin/mkdir"
  local release=ghcr.io/dhhyi/recipe-db-releases@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  local candidate=ghcr.io/dhhyi/recipe-db-releases@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  run bash .scripts/backup-recovery-k3d.sh "$release" "$result_directory" "$candidate"
  [ "$status" -ne 0 ]
  [ -d "$result_directory" ]
  [[ $output == *"stopped during initialization"*"$result_directory"* ]]
}

@test "synthetic source and target values satisfy the real token-only production configuration contract" {
  use_mise_tools
  mkdir -p deploy work secrets "$result_directory"
  cp "$BATS_TEST_DIRNAME/../../deploy/local.yaml" deploy/
  cp "$BATS_TEST_DIRNAME/../lib/production-config.sh" .scripts/
  # shellcheck disable=SC2034
  local root="$FIXTURE_ROOT" work="$FIXTURE_ROOT/work" run_id=1234567890abcdef
  export accounts_file="$FIXTURE_ROOT/secrets/auth-accounts.json"
  printf '{"anonymous":{"role":"anonymous"},"tokens":[{"id":"owner","secret":"synthetic-token","role":"owner"}],"googleAccounts":{}}\n' > "$accounts_file"
  export oauth_client_secret="$FIXTURE_ROOT/secrets/google-oauth-client-secret"
  export oauth_cookie_secret="$FIXTURE_ROOT/secrets/oauth2-cookie-secret"
  # shellcheck source=/dev/null
  source .scripts/production-config.sh
  # shellcheck source=.scripts/lib/rehearsal-k3d.sh
  source .scripts/lib/rehearsal-k3d.sh
  sed -n '/^write_values() {/,/^}/p' .scripts/backup-recovery-k3d.sh > write-values.sh
  # shellcheck source=/dev/null
  source ./write-values.sh
  local side values
  for side in s t; do
    values="$FIXTURE_ROOT/$side.yaml"
    write_values "recipe-db-rehearsal-regression-$side" 22001 32001 "$values"
    run production_config "$values" restore
    [ "$status" -eq 0 ]
    jq -e '.runtime.googleOAuthClientId == null and
      .secrets == {"auth-accounts.json":env.accounts_file} and
      .rehearsalId == "1234567890abcdef" and
      .infrastructure.oauth2Proxy == null and .infrastructure.redis == null and
      .volumes.redis == null and .cluster == ("recipe-db-rehearsal-regression-" + $side)
      and .context == ("k3d-" + .cluster) and .origin == "http://127.0.0.1:22001"' \
      --arg side "$side" "$work/config.json"
  done
}

@test "release-selected verifiers reuse one unchanged manifest across releases and cleanup" {
  mkdir -p "$result_directory/verifier-manifests"
  : > "$result_directory/verifier-results.jsonl"
  local preservation_manifest="$result_directory/test-manifest.json"
  local preservation_manifest_digest='' verifier_last_status='' smoke_verifier_secret=secret
  local smoke_verifier_secret_key=owner source_inventory=source.json candidate_inventory=candidate.json
  sed -n '/^record_smoke_verifier_result() {/,/^}/p; /^run_release_verifier() {/,/^}/p' \
    .scripts/backup-recovery-k3d.sh > verifier-functions.sh
  # shellcheck source=/dev/null
  source ./verifier-functions.sh
  smoke_verifier_image() {
    printf '%s\n' "$1" >> "$result_directory/selected-inventories"
    printf 'image'
  }
  ensure_smoke_verifier_secret() { printf 'secret\n' >> "$result_directory/calls"; }
  smoke_verifier_run() {
    printf '%s %s %s\n' "$1" "$2" "$3" >> "$result_directory/calls"
    if [[ $2 == seed ]]; then
      printf '{"version":1,"fixture":"same"}\n' > "$3"
    else
      cmp "$preservation_manifest" "$result_directory/seed-copy.json"
    fi
  }
  run_release_verifier "$source_inventory" source-release seed "$preservation_manifest" source-seed
  [ "$verifier_last_status" = passed ]
  cp "$preservation_manifest" "$result_directory/seed-copy.json"
  preservation_manifest_digest=$(sha256sum "$preservation_manifest" | cut -d ' ' -f1)
  run_release_verifier "$source_inventory" source-release read-only "$preservation_manifest" source-read
  [ "$verifier_last_status" = passed ]
  run_release_verifier "$candidate_inventory" candidate-release read-only "$preservation_manifest" candidate-read
  [ "$verifier_last_status" = passed ]
  run_release_verifier "$source_inventory" source-release unseed "$preservation_manifest" source-unseed
  [ "$verifier_last_status" = passed ]
  [ "$(cat "$result_directory/selected-inventories")" = \
    $'source.json\nsource.json\ncandidate.json\nsource.json' ]
  [ "$(jq -sc '[.[].status] | unique' "$result_directory/verifier-results.jsonl")" = '["passed"]' ]
  [ "$(wc -l < "$result_directory/calls")" -eq 6 ]
  cmp "$preservation_manifest" "$result_directory/seed-copy.json"
}

@test "missing release verifier is recorded unavailable and never invoked or passed" {
  mkdir -p "$result_directory"
  : > "$result_directory/verifier-results.jsonl"
  exec {report_fd}> "$result_directory/warnings.log"
  local preservation_manifest="$result_directory/test-manifest.json"
  local preservation_manifest_digest=known verifier_last_status='' smoke_verifier_secret=secret
  local smoke_verifier_secret_key=owner
  printf 'unchanged manifest\n' > "$preservation_manifest"
  preservation_manifest_digest=$(sha256sum "$preservation_manifest" | cut -d ' ' -f1)
  sed -n '/^record_smoke_verifier_result() {/,/^}/p; /^run_release_verifier() {/,/^}/p' \
    .scripts/backup-recovery-k3d.sh > verifier-functions.sh
  # shellcheck source=/dev/null
  source ./verifier-functions.sh
  smoke_verifier_image() { return 2; }
  smoke_verifier_run() {
    printf 'unsupported command was invoked\n'
    return 1
  }
  ensure_smoke_verifier_secret() {
    printf 'unsupported secret was created\n'
    return 1
  }
  run run_release_verifier old-inventory old-release read-only "$preservation_manifest" old-release-read
  [ "$status" -eq 0 ]
  [[ $(cat "$result_directory/warnings.log") == *'not exercised'* ]]
  [ "$(jq -r '.status' "$result_directory/verifier-results.jsonl")" = unavailable ]
  [ "$(jq -r '.status' "$result_directory/verifier-results.jsonl")" != passed ]
  cmp "$preservation_manifest" <(printf 'unchanged manifest\n')
}

@test "source release seeds once before backup and reuses the manifest for both reads" {
  mkdir -p "$result_directory/logs"
  local source_values=source-values release=source-release source_inventory=source-inventory
  local preservation_manifest="$result_directory/test-manifest.json" manifest_seeded=false
  local verifier_last_status='' source_snapshot=snapshot
  sed -n '/^phase=source-verifier-seed$/,/^phase=source-snapshot$/p' \
    .scripts/backup-recovery-k3d.sh | sed '$d; /^source "\$root\/.scripts\/lib\/smoke-kubernetes.sh"$/d' \
    > source-seed-steps.sh
  sed -n '/^phase=source-snapshot$/,/^phase=local-fake-remote-upload$/p' \
    .scripts/backup-recovery-k3d.sh | sed '$d' >> source-seed-steps.sh
  configure_smoke_verifier_cluster() { printf 'configure %s\n' "$1" >> "$result_directory/calls"; }
  run_logged() {
    local log=$1
    shift
    "$@"
  }
  run_release_verifier() {
    printf 'verify %s %s\n' "$3" "$5" >> "$result_directory/calls"
    if [[ $3 == seed ]]; then printf '{"manifest":"same"}\n' > "$4"; fi
    verifier_last_status=passed
  }
  release_lifecycle() { printf 'backup %s\n' "$1" >> "$result_directory/calls"; }
  graphql_at() { printf 'route %s\n' "$1" >> "$result_directory/calls"; }
  mark() { printf 'mark\n' >> "$result_directory/calls"; }
  # shellcheck source=/dev/null
  source ./source-seed-steps.sh
  [ "$manifest_seeded" = true ]
  [ "$(cat "$result_directory/calls")" = \
    $'configure source-values\nverify seed source-seed\nverify read-only source-seed-read-only\nmark\nbackup backup-run\nroute source-values\nverify read-only source-backup\nmark' ]
  cmp "$preservation_manifest" <(printf '{"manifest":"same"}\n')

  rm "$preservation_manifest"
  : > "$result_directory/calls"
  manifest_seeded=false
  run_release_verifier() {
    printf 'verify %s %s\n' "$3" "$5" >> "$result_directory/calls"
    verifier_last_status=unavailable
  }
  # shellcheck source=/dev/null
  source ./source-seed-steps.sh
  [ "$manifest_seeded" = false ]
  [ ! -e "$preservation_manifest" ]
  [ "$(cat "$result_directory/calls")" = \
    $'configure source-values\nverify seed source-seed\nmark\nbackup backup-run\nmark' ]
}

@test "surviving fixture copies unseed only after scenarios and cleanup stops at first failure" {
  mkdir -p "$result_directory/logs"
  local source_values=source-values target_values=target-values
  local release=source-release source_inventory=source-inventory
  local preservation_manifest=manifest.json manifest_seeded=true verifier_last_status=''
  sed -n '/^phase=verifier-unseed$/,/^verify_owned_cluster() {/p' \
    .scripts/backup-recovery-k3d.sh | sed '$d' > verifier-cleanup-steps.sh
  configure_smoke_verifier_cluster() {
    smoke_values=$1
    namespace=recipe-db
    printf 'configure %s\n' "$1" >> "$result_directory/calls"
  }
  run_logged() {
    local log=$1
    shift
    "$@"
  }
  run_release_verifier() {
    printf 'unseed %s\n' "$5" >> "$result_directory/calls"
    [[ ! -e $result_directory/fail-unseed || $5 != source-unseed ]] || return 1
    verifier_last_status=passed
  }
  smoke_verifier_cleanup_retained() { printf 'jobs %s\n' "$smoke_values" >> "$result_directory/calls"; }
  kube() { printf 'secret %s %s\n' "$smoke_values" "$namespace" >> "$result_directory/calls"; }
  mark() { printf 'mark\n' >> "$result_directory/calls"; }
  # shellcheck source=/dev/null
  source ./verifier-cleanup-steps.sh
  [ "$(cat "$result_directory/calls")" = \
    $'configure source-values\nunseed source-unseed\nconfigure target-values\nunseed target-unseed\nconfigure source-values\njobs source-values\nsecret source-values recipe-db\nconfigure target-values\njobs target-values\nsecret target-values recipe-db\nmark' ]
  : > "$result_directory/calls"
  touch "$result_directory/fail-unseed"
  {
    printf 'set -e\n'
    declare -p result_directory source_values target_values release source_inventory
    declare -p preservation_manifest manifest_seeded verifier_last_status
    declare -f configure_smoke_verifier_cluster run_logged run_release_verifier \
      smoke_verifier_cleanup_retained kube mark
    printf 'source ./verifier-cleanup-steps.sh\n'
  } > verifier-cleanup-failure.sh
  run bash verifier-cleanup-failure.sh
  [ "$status" -ne 0 ]
  [ "$(cat "$result_directory/calls")" = $'configure source-values\nunseed source-unseed' ]
}

prepare_cleanup_harness() {
  mkdir -p "$result_directory/logs" "$result_directory/secrets" "$result_directory/snapshots" \
    "$result_directory/packages" "$result_directory/fake-remote"
  printf '[]\n' > "$result_directory/phases.json"
  : > "$result_directory/verifier-results.jsonl"
  printf 'private credential\n' > "$result_directory/secrets/token"
  printf 'private data\n' > "$result_directory/snapshots/data"
  printf 'private package\n' > "$result_directory/packages/data"
  printf 'private remote\n' > "$result_directory/fake-remote/data"
  printf 'private log\n' > "$result_directory/logs/data"
  touch "$FIXTURE_ROOT/source-present" "$FIXTURE_ROOT/target-present"
  cat > cleanup-harness.sh << 'SH'
set -Eeuo pipefail
source_cluster=source
target_cluster=target
source_container=id-source
target_container=id-target
source_values=source-values
target_values=target-values
driver=driver
root=$FIXTURE_ROOT
result_created=true
finish_signal=0
exec {report_fd}>&2
source_cleanup=not-attempted
target_cleanup=not-attempted
files_cleanup=not-attempted
active_cleanup_pid=''
cleanup_succeeded=true
phase=test
started=now
started_epoch=$(date +%s)
release=release
candidate_release=candidate
revision=revision
backup_id=backup
source_http_port=0
target_http_port=0
source_api_port=0
target_api_port=0
docker() {
  if [[ $1 == inspect ]]; then
    [[ $2 == --format ]]
    case $4 in
      k3d-source-server-0) [[ ${MISMATCH:-} != source ]] && echo id-source || echo foreign ;;
      k3d-target-server-0) [[ ${MISMATCH:-} != target ]] && echo id-target || echo foreign ;;
    esac
  else
    case "${*: -1}" in
      id=id-source) [[ ! -e $FIXTURE_ROOT/source-present && ${REMAIN_ID:-} != true ]] || echo id-source ;;
      id=id-target) [[ ! -e $FIXTURE_ROOT/target-present ]] || echo id-target ;;
      label=k3d.cluster=source) [[ ! -e $FIXTURE_ROOT/source-present && ${REMAIN_LABEL:-} != true ]] || echo id-source ;;
      label=k3d.cluster=target) [[ ! -e $FIXTURE_ROOT/target-present ]] || echo id-target ;;
    esac
    return 0
  fi
}
k3d() {
  [[ ${LIST_FAIL:-} != true ]] || return 1
  jq -n --argjson source "$([[ -e $FIXTURE_ROOT/source-present ]] && echo true || echo false)" \
    --argjson target "$([[ -e $FIXTURE_ROOT/target-present ]] && echo true || echo false)" \
    '[if $source then {name:"source"} else empty end, if $target then {name:"target"} else empty end]'
}
bash() {
  [[ $1 == driver ]]
  local operation=$2 values=$3 cluster=${3%-values}
  printf '%s %s\n' "$operation" "$cluster" >> "$FIXTURE_ROOT/calls"
  if [[ ${REAL_SIGNAL:-} == true && $operation == delete ]]; then
    command bash "$@"
    return
  fi
  if [[ $operation == verify ]]; then
    [[ ${UNVERIFIED:-} != "$cluster" ]]
  else
    [[ $4 == "DELETE-$cluster-AND-ALL-DATA" ]]
    if [[ ${KILL_DRIVER:-} == "$cluster" ]]; then kill -KILL $$; fi
    if [[ ${INTERRUPT_DELETE:-} == "$cluster" ]]; then kill -TERM $$; return 1; fi
    [[ ${FAIL_DELETE:-} != "$cluster" ]] || return 1
    [[ ${KEEP_CLUSTER:-} == "$cluster" ]] || rm "$FIXTURE_ROOT/$cluster-present"
  fi
}
rm() {
  if [[ ${1:-} == -rf && ${FAIL_FILE:-} == "${*: -1}" ]]; then return 1; fi
  command rm "$@"
}
if [[ ${SIGNAL_ON_LAUNCH:-} == true ]]; then
  setsid() { kill -TERM "$$"; exec setsid "$@"; }
fi
df() {
  if [[ ${SIGNAL_RESULT:-} == true ]]; then kill -TERM "$$"; fi
  command df "$@"
}
export -f bash rm
jq() {
  if [[ ${FAIL_RESULT:-} == true && ${1:-} == -n && ${2:-} == --arg && ${3:-} == release ]]; then
    return 1
  fi
  command jq "$@"
}
SH
  sed -n '/^mark() {/,/^}/p; /^write_result() {/,/^}/p; /^finish() {/,/^}/p; /^interrupt() {/,/^}/p; /^verify_owned_cluster() {/,/^}/p; /^run_cleanup_command() {/,/^}/p; /^delete_owned_cluster() {/,/^}/p; /^cleanup_rehearsal() {/,/^}/p' \
    .scripts/backup-recovery-k3d.sh >> cleanup-harness.sh
  cat >> cleanup-harness.sh << 'SH'
trap finish EXIT
trap 'interrupt 143' TERM
if [[ ${EARLY_FAILURE:-} == true ]]; then exit 1; fi
if [[ ${EARLY_INTERRUPT:-} == true ]]; then kill -TERM $$; fi
phase=rehearsal-cleanup
cleanup_rehearsal
mark
SH
}

@test "successful rehearsal removes verified clusters and all private files" {
  use_mise_tools
  export FIXTURE_ROOT
  prepare_cleanup_harness
  run bash cleanup-harness.sh
  [ "$status" -eq 0 ]
  [ ! -e "$FIXTURE_ROOT/source-present" ]
  [ ! -e "$FIXTURE_ROOT/target-present" ]
  [ "$(find "$result_directory" -mindepth 1 -maxdepth 1 | wc -l)" -eq 2 ]
  jq -e '.success and .cleanup == {sourceCluster:"removed",targetCluster:"removed",files:"removed"}' \
    "$result_directory/result.json"
  run ! grep -r 'private' "$result_directory"
}

@test "failure or interruption before cleanup retains clusters and private files" {
  use_mise_tools
  export FIXTURE_ROOT
  prepare_cleanup_harness
  for reason in EARLY_FAILURE EARLY_INTERRUPT; do
    run env "$reason=true" bash cleanup-harness.sh
    [ "$status" -ne 0 ]
    [ -e "$FIXTURE_ROOT/source-present" ]
    [ -e "$FIXTURE_ROOT/target-present" ]
    [ -e "$result_directory/secrets/token" ]
    [ ! -e "$FIXTURE_ROOT/calls" ]
    jq -e '.success == false and .cleanup.files == "not-attempted"' "$result_directory/result.json"
    [[ $output == *"source source: not-attempted; target target: not-attempted"* ]]
  done
}

@test "identity mismatch or failed ownership verification never deletes either cluster" {
  use_mise_tools
  export FIXTURE_ROOT
  prepare_cleanup_harness
  for reason in MISMATCH UNVERIFIED; do
    run env "$reason=target" bash cleanup-harness.sh
    [ "$status" -ne 0 ]
    [ -e "$FIXTURE_ROOT/source-present" ]
    [ -e "$FIXTURE_ROOT/target-present" ]
    [ -e "$result_directory/secrets/token" ]
    run ! grep -q '^delete ' "$FIXTURE_ROOT/calls"
  done
}

@test "failed or interrupted cleanup reports partial state and stops deleting" {
  use_mise_tools
  export FIXTURE_ROOT
  prepare_cleanup_harness
  for reason in FAIL_DELETE INTERRUPT_DELETE KEEP_CLUSTER; do
    touch "$FIXTURE_ROOT/source-present" "$FIXTURE_ROOT/target-present"
    rm -f "$result_directory/.cleanup-gate"
    run env "$reason=target" bash cleanup-harness.sh
    [ "$status" -ne 0 ]
    [ ! -e "$FIXTURE_ROOT/source-present" ]
    [ -e "$FIXTURE_ROOT/target-present" ]
    [ -e "$result_directory/secrets/token" ]
    jq -e '.success == false and .cleanup == {sourceCluster:"removed",targetCluster:"uncertain",files:"not-attempted"}' \
      "$result_directory/result.json"
    [[ $output == *"source source: removed; target target: uncertain"* ]]
  done
}

@test "first cluster deletion failure does not attempt the second cluster" {
  use_mise_tools
  export FIXTURE_ROOT
  prepare_cleanup_harness
  run env FAIL_DELETE=source bash cleanup-harness.sh
  [ "$status" -ne 0 ]
  [ -e "$FIXTURE_ROOT/source-present" ]
  [ -e "$FIXTURE_ROOT/target-present" ]
  [ -e "$result_directory/secrets/token" ]
  run ! grep -q '^delete target$' "$FIXTURE_ROOT/calls"
  jq -e '.success == false and .cleanup == {sourceCluster:"uncertain",targetCluster:"not-attempted",files:"not-attempted"}' \
    "$result_directory/result.json"
}

@test "killed cleanup driver reports possible retained private work" {
  use_mise_tools
  export FIXTURE_ROOT
  prepare_cleanup_harness
  run env KILL_DRIVER=source bash cleanup-harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"$FIXTURE_ROOT/.production-k3d."* ]]
  [ -e "$FIXTURE_ROOT/target-present" ]
  [ -e "$result_directory/secrets/token" ]
}

@test "unverified container removal stops before deleting the second cluster" {
  use_mise_tools
  export FIXTURE_ROOT
  prepare_cleanup_harness
  for reason in REMAIN_ID REMAIN_LABEL; do
    touch "$FIXTURE_ROOT/source-present" "$FIXTURE_ROOT/target-present"
    rm -f "$result_directory/.cleanup-gate"
    run env "$reason=true" bash cleanup-harness.sh
    [ "$status" -ne 0 ]
    [ -e "$FIXTURE_ROOT/target-present" ]
    [ -e "$result_directory/secrets/token" ]
    run ! grep -q '^delete target$' "$FIXTURE_ROOT/calls"
    jq -e '.success == false and .cleanup.sourceCluster == "uncertain" and .cleanup.targetCluster == "not-attempted"' \
      "$result_directory/result.json"
  done
}

@test "result writing failure cannot report success" {
  use_mise_tools
  export FIXTURE_ROOT
  prepare_cleanup_harness
  run env FAIL_RESULT=true bash cleanup-harness.sh
  [ "$status" -ne 0 ]
  [[ $output != *"rehearsal passed"* ]]
  [ ! -e "$result_directory/result.json" ]
}

@test "interruption during final result writing reports failure" {
  use_mise_tools
  export FIXTURE_ROOT
  prepare_cleanup_harness
  run env SIGNAL_RESULT=true bash cleanup-harness.sh
  [ "$status" -ne 0 ]
  [[ $output == *"stopped during complete"* ]]
  jq -e '.success == false and .cleanup.files == "removed"' "$result_directory/result.json"
}

@test "interruption during cleanup launch cannot start deletion" {
  use_mise_tools
  export FIXTURE_ROOT
  prepare_cleanup_harness
  run env SIGNAL_ON_LAUNCH=true bash cleanup-harness.sh
  [ "$status" -ne 0 ]
  [ -e "$FIXTURE_ROOT/source-present" ]
  [ -e "$FIXTURE_ROOT/target-present" ]
  [ -e "$result_directory/secrets/token" ]
  [[ $output == *"source source: uncertain; target target: not-attempted"* ]]
  run ! grep -q '^delete ' "$FIXTURE_ROOT/calls"
}

@test "signal stops an active external deletion process and retains remaining resources" {
  use_mise_tools
  export FIXTURE_ROOT
  prepare_cleanup_harness
  cat > driver << 'SH'
#!/usr/bin/env bash
echo "$$" > "$FIXTURE_ROOT/deletion-pid"
touch "$FIXTURE_ROOT/deletion-started"
sleep 30 &
echo "$!" > "$FIXTURE_ROOT/deletion-child-pid"
wait
touch "$FIXTURE_ROOT/deletion-finished"
SH
  REAL_SIGNAL=true bash cleanup-harness.sh > "$FIXTURE_ROOT/output" 2>&1 &
  local pid=$! i
  for ((i = 0; i < 100; i++)); do
    [[ -e $FIXTURE_ROOT/deletion-started && -s $FIXTURE_ROOT/deletion-child-pid ]] && break
    sleep 0.1
  done
  if [[ ! -e $FIXTURE_ROOT/deletion-started || ! -s $FIXTURE_ROOT/deletion-child-pid ]]; then
    kill -TERM "$pid"
    wait "$pid" || :
    return 1
  fi
  kill -TERM "$pid"
  local exit_status=0
  wait "$pid" || exit_status=$?
  [ "$exit_status" -ne 0 ]
  [ ! -e "$FIXTURE_ROOT/deletion-finished" ]
  local process state
  for process in "$(cat "$FIXTURE_ROOT/deletion-pid")" "$(cat "$FIXTURE_ROOT/deletion-child-pid")"; do
    if [[ -r /proc/$process/stat ]]; then
      state=$(awk '{print $3}' "/proc/$process/stat")
      [ "$state" = Z ]
    fi
  done
  [ -e "$FIXTURE_ROOT/target-present" ]
  [ -e "$result_directory/secrets/token" ]
  run ! grep -q '^delete target$' "$FIXTURE_ROOT/calls"
  jq -e '.success == false and .cleanup.sourceCluster == "uncertain" and .cleanup.targetCluster == "not-attempted"' \
    "$result_directory/result.json"
  grep -q 'source source: uncertain; target target: not-attempted' "$FIXTURE_ROOT/output"
}

@test "file cleanup failure reports partial cleanup after both verified cluster deletions" {
  use_mise_tools
  export FIXTURE_ROOT
  prepare_cleanup_harness
  run env FAIL_FILE="$result_directory/packages" bash cleanup-harness.sh
  [ "$status" -ne 0 ]
  [ ! -e "$FIXTURE_ROOT/source-present" ]
  [ ! -e "$FIXTURE_ROOT/target-present" ]
  [ -e "$result_directory/packages/data" ]
  [ -e "$result_directory/secrets/token" ]
  jq -e '.success == false and .cleanup == {sourceCluster:"removed",targetCluster:"removed",files:"partial"}' \
    "$result_directory/result.json"
}

@test "local fake rclone stores, reads and lists only its isolated remote files" {
  mkdir -p bin remote-source
  cp "$BATS_TEST_DIRNAME/fixtures/rclone-local" bin/rclone
  chmod +x bin/rclone
  printf 'package bytes\n' > remote-source/package.tar

  run bin/rclone mkdir fake-e2e:recipe-db-backups
  [ "$status" -eq 0 ]
  run bin/rclone copyto remote-source/package.tar fake-e2e:recipe-db-backups/package.tar
  [ "$status" -eq 0 ]
  run bin/rclone lsf fake-e2e:recipe-db-backups --files-only --format p
  [ "$status" -eq 0 ]
  [ "$output" = "package.tar" ]
  run bin/rclone cat fake-e2e:recipe-db-backups/package.tar
  [ "$status" -eq 0 ]
  [ "$output" = "package bytes" ]
  run bin/rclone copyto remote-source/package.tar fake-e2e:../outside
  [ "$status" -ne 0 ]
  [ ! -e "$FIXTURE_ROOT/outside" ]
}

@test "GraphQL reads retry transient routing failures but mutations never retry" {
  use_mise_tools
  sed -n '/^graphql_at() {/,/^}/p' .scripts/backup-recovery-k3d.sh > graphql-function.sh
  # shellcheck source=/dev/null
  source ./graphql-function.sh
  export request="$FIXTURE_ROOT/request.json"
  response="$FIXTURE_ROOT/response.json"
  printf '{"origin":"http://127.0.0.1"}\n' > values.json
  export curl_config="$FIXTURE_ROOT/curl.conf"
  curl() {
    printf '%s\n' "$@" > "$FIXTURE_ROOT/curl-arguments"
    printf '{"data":{}}\n' > "$response"
    printf '200'
  }
  graphql_at values.json 'query { tags { id } }'
  grep -Fxq -- '--retry' "$FIXTURE_ROOT/curl-arguments"
  grep -Fxq -- '--retry-max-time' "$FIXTURE_ROOT/curl-arguments"
  graphql_at values.json 'mutation { deleteRecipe(id: "test") }'
  run grep -Fx -- '--retry' "$FIXTURE_ROOT/curl-arguments"
  [ "$status" -eq 1 ]
}

@test "Ratings availability evidence requires the five services before and after outage" {
  use_mise_tools
  sed -n '/^ratings_graphql_state_matches() {/,/^}/p' \
    .scripts/backup-recovery-k3d.sh > ratings-state-function.sh
  # shellcheck source=/dev/null
  source ./ratings-state-function.sh
  jq -n '{
    data:{onlineServices:["ratings","images","images-edit","recipes-edit","inspirations"],
      ratings:true,images:true,editors:true,all:true}
  }' > ratings-ready.json
  jq -n '{
    data:{onlineServices:["images","images-edit","recipes-edit","inspirations"],
      ratings:false,images:true,editors:true,all:false}
  }' > ratings-unavailable.json
  ratings_graphql_state_matches ratings-ready.json ready
  ratings_graphql_state_matches ratings-unavailable.json unavailable
  ratings_graphql_state_matches ratings-ready.json recovered
  local service field
  for service in ratings images images-edit recipes-edit inspirations; do
    jq --arg service "$service" '.data.onlineServices -= [$service]' \
      ratings-ready.json > ratings-incomplete.json
    run ratings_graphql_state_matches ratings-incomplete.json ready
    [ "$status" -ne 0 ]
  done
  for service in images images-edit recipes-edit inspirations; do
    jq --arg service "$service" '.data.onlineServices -= [$service]' \
      ratings-unavailable.json > ratings-incomplete.json
    run ratings_graphql_state_matches ratings-incomplete.json unavailable
    [ "$status" -ne 0 ]
  done
  jq '.data.onlineServices += ["ratings"]' \
    ratings-unavailable.json > ratings-incomplete.json
  run ratings_graphql_state_matches ratings-incomplete.json unavailable
  [ "$status" -ne 0 ]
  for field in ratings images editors all; do
    jq --arg field "$field" '.data[$field]=false' \
      ratings-ready.json > ratings-incomplete.json
    run ratings_graphql_state_matches ratings-incomplete.json ready
    [ "$status" -ne 0 ]
  done
  for field in ratings all; do
    jq --arg field "$field" '.data[$field]=true' \
      ratings-unavailable.json > ratings-incomplete.json
    run ratings_graphql_state_matches ratings-incomplete.json unavailable
    [ "$status" -ne 0 ]
  done
  for field in images editors; do
    jq --arg field "$field" '.data[$field]=false' \
      ratings-unavailable.json > ratings-incomplete.json
    run ratings_graphql_state_matches ratings-incomplete.json unavailable
    [ "$status" -ne 0 ]
  done
}

@test "Ratings availability evidence preserves completed states after a later check fails" {
  use_mise_tools
  sed -n '/^record_ratings_availability_state() {/,/^}/p' \
    .scripts/backup-recovery-k3d.sh > ratings-record-function.sh
  sed -n '/^record_ratings_route_status() {/,/^}/p' \
    .scripts/backup-recovery-k3d.sh >> ratings-record-function.sh
  sed -n '/^write_result() {/,/^}/p' \
    .scripts/backup-recovery-k3d.sh >> ratings-record-function.sh
  # shellcheck source=/dev/null
  source ./ratings-record-function.sh
  export result_directory="$FIXTURE_ROOT/results"
  mkdir -p "$result_directory"
  printf 'null\n' > "$result_directory/ratings-availability.json"
  printf '[]\n' > "$result_directory/phases.json"
  : > "$result_directory/verifier-results.jsonl"
  jq -n '{data:{onlineServices:["ratings","images","images-edit","recipes-edit","inspirations"],
    ratings:true,images:true,editors:true,all:true}}' > ratings-ready.json
  jq -n '{data:{onlineServices:["images","images-edit","recipes-edit","inspirations"],
    ratings:false,images:true,editors:true,all:false}}' > ratings-unavailable.json
  record_ratings_availability_state ready ratings-ready.json
  record_ratings_route_status ready 200
  record_ratings_availability_state unavailable ratings-unavailable.json
  jq -e '.ready.ratings == true and .unavailable.ratings == false
    and .recovered == null and .routeStatusCodes.ready == 200
    and (.routeStatusCodes | has("unavailable") | not)' \
    "$result_directory/ratings-availability.json"

  release=test-release candidate_release=test-candidate
  source_cluster=source-cluster target_cluster=target-cluster
  backup_id=test-backup revision=test-revision
  source_container=source-container target_container=target-container
  source_http_port=3001 target_http_port=3002
  source_api_port=3003 target_api_port=3004
  phase=source-ratings-readiness started=2025-01-01T00:00:00Z
  started_epoch=$(date +%s)
  cleanup_succeeded=false source_cleanup=skipped target_cleanup=skipped
  files_cleanup=skipped
  write_result false
  jq -e '.success == false
    and .ratingsAvailability.ready.ratings == true
    and .ratingsAvailability.unavailable.ratings == false
    and .ratingsAvailability.recovered == null
    and .ratingsAvailability.routeStatusCodes.ready == 200
    and (.ratingsAvailability.routeStatusCodes | has("unavailable") | not)' \
    "$result_directory/result.json"
}

@test "rehearsal retrieves uploaded packages from the deployment remote directory" {
  export archive_name=backup.tar.gz manifest_name=backup.manifest.json
  mkdir -p "$FAKE_RCLONE_ROOT/recipe-db-backups/k3d-e2e" "$result_directory/packages"
  printf 'archive\n' > "$FAKE_RCLONE_ROOT/recipe-db-backups/k3d-e2e/$archive_name"
  printf '{}\n' > "$FAKE_RCLONE_ROOT/recipe-db-backups/k3d-e2e/$manifest_name"
  # shellcheck disable=SC2016
  sed -n '/^cp "\$FAKE_RCLONE_ROOT/p' .scripts/backup-recovery-k3d.sh > retrieve.sh
  run bash retrieve.sh
  [ "$status" -eq 0 ]
  cmp "$FAKE_RCLONE_ROOT/recipe-db-backups/k3d-e2e/$archive_name" "$result_directory/packages/$archive_name"
  cmp "$FAKE_RCLONE_ROOT/recipe-db-backups/k3d-e2e/$manifest_name" "$result_directory/packages/$manifest_name"
}

@test "package validation stores data privately rather than in diagnostic logs" {
  export root="$FIXTURE_ROOT"
  export package_manifest=manifest.json archive=backup.tar.gz backup_id=test-backup
  mkdir -p "$result_directory/logs"
  # shellcheck disable=SC2016
  sed -n '/^python3 "\$root\/.scripts\/validate-backup-package.py"/,/package-validation.log/p' \
    .scripts/backup-recovery-k3d.sh > validate-step.sh
  python3() {
    printf '{"recipeId":"synthetic-recipe-id"}\n'
    printf 'safe validator diagnostic\n' >&2
  }
  # shellcheck source=/dev/null
  source ./validate-step.sh
  grep -q 'synthetic-recipe-id' "$result_directory/validated-package.json"
  [ "$(cat "$result_directory/logs/package-validation.log")" = 'safe validator diagnostic' ]
}

@test "recovery fault injection runs the real helper before failing or interrupting only the selected cluster" {
  use_mise_tools
  mkdir -p "$result_directory" bin
  export target_values="$FIXTURE_ROOT/target.json" driver="$FIXTURE_ROOT/fault-driver.sh"
  printf '{"context":"k3d-disposable-target"}\n' > "$target_values"
  sed -n '/^run_faulted_recovery() (/,/^)/p' .scripts/backup-recovery-k3d.sh > fault-function.sh
  # shellcheck source=/dev/null
  source ./fault-function.sh
  die() {
    printf '%s\n' "$*" >&2
    return 1
  }
  cat > bin/kubectl << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$result_directory/real-kubectl"
SH
  chmod +x bin/kubectl
  export PATH="$FIXTURE_ROOT/bin:$PATH"
  cat > "$driver" << 'SH'
#!/usr/bin/env bash
set -e
[[ $1 == --release-sources-from-git ]]
kubectl --context k3d-source exec restore-volume-recipes -- tar -xpkf - --numeric-owner -C /data
kubectl --context k3d-disposable-target get pods
kubectl --context k3d-disposable-target exec restore-volume-recipes -- tar -xpkf - --numeric-owner -C /data
printf 'unexpectedly reached\n' > "$result_directory/after-fault"
SH
  local fault
  for fault in fail term; do
    phase="restore-$fault"
    run run_faulted_recovery restore "$fault" "$result_directory/$fault.log"
    [ "$status" -eq 0 ]
    [ "$(cat "$result_directory/$phase.fault")" = "$fault" ]
    [ ! -e "$result_directory/after-fault" ]
  done
  [ "$(wc -l < "$result_directory/real-kubectl")" -eq 6 ]
}

@test "interrupted reset fault is injected only after the actual configured data wipe" {
  use_mise_tools
  mkdir -p "$result_directory" bin
  export target_values="$FIXTURE_ROOT/target.json" driver="$FIXTURE_ROOT/reset-driver.sh"
  printf '{"context":"k3d-disposable-target"}\n' > "$target_values"
  sed -n '/^run_faulted_recovery() (/,/^)/p' .scripts/backup-recovery-k3d.sh > fault-function.sh
  # shellcheck source=/dev/null
  source ./fault-function.sh
  die() {
    printf '%s\n' "$*" >&2
    return 1
  }
  cat > bin/kubectl << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$result_directory/real-kubectl"
SH
  chmod +x bin/kubectl
  export PATH="$FIXTURE_ROOT/bin:$PATH"
  cat > "$driver" << 'SH'
#!/usr/bin/env bash
set -e
[[ $1 == --release-sources-from-git ]]
kubectl --context k3d-disposable-target exec restore-volume-recipes -- sh -ec 'find /data -mindepth 1 -maxdepth 1 -print -quit'
kubectl --context k3d-disposable-target exec restore-volume-recipes -- sh -ec 'test -d /data && find /data -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +'
printf 'unexpectedly reached\n' > "$result_directory/after-fault"
SH
  phase=interrupted-reset
  run run_faulted_recovery reset term "$result_directory/reset.log"
  [ "$status" -eq 0 ]
  [ "$(cat "$result_directory/$phase.fault")" = term ]
  [ ! -e "$result_directory/after-fault" ]
  [ "$(wc -l < "$result_directory/real-kubectl")" -eq 2 ]
}

@test "faulted recovery refuses a failure that happened before the requested injection" {
  use_mise_tools
  mkdir -p "$result_directory"
  export target_values="$FIXTURE_ROOT/target.json" driver="$FIXTURE_ROOT/early-failure.sh"
  printf '{"context":"k3d-disposable-target"}\n' > "$target_values"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$driver"
  sed -n '/^run_faulted_recovery() (/,/^)/p' .scripts/backup-recovery-k3d.sh > fault-function.sh
  # shellcheck source=/dev/null
  source ./fault-function.sh
  die() {
    printf '%s\n' "$*" >&2
    return 1
  }
  phase=early-failure
  run run_faulted_recovery restore fail "$result_directory/early.log"
  [ "$status" -ne 0 ]
  [[ $output == *"before the requested fault was injected"* ]]
  [ ! -e "$result_directory/$phase.fault" ]
}

@test "post-release capture fault skips capacity probes and fails only after a real archive copy" {
  use_mise_tools
  mkdir -p "$result_directory" bin
  export target_values="$FIXTURE_ROOT/target.json" driver="$FIXTURE_ROOT/backup-driver.sh"
  printf '{"context":"k3d-disposable-target"}\n' > "$target_values"
  sed -n '/^run_faulted_recovery() (/,/^)/p' .scripts/backup-recovery-k3d.sh > fault-function.sh
  # shellcheck source=/dev/null
  source ./fault-function.sh
  die() {
    printf '%s\n' "$*" >&2
    return 1
  }
  cat > bin/kubectl << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$result_directory/real-kubectl"
SH
  chmod +x bin/kubectl
  export PATH="$FIXTURE_ROOT/bin:$PATH"
  cat > "$driver" << 'SH'
#!/usr/bin/env bash
set -e
[[ $1 == --release-sources-from-git ]]
kubectl --context k3d-disposable-target exec backup-volume-recipes -- sh -ec 'set -o pipefail; tar -C /data/recipes -cf - . | wc -c'
kubectl --context k3d-disposable-target exec backup-volume-recipes -- tar -C /data/recipes -cf - .
printf 'unexpectedly reached\n' > "$result_directory/after-fault"
SH
  phase=failed-post-release-capture
  run run_faulted_recovery backup fail "$result_directory/backup.log"
  [ "$status" -eq 0 ]
  [ "$(cat "$result_directory/$phase.fault")" = fail ]
  [ ! -e "$result_directory/after-fault" ]
  [ "$(wc -l < "$result_directory/real-kubectl")" -eq 2 ]
}

@test "sentinel verification checks contents and PVC UID in app and kube-system namespaces" {
  use_mise_tools
  mkdir -p "$result_directory/logs"
  export target_values=target.json driver=driver.sh
  printf '{"infrastructure":{"maintenance":"maintenance@sha256:test"}}\n' > "$target_values"
  sed -n '/^sentinel_volume() {/,/^}/p' .scripts/backup-recovery-k3d.sh > sentinel-function.sh
  # shellcheck source=/dev/null
  source ./sentinel-function.sh
  bash() {
    printf '%s\n' "$*" >> "$result_directory/driver-calls"
    case " $* " in
      *" create -f "*)
        local manifest=${!#}
        if [[ $(jq -r '.kind' "$manifest") == PersistentVolumeClaim ]]; then
          [[ ${FAIL_STEP:-} != pvc-create ]] || return 1
        else
          [[ ${FAIL_STEP:-} != pod-create ]] || return 1
        fi
        jq -e 'if .kind == "PersistentVolumeClaim" then
            .spec.storageClassName == "local-path"
            and .metadata.labels["app.kubernetes.io/part-of"] == null
          else .spec.automountServiceAccountToken == false
            and .spec.volumes[0].persistentVolumeClaim.claimName == .metadata.name
          end' "$manifest" > /dev/null
        ;;
      *" wait "*) [[ ${FAIL_STEP:-} != wait ]] ;;
      *" logs "*)
        [[ ${FAIL_STEP:-} != logs ]] || return 1
        printf '%s\n' "${SENTINEL_CONTENT:-unrelated-storage-must-survive}"
        ;;
      *" delete pod "*) [[ ${FAIL_STEP:-} != delete ]] ;;
      *" get pvc "*)
        [[ ${FAIL_STEP:-} != get ]] || return 1
        printf '{"metadata":{"uid":"%s"}}\n' "${SENTINEL_UID:-original-uid}"
        ;;
    esac
  }
  sentinel_volume recipe-db rehearsal-unrelated create
  sentinel_volume recipe-db rehearsal-unrelated verify
  sentinel_volume kube-system recipe-db-acme create
  sentinel_volume kube-system recipe-db-acme verify
  grep -q -- '--namespace recipe-db ' "$result_directory/driver-calls"
  grep -q -- '--namespace kube-system ' "$result_directory/driver-calls"
  SENTINEL_UID=replaced-uid run sentinel_volume kube-system recipe-db-acme verify
  [ "$status" -ne 0 ]
  SENTINEL_CONTENT=overwritten run sentinel_volume recipe-db rehearsal-unrelated verify
  [ "$status" -ne 0 ]
  local step
  for step in pod-create wait logs delete get; do
    FAIL_STEP=$step run sentinel_volume recipe-db rehearsal-unrelated verify
    [ "$status" -ne 0 ]
  done
  FAIL_STEP=pvc-create run sentinel_volume recipe-db rehearsal-unrelated create
  [ "$status" -ne 0 ]
}

@test "preservation checks reject changed application PVC and PV identities before sentinel verification" {
  use_mise_tools
  mkdir -p "$result_directory"
  export target_values=target.json driver=driver.sh smoke_verifier_run_id=0123456789abcdef01234567
  sed -n '/^validate_preserved_pvcs() {/,/^}/p; /^verify_preserved_storage() {/,/^}/p' \
    .scripts/backup-recovery-k3d.sh > preserved-function.sh
  # shellcheck source=/dev/null
  source ./preserved-function.sh
  printf '[{"name":"recipes","uid":"original","volume":"pv-original"}]\n' \
    > "$result_directory/recovery-before-pvcs.json"
  : > "$result_directory/smoke-target-resources.tsv"
  bash() {
    jq -nc --arg uid "${PVC_UID:-original}" --arg volume "${PV_NAME:-pv-original}" \
      --arg run "$smoke_verifier_run_id" --argjson count "${EXTRA_PVCS:-0}" '
      {items:([{metadata:{name:"recipes",uid:$uid},spec:{volumeName:$volume}}] +
        ([range(0;$count) | {
          metadata:{name:("smoke-" + (if . == 0 then "aaaaaaaaaaaaaaaaaaaaaaaa" else "bbbbbbbbbbbbbbbbbbbbbbbb" end) + "-manifest"),
            uid:("verifier-" + tostring),labels:{"app.kubernetes.io/part-of":"recipe-db","recipe-db/smoke-run":$run}},
          spec:{volumeName:("verifier-pv-" + tostring)}}]))}'
  }
  sentinel_volume() {
    printf '%s\n' "$*" >> "$result_directory/sentinel-calls"
    [[ ${FAIL_SENTINEL:-} != "$2" ]]
  }
  run verify_preserved_storage unchanged
  [ "$status" -eq 0 ]
  [ "$(cat "$result_directory/sentinel-calls")" = $'recipe-db rehearsal-unrelated verify\nkube-system recipe-db-acme verify' ]
  PVC_UID=replaced run verify_preserved_storage replaced
  [ "$status" -ne 0 ]
  PV_NAME=other-volume run verify_preserved_storage rebound
  [ "$status" -ne 0 ]
  [ "$(wc -l < "$result_directory/sentinel-calls")" -eq 2 ]
  FAIL_SENTINEL=rehearsal-unrelated run verify_preserved_storage failed-app-sentinel
  [ "$status" -ne 0 ]
  FAIL_SENTINEL=recipe-db-acme run verify_preserved_storage failed-acme-sentinel
  [ "$status" -ne 0 ]
  printf 'pvc\tsmoke-aaaaaaaaaaaaaaaaaaaaaaaa-manifest\n' > "$result_directory/smoke-target-resources.tsv"
  EXTRA_PVCS=1 run verify_preserved_storage verifier-added
  [ "$status" -eq 0 ]
  cp "$result_directory/recovery-observed-pvcs.json" before-failure.json
  EXTRA_PVCS=0 run verify_preserved_storage verifier-missing
  [ "$status" -ne 0 ]
  printf 'pvc\tsmoke-bbbbbbbbbbbbbbbbbbbbbbbb-manifest\n' >> "$result_directory/smoke-target-resources.tsv"
  EXTRA_PVCS=2 FAIL_SENTINEL=recipe-db-acme run verify_preserved_storage verifier-failed-sentinel
  [ "$status" -ne 0 ]
  cmp before-failure.json "$result_directory/recovery-observed-pvcs.json"
}

@test "recovery isolation requires retained holder, stopped workers and every public barrier route" {
  use_mise_tools
  # shellcheck source=.scripts/lib/production-restore.sh
  source .scripts/lib/production-restore.sh
  mkdir -p "$result_directory/state" "$result_directory/logs"
  export target_values="$FIXTURE_ROOT/target.json" driver=driver.sh
  printf '{"origin":"http://127.0.0.1:22000"}\n' > "$target_values"
  printf '{"status":"recovery-required","holder":"original"}\n' \
    > "$result_directory/state/restore-state.json"
  printf '{"items":[]}\n' > "$result_directory/pods.json"
  sed -n '/^verify_recovery_isolation() {/,/^}/p; /^verify_recovery_barrier() {/,/^}/p' \
    .scripts/backup-recovery-k3d.sh > isolation-function.sh
  # shellcheck source=/dev/null
  source ./isolation-function.sh
  die() {
    printf '%s\n' "$*" >&2
    return 1
  }
  bash() {
    case " $* " in
      *" get lease "*) printf '{"spec":{"holderIdentity":"%s"}}\n' "${LEASE_HOLDER:-original}" ;;
      *" get pods "*) cat "$result_directory/pods.json" ;;
    esac
  }
  release_lifecycle() {
    [[ $# == 3 && $1 == restore-status && $2 == "$target_values" && $3 == "$result_directory/state" ]] \
      || return 1
    printf '{"observed":{"publicIngress":{"closed":%s},"publicRoutes":{"barrierValidated":%s,"activeRoutesMatchConfiguration":%s}}}\n' \
      "${PUBLIC_INGRESS_CLOSED:-true}" "${BARRIER_VALID:-true}" "${ACTIVE_ROUTES_MATCH:-true}"
  }
  curl() {
    local arg previous='' body_file='' method='' url="${*: -1}"
    for arg in "$@"; do
      case $previous in
        data)
          body_file=$arg
          previous=
          continue
          ;;
        request)
          method=$arg
          previous=
          continue
          ;;
      esac
      case $arg in
        --data-binary) previous=data ;;
        --data-binary=*) body_file=${arg#*=} ;;
        --request | -X) previous=request ;;
      esac
    done
    if [[ $url == */graphql ]]; then
      [[ -n $method || -n $body_file ]] || return 2
      [[ -n $method ]] || method=POST
      [[ $method == POST && $body_file == @* ]] || return 2
      jq -e '.query == "query { maintenance }"' "${body_file#@}" > /dev/null || return 2
    fi
    [[ -n $method ]] || method=GET
    printf '%s %s\n' "$method" "$url" >> "$result_directory/probes"
    if [[ -n ${BARRIER_CONNECT_FAIL_PATH:-} && $url == *"$BARRIER_CONNECT_FAIL_PATH" ]]; then
      return 7
    elif [[ -n ${BARRIER_FAIL_PATH:-} && $url == *"$BARRIER_FAIL_PATH" ]]; then
      printf 200
    else
      printf '%s' "${BARRIER_STATUS:-404}"
    fi
  }
  run verify_recovery_isolation "$result_directory/state"
  [ "$status" -eq 0 ]
  [ "$(cat "$result_directory/probes")" = $'GET http://127.0.0.1:22000/\nGET http://127.0.0.1:22000/public/rehearsal-missing.png\nPOST http://127.0.0.1:22000/graphql' ]
  [ "$(cat "$result_directory/recovery-barrier-query.json")" = '{"query":"query { maintenance }"}' ]
  BARRIER_CONNECT_FAIL_PATH=/graphql run verify_recovery_isolation "$result_directory/state"
  [ "$status" -eq 0 ]
  BARRIER_STATUS=200 run verify_recovery_isolation "$result_directory/state"
  [ "$status" -ne 0 ]
  [[ $output == *"unexpectedly served / with HTTP 200"* ]]
  for path in / /public/rehearsal-missing.png; do
    BARRIER_FAIL_PATH=$path run verify_recovery_isolation "$result_directory/state"
    [ "$status" -ne 0 ]
    [[ $output == *"unexpectedly served $path with HTTP 200"* ]]
  done
  BARRIER_FAIL_PATH=/graphql run verify_recovery_isolation "$result_directory/state"
  [ "$status" -ne 0 ]
  [[ $output == *"unexpectedly served GraphQL POST with HTTP 200"* ]]
  PUBLIC_INGRESS_CLOSED=false run verify_recovery_isolation "$result_directory/state"
  [ "$status" -ne 0 ]
  BARRIER_VALID=false run verify_recovery_isolation "$result_directory/state"
  [ "$status" -ne 0 ]
  ACTIVE_ROUTES_MATCH=false run verify_recovery_isolation "$result_directory/state"
  [ "$status" -ne 0 ]
  LEASE_HOLDER=another-holder run verify_recovery_isolation "$result_directory/state"
  [ "$status" -ne 0 ]
  printf '{"items":[{"metadata":{"labels":{"app.kubernetes.io/part-of":"recipe-db"}},"status":{"phase":"Running"},"spec":{"volumes":[]}}]}\n' \
    > "$result_directory/pods.json"
  run verify_recovery_isolation "$result_directory/state"
  [ "$status" -ne 0 ]
  printf '{"items":[{"metadata":{},"status":{"phase":"Running"},"spec":{"volumes":[{"persistentVolumeClaim":{"claimName":"recipes"}}]}}]}\n' \
    > "$result_directory/pods.json"
  run verify_recovery_isolation "$result_directory/state"
  [ "$status" -ne 0 ]
  jq -n '{items:(["grafana","prometheus"] | map({
    kind:"Pod",metadata:{labels:{"app.kubernetes.io/part-of":"recipe-db",
      "app.kubernetes.io/name":.}},status:{phase:"Running"},
    spec:{containers:[{name:.}],volumes:[{persistentVolumeClaim:{claimName:.}}]}}))}' \
    > "$result_directory/pods.json"
  run verify_recovery_isolation "$result_directory/state"
  [ "$status" -eq 0 ]
  jq '.items[0].spec.volumes[0].persistentVolumeClaim.claimName="recipes"' \
    "$result_directory/pods.json" > "$result_directory/unsafe-pods.json"
  mv "$result_directory/unsafe-pods.json" "$result_directory/pods.json"
  run verify_recovery_isolation "$result_directory/state"
  [ "$status" -ne 0 ]
}

@test "reset-again rehearsals refresh the consumed discard preview before every retry" {
  mkdir -p "$result_directory"
  local driver=driver.sh target_values=target.json package_manifest=manifest.json
  local archive=backup.tar backup_id=backup-test
  sed -n '/^phase=interrupted-reset-reset-again/,/^phase=reset-again-recovery-restore/p' \
    .scripts/backup-recovery-k3d.sh > retry-steps.sh
  run_logged() {
    shift
    "$@"
  }
  release_lifecycle() { printf '%s\n' "$1" >> "$result_directory/retry-operations"; }
  run_faulted_recovery() { return 0; }
  verify_recovery_isolation() { return 0; }
  verify_preserved_storage() { return 0; }
  mark() { return 0; }
  # shellcheck source=/dev/null
  source ./retry-steps.sh
  [ "$(cat "$result_directory/retry-operations")" = $'recovery-plan\nrecovery-reset\nrecovery-plan\nrecovery-reset\nrecovery-plan\nrecovery-reset' ]
}

@test "retained release captures maintenance and checks read-only data before reopening" {
  use_mise_tools
  mkdir -p "$result_directory/logs" "$result_directory/state"
  sed -n '/^phase="retained-release-preparation"$/,/^phase="retained-failed-release"$/p' \
    .scripts/backup-recovery-k3d.sh | sed '$d' > retained-release-steps.sh
  cat > retained-release-test.sh << 'SH'
set -e
target_values=target.yaml release=source candidate_release=candidate
candidate_inventory=candidate-inventory preservation_manifest=manifest.json
manifest_seeded=${MANIFEST_SEEDED:-true}
verifier_last_status=passed
preservation_manifest_argument() {
  if $manifest_seeded; then
    printf '%s' "$preservation_manifest"
  fi
}
upload=upload.py
root=$PWD driver=driver.sh capture_command="$result_directory/capture-command"
smoke_verifier_resources_file="$result_directory/target-verifier-resources.tsv"
smoke_verifier_run_id=0123456789abcdef01234567
run_logged() {
  local log=$1
  shift
  "$@" > "$log" 2>&1
}
configure_smoke_verifier_cluster() {
  [[ $1 == "$target_values" && $2 == target ]]
  : > "$smoke_verifier_resources_file"
}
die() { printf '%s\n' "$*" >&2; exit 1; }
mark() { :; }
sleep() { :; }
start_public_keepalive_probe() {
  [[ $1 == "$target_values" ]]
  printf 'keepalive-start\n' >> "$result_directory/operations"
}
finish_public_keepalive_probe() {
  printf 'keepalive-closed\n' >> "$result_directory/operations"
}
release_lifecycle() {
  local operation=$1
  shift
  printf '%s\n' "$operation" >> "$result_directory/operations"
  case "$operation" in
    maintenance-enter)
      [[ $3 == "$result_directory/state/maintenance" && ! -e $3 ]]
      mkdir "$3"
      printf '{"backupId":"backup-1-2","status":"maintenance-mode","phase":"maintenance-entered"}\n' > "$3/backup-state.json" ;;
    backup-capture)
      jq -e '.status == "maintenance-mode" and .phase == "maintenance-entered"' "$2/backup-state.json" > /dev/null
      printf '{"backupId":"backup-1-2","status":"backup-mode","phase":"upload-pending"}\n' > "$2/backup-state.json" ;;
    release-stage)
      jq -e '.status == "captured"' "$2/backup-state.json" > /dev/null
      [[ $4 == verified-upload && $5 == VERIFIED-backup-1-2-verified-upload ]] ;;
    release-migration-plan)
      printf '{"migrationResult":{"outcome":"no-migration-required"}}\n' > "$2/backup-state.json" ;;
    release-start)
      printf '{"status":"release-ready","phase":"ready"}\n' > "$2/backup-state.json" ;;
    release-readonly-result)
      [[ $4 == "${VERIFIER_STATUS:-passed}" && $6 == "READONLY-backup-1-2-$4" ]]
      [[ $4 != unavailable || $5 == *'not performed'* ]]
      jq -e '.status == "release-ready" and .phase == "ready"' "$2/backup-state.json" > /dev/null
      grep -Fxq 'verifier read-only retained-candidate-read-only' "$result_directory/operations"
      jq -nc --arg outcome "$4" '{readOnlyCheck:{outcome:$outcome}}' > "$2/backup-state.json" ;;
    release-reopen)
      jq -e --arg outcome "${VERIFIER_STATUS:-passed}" '.readOnlyCheck.outcome == $outcome' \
        "$2/backup-state.json" > /dev/null ;;
    release-website-result)
      [[ $4 == "${VERIFIER_STATUS:-passed}" && $6 == "WEBSITE-backup-1-2-$4" ]]
      [[ $4 != unavailable || $5 == *'not performed'* ]]
      grep -Fxq 'verifier read-write retained-candidate-read-write' "$result_directory/operations" ;;
    release-disposition)
      [[ $4 == accept-partial-failure && $5 == DISPOSITION-backup-1-2-accept-partial-failure ]] ;;
    *) return 1 ;;
  esac
}
python3() {
  jq -e '.status == "backup-mode" and .phase == "upload-pending"' \
    "$result_directory/state/maintenance/backup-state.json" > /dev/null
  printf '{"backupId":"backup-1-2","status":"verified-upload"}\n' > "$result_directory/state/status.json"
  printf '{"backupId":"backup-1-2","status":"captured","phase":"captured"}\n' \
    > "$result_directory/state/maintenance/backup-state.json"
}
run_release_verifier() {
  printf 'verifier %s %s\n' "$3" "$5" >> "$result_directory/operations"
  if [[ $3 == read-only ]]; then
    if $manifest_seeded; then
      [[ $4 == "$preservation_manifest" ]]
    else
      [[ -z $4 ]]
    fi
  fi
  if [[ ${TRANSIENT_READ_FAIL:-false} == true && $3 == read-only &&
    $5 == retained-candidate-read-only && ! -e $result_directory/transient-read-attempt ]]; then
    : > "$result_directory/transient-read-attempt"
    printf 'smoke verifier: Job smoke-aaaaaaaaaaaaaaaaaaaaaaaa; failure resources will be retained\n'
    printf 'configmap/smoke-aaaaaaaaaaaaaaaaaaaaaaaa-input created\n'
    printf 'smoke-test failed: GraphQL request returned errors: search service is unavailable\n'
    return 1
  fi
  [[ ${FAIL_READ:-false} != true ]] || return 1
  verifier_last_status=${VERIFIER_STATUS:-passed}
}
verify_preserved_storage() { printf 'preserve %s\n' "$1" >> "$result_directory/operations"; }
source ./retained-release-steps.sh
SH
  run bash retained-release-test.sh
  [ "$status" -eq 0 ]
  [ "$(cat "$result_directory/operations")" = $'keepalive-start\nmaintenance-enter\nkeepalive-closed\nbackup-capture\nrelease-stage\nrelease-migration-plan\nrelease-start\nverifier read-only retained-candidate-read-only\nrelease-readonly-result\nrelease-reopen\nverifier read-write retained-candidate-read-write\npreserve candidate-reopened\nrelease-website-result' ]
  printf -v expected_capture_home 'export HOME=%q' "$HOME"
  grep -Fxq "$expected_capture_home" "$result_directory/capture-command"
  printf -v expected_capture_path 'export PATH=%q:' "$(dirname "$(command -v mise)")"
  expected_capture_path+="\"\$PATH\""
  grep -Fxq "$expected_capture_path" "$result_directory/capture-command"

  rm -rf "$result_directory/state/maintenance"
  : > "$result_directory/operations"
  run env MANIFEST_SEEDED=false bash retained-release-test.sh
  if [ "$status" -ne 0 ]; then
    printf 'Harness failed without the source manifest: %s\n' "$output" >&2
    cat "$result_directory/operations" >&2
  fi
  [ "$status" -eq 0 ]
  [ "$(cat "$result_directory/operations")" = $'keepalive-start\nmaintenance-enter\nkeepalive-closed\nbackup-capture\nrelease-stage\nrelease-migration-plan\nrelease-start\nverifier read-only retained-candidate-read-only\nrelease-readonly-result\nrelease-reopen\nverifier read-write retained-candidate-read-write\npreserve candidate-reopened\nrelease-website-result' ]

  rm -rf "$result_directory/state/maintenance"
  : > "$result_directory/operations"
  run env TRANSIENT_READ_FAIL=true bash retained-release-test.sh
  [ "$status" -eq 0 ]
  [ "$(cat "$result_directory/operations")" = $'keepalive-start\nmaintenance-enter\nkeepalive-closed\nbackup-capture\nrelease-stage\nrelease-migration-plan\nrelease-start\nverifier read-only retained-candidate-read-only\nverifier read-only retained-candidate-read-only\nrelease-readonly-result\nrelease-reopen\nverifier read-write retained-candidate-read-write\npreserve candidate-reopened\nrelease-website-result' ]
  grep -Fxq 'smoke-test failed: GraphQL request returned errors: search service is unavailable' \
    "$result_directory/logs/candidate-read-only.log"
  [ ! -s "$result_directory/logs/candidate-read-only-retry.log" ]
  [ "$(cat "$result_directory/target-verifier-resources.tsv")" = \
    $'job\tsmoke-aaaaaaaaaaaaaaaaaaaaaaaa\nconfigmap\tsmoke-aaaaaaaaaaaaaaaaaaaaaaaa-input' ]

  rm -rf "$result_directory/state/maintenance"
  : > "$result_directory/operations"
  run env FAIL_READ=true bash retained-release-test.sh
  [ "$status" -ne 0 ]
  run ! grep -Eq 'release-readonly-result|release-reopen' "$result_directory/operations"

  rm -rf "$result_directory/state/maintenance"
  : > "$result_directory/operations"
  run env VERIFIER_STATUS=unavailable bash retained-release-test.sh
  [ "$status" -eq 0 ]
  [ "$(cat "$result_directory/operations")" = $'keepalive-start\nmaintenance-enter\nkeepalive-closed\nbackup-capture\nrelease-stage\nrelease-migration-plan\nrelease-start\nverifier read-only retained-candidate-read-only\nrelease-readonly-result\nrelease-reopen\nverifier read-write retained-candidate-read-write\npreserve candidate-reopened\nrelease-website-result\nrelease-disposition' ]
}

@test "retained verifier Jobs are cleaned before release closeout requires no Pods" {
  mkdir -p "$result_directory/logs" "$result_directory/state/maintenance"
  local driver=driver.sh target_values=target.yaml
  local release_state="$result_directory/state/maintenance" release_holder=backup-holder
  local release_lease_uid=lease-uid reset_state=reset-state
  local smoke_verifier_resources_file="$result_directory/target-verifier-resources.tsv"
  jq -n '{status:"recovery-required",phase:"post-release-backup-failed"}' \
    > "$release_state/backup-state.json"
  printf 'job\tsmoke-aaaaaaaaaaaaaaaaaaaaaaaa\nconfigmap\tsmoke-aaaaaaaaaaaaaaaaaaaaaaaa-input\npvc\tsmoke-bbbbbbbbbbbbbbbbbbbbbbbb-manifest\n' \
    > "$smoke_verifier_resources_file"
  sed -n '/^phase="retained-failed-release-closeout"$/,/^phase=after-closeout-reset$/p' \
    .scripts/backup-recovery-k3d.sh | sed '$d' > closeout-steps.sh
  sed -n '/^smoke_verifier_cleanup_retained_workloads() {/,/^}/p' \
    .scripts/backup-recovery-k3d.sh > cleanup-workloads-function.sh
  run_logged() {
    local log=$1
    shift
    "$@" > "$log" 2>&1
  }
  configure_smoke_verifier_cluster() {
    [[ $1 == "$target_values" && $2 == target ]]
    printf 'configured\n' >> "$result_directory/closeout-order"
  }
  smoke_verifier_cleanup_retained() {
    [ "$(cat "$smoke_verifier_resources_file")" = \
      $'job\tsmoke-aaaaaaaaaaaaaaaaaaaaaaaa\nconfigmap\tsmoke-aaaaaaaaaaaaaaaaaaaaaaaa-input' ]
    : > "$smoke_verifier_resources_file"
    printf 'cleaned\n' >> "$result_directory/closeout-order"
  }
  release_lifecycle() {
    [[ $1 == release-closeout && $2 == "$target_values" && $3 == "$release_state" ]]
    printf 'closed\n' >> "$result_directory/closeout-order"
    jq -n --arg uid "$release_lease_uid" --arg holder "$release_holder" '{
      status:"recovery-closed",phase:"recovery-closed",
      recoveryCloseout:{ownershipRetained:true,ownershipReleased:false,leaseUid:$uid,holder:$holder}
    }' > "$release_state/backup-state.json"
  }
  bash() {
    [[ $1 == "$driver" && $2 == kubectl ]]
    jq -n --arg uid "$release_lease_uid" --arg holder "$release_holder" \
      '{metadata:{uid:$uid},spec:{holderIdentity:$holder}}'
  }
  verify_retained_recovery_lease() { :; }
  verify_recovery_barrier() { :; }
  verify_preserved_storage() { :; }
  verify_recovery_refusals() { :; }
  mark() { :; }
  # shellcheck disable=SC1091
  source ./cleanup-workloads-function.sh
  # shellcheck disable=SC1091
  source ./closeout-steps.sh
  [ "$(cat "$result_directory/closeout-order")" = $'configured\ncleaned\nclosed' ]
  [ "$(cat "$smoke_verifier_resources_file")" = \
    $'pvc\tsmoke-bbbbbbbbbbbbbbbbbbbbbbbb-manifest' ]
}

@test "closeout recovery ownership checks require the exact retained UID holder operation and phase" {
  use_mise_tools
  mkdir -p "$result_directory"
  # shellcheck disable=SC2034
  local driver=driver.sh target_values=target.yaml release_holder=original-holder release_lease_uid=original-uid
  sed -n '/^verify_retained_recovery_lease() {/,/^}/p' .scripts/backup-recovery-k3d.sh > retained-function.sh
  # shellcheck source=/dev/null
  source ./retained-function.sh
  bash() {
    jq -nc --arg uid "${LEASE_UID:-original-uid}" --arg holder "${LEASE_HOLDER:-original-holder}" \
      --arg operation "${LEASE_OPERATION:-restore}" --arg phase "${LEASE_PHASE:-recovery-ready}" \
      '{metadata:{uid:$uid,annotations:{"recipe-db/operation":$operation,"recipe-db/phase":$phase}},
        spec:{holderIdentity:$holder}}'
  }
  run verify_retained_recovery_lease closeout recovery-ready
  [ "$status" -eq 0 ]
  LEASE_UID=recreated run verify_retained_recovery_lease closeout recovery-ready
  [ "$status" -ne 0 ]
  LEASE_HOLDER=another run verify_retained_recovery_lease closeout recovery-ready
  [ "$status" -ne 0 ]
  LEASE_OPERATION=backup run verify_retained_recovery_lease closeout recovery-ready
  [ "$status" -ne 0 ]
  LEASE_PHASE=unknown run verify_retained_recovery_lease closeout recovery-ready
  [ "$status" -ne 0 ]
  LEASE_PHASE=reset-ready run verify_retained_recovery_lease reset reset-ready
  [ "$status" -eq 0 ]
}

@test "public keep-alive probe verifies barrier closure on the established connection" {
  use_mise_tools
  mkdir -p logs
  cat > keepalive-server.py << 'PY'
import http.server
import pathlib
import socket
import sys
import threading

port_file = pathlib.Path(sys.argv[1])
mode = sys.argv[2]

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    requests = 0

    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        type(self).requests += 1
        if type(self).requests == 1 or mode == "keep-alive":
            body = b'{"data":{"maintenance":false}}'
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "keep-alive")
            self.end_headers()
            self.wfile.write(body)
            if type(self).requests > 1:
                threading.Thread(target=self.server.shutdown, daemon=True).start()
            return
        self.close_connection = True
        self.connection.shutdown(socket.SHUT_RDWR)
        self.connection.close()
        threading.Thread(target=self.server.shutdown, daemon=True).start()

    def log_message(self, *_):
        pass

server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
port_file.write_text(str(server.server_port))
server.serve_forever()
PY
  sed -n '/^start_public_keepalive_probe() {/,/^}/p; /^finish_public_keepalive_probe() {/,/^}/p' \
    .scripts/backup-recovery-k3d.sh > keepalive-functions.sh
  # shellcheck source=/dev/null
  source keepalive-functions.sh
  result_directory=$FIXTURE_ROOT
  local mode port_file server_pid
  for mode in closes keep-alive; do
    port_file="$FIXTURE_ROOT/keepalive-port-$mode"
    python3 keepalive-server.py "$port_file" "$mode" &
    server_pid=$!
    trap 'kill "$server_pid" 2>/dev/null || :; wait "$server_pid" 2>/dev/null || :' EXIT
    for _ in {1..100}; do
      [[ -s $port_file ]] && break
      sleep 0.1
    done
    [ -s "$port_file" ]
    printf '{"origin":"http://127.0.0.1:%s"}\n' "$(cat "$port_file")" > target.json
    start_public_keepalive_probe target.json
    [ ! -e public-keepalive-release ]
    [ ! -e public-keepalive-result.json ]
    if [[ $mode == closes ]]; then
      finish_public_keepalive_probe
      jq -e '.connectionClosed == true' public-keepalive-result.json
    else
      if finish_public_keepalive_probe; then
        printf 'keep-alive helper accepted a connection that remained usable\n' >&2
        return 1
      fi
      jq -e '.connectionClosed == false' public-keepalive-result.json
    fi
    wait "$server_pid"
    trap - EXIT
  done
}

@test "deploy and backup-enter must both refuse without mutating retained recovery resources" {
  use_mise_tools
  mkdir -p "$result_directory/logs"
  local driver=driver.sh target_values=target.yaml release=source-release
  sed -n '/^verify_recovery_refusals() {/,/^}/p' .scripts/backup-recovery-k3d.sh > refusal-function.sh
  # shellcheck source=/dev/null
  source ./refusal-function.sh
  die() {
    printf '%s\n' "$*" >&2
    return 1
  }
  recovery_guard_snapshot() { printf '%s\n' "${GUARD_STATE:-unchanged}" > "$1"; }
  bash() {
    printf '%s\n' "$*" >> "$result_directory/deploy-calls"
    [[ ${ACCEPT_DEPLOY:-false} == true ]]
  }
  release_lifecycle() {
    printf '%s\n' "$*" >> "$result_directory/backup-calls"
    if [[ ${MUTATE_BACKUP:-false} == true ]]; then GUARD_STATE=mutated; fi
    [[ ${ACCEPT_BACKUP:-false} == true ]]
  }
  run verify_recovery_refusals closeout
  [ "$status" -eq 0 ]
  [ "$(cat "$result_directory/deploy-calls")" = 'driver.sh deploy target.yaml source-release' ]
  [ "$(cat "$result_directory/backup-calls")" = "backup-enter target.yaml source-release $result_directory/state/closeout-refused-backup" ]
  ACCEPT_DEPLOY=true run verify_recovery_refusals closeout
  [ "$status" -ne 0 ]
  ACCEPT_BACKUP=true run verify_recovery_refusals closeout
  [ "$status" -ne 0 ]
  MUTATE_BACKUP=true run verify_recovery_refusals closeout
  [ "$status" -ne 0 ]
}

@test "retained failed release requires its exact phase and release-selected read-only preservation check" {
  use_mise_tools
  mkdir -p "$result_directory/logs" "$result_directory/release-state"
  local driver=driver.sh target_values=target.yaml candidate_release=candidate candidate_inventory=candidate-inventory
  local preservation_manifest=manifest.json manifest_seeded=true verifier_last_status=''
  local release_state="$result_directory/release-state" release_holder=original-holder
  preservation_manifest_argument() { printf '%s' "$preservation_manifest"; }
  sed -n '/^phase="retained-failed-release"$/,/^phase="retained-failed-release-closeout"$/p' \
    .scripts/backup-recovery-k3d.sh | sed '$d' > failed-release-steps.sh
  run_faulted_recovery() {
    printf 'failure\n' >> "$result_directory/order"
    jq -nc --arg phase "${FAILED_PHASE:-post-release-backup-failed}" \
      '{status:"recovery-required",phase:$phase}' > "$release_state/backup-state.json"
  }
  run_logged() {
    local log=$1
    shift
    "$@"
  }
  verify_preserved_storage() { return 0; }
  bash() { printf '{"metadata":{"uid":"original-uid"},"spec":{"holderIdentity":"original-holder"}}\n'; }
  run_release_verifier() {
    [[ $3 == read-only ]]
    printf 'read-only %s %s\n' "$2" "$5" >> "$result_directory/order"
    [[ ${READ_FAIL:-false} != true ]]
    verifier_last_status=passed
  }
  mark() { printf 'verified\n' >> "$result_directory/order"; }
  {
    printf 'set -e\n'
    declare -p result_directory driver target_values candidate_release candidate_inventory
    declare -p preservation_manifest manifest_seeded verifier_last_status release_state release_holder
    declare -f run_faulted_recovery run_logged verify_preserved_storage bash run_release_verifier \
      preservation_manifest_argument mark
    printf 'source ./failed-release-steps.sh\n'
  } > failed-release-harness.sh
  run command bash failed-release-harness.sh
  [ "$status" -eq 0 ]
  [ "$(cat "$result_directory/order")" = $'failure\nread-only candidate retained-failed-candidate-read-only\nverified' ]
  FAILED_PHASE=post-release-backup-recovery-required run command bash failed-release-harness.sh
  [ "$status" -ne 0 ]
  READ_FAIL=true run command bash failed-release-harness.sh
  [ "$status" -ne 0 ]
}
