#!/usr/bin/env bats
# Test-local lifecycle globals are intentionally reused across isolated Bats tests.
# shellcheck disable=SC2030,SC2031,SC2329

load test_helper

setup() {
  setup_fixture backup-recovery-k3d.sh
  mkdir -p .scripts/lib
  cp "$BATS_TEST_DIRNAME/../lib/rehearsal-k3d.sh" .scripts/lib/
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

@test "write propagation rejects a stale longer indexed name before accepting the exact token" {
  # Used by the sourced write-propagation helper.
  # shellcheck disable=SC2034
  local response="$result_directory/response.json" recipe_id=recipe-1 attempts=0
  mkdir -p "$result_directory"
  sed -n '/^verify_write_propagation() {/,/^}/p' .scripts/backup-recovery-k3d.sh \
    > write-propagation-function.sh
  # shellcheck source=/dev/null
  source ./write-propagation-function.sh
  die() {
    printf '%s\n' "$*" >&2
    exit 1
  }
  sleep() { :; }
  graphql_at() {
    if [[ $2 == mutation* ]]; then
      return 0
    fi
    jq -e '.options.q == "RecipeName" and .options.query_by == "name"
      and .options.prefix == false and .options.num_typos == 0
      and .options.split_join_tokens == "off"' <<< "$3" > /dev/null \
      || exit 1
    attempts=$((attempts + 1))
    if ((attempts == 1)); then
      printf '%s\n' '{"data":{"searchRecipes":{"recipes":[]}}}' > "$response"
    else
      printf '%s\n' '{"data":{"searchRecipes":{"recipes":[{"id":"recipe-1","name":"RecipeName"}]}}}' > "$response"
    fi
  }
  verify_fixture_recipe() { [[ $1 == values.yaml && $2 == RecipeName ]]; }
  verify_write_propagation values.yaml RecipeName
  [ "$attempts" -eq 2 ]
}

@test "each existing-cluster recovery checks write and search propagation after reopening" {
  local result_directory="$FIXTURE_ROOT/results" target_values=values.yaml
  # Used by the sourced recovery phase.
  # shellcheck disable=SC2034
  local reset_state=state package_manifest=manifest archive=archive backup_id=backup-123 recipe_name=Recipe
  local phase label suffix
  mkdir -p "$result_directory/logs"
  run_logged() {
    shift
    "$@"
  }
  release_lifecycle() { printf '%s\n' "$1" >> "$result_directory/calls"; }
  approve_restore() { printf 'approve %s\n' "$4" >> "$result_directory/calls"; }
  verify_fixture_recipe() { printf 'read %s\n' "$2" >> "$result_directory/calls"; }
  verify_write_propagation() { printf 'write %s\n' "$2" >> "$result_directory/calls"; }
  verify_preserved_storage() { printf 'storage\n' >> "$result_directory/calls"; }
  mark() { printf 'mark\n' >> "$result_directory/calls"; }
  for label in idle-site-recovery reset-again-recovery after-closeout-recovery; do
    case "$label" in
      idle-site-recovery) suffix=IdleRecovery ;;
      reset-again-recovery) suffix=ResetAgain ;;
      after-closeout-recovery) suffix=CloseoutRecovery ;;
    esac
    sed -n "/^phase=$label-restore$/,/^mark$/p" .scripts/backup-recovery-k3d.sh > recovery-phase.sh
    : > "$result_directory/calls"
    # shellcheck source=/dev/null
    source ./recovery-phase.sh
    [ "$(cat "$result_directory/calls")" = \
      "recovery-restore"$'\n'"approve $label"$'\n'"read Recipe"$'\n'"write Recipe$suffix"$'\n'"write Recipe"$'\n'"storage"$'\n'"mark" ]
  done
}

@test "failed post-reopen propagation stops the recovery phase" {
  mkdir -p "$result_directory/logs"
  sed -n '/^phase=idle-site-recovery-restore$/,/^mark$/p' .scripts/backup-recovery-k3d.sh > recovery-phase.sh
  cat > recovery-failure.sh << 'SH'
set -e
target_values=values.yaml
reset_state=state
package_manifest=manifest
archive=archive
backup_id=backup-123
recipe_name=Recipe
run_logged() { shift; "$@"; }
release_lifecycle() { :; }
approve_restore() { :; }
verify_fixture_recipe() { :; }
verify_write_propagation() { printf 'propagation failed\n'; return 1; }
verify_preserved_storage() { printf 'unexpected storage check\n'; }
mark() { printf 'unexpected completion\n'; }
source ./recovery-phase.sh
SH
  run bash recovery-failure.sh
  [ "$status" -ne 0 ]
  [[ $output == *'propagation failed'* ]]
  [[ $output != *unexpected* ]]
}

@test "normal source cluster deploy retains its current-checkout contract without immutable-source flag" {
  mkdir -p "$result_directory"
  local driver=driver.sh source_values=source.yaml release=immutable-release
  sed -n '/^phase=source-cluster/,/^graphql_at() {/p' .scripts/backup-recovery-k3d.sh \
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
oras() {
  printf '{"annotations":{"org.opencontainers.image.revision":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}\n' > "${!#}"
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
  sed -n '/^run_logged() {/,/^}/p' .scripts/backup-recovery-k3d.sh >> preflight-guards.sh
  sed -n "/^phase='release-preflight'/,/^graphql_at() {/p" .scripts/backup-recovery-k3d.sh \
    | sed '$d' >> preflight-guards.sh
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

@test "synthetic log privacy verification needs only generated owner-token credentials" {
  mkdir -p "$result_directory/secrets" "$result_directory/logs"
  printf 'private-synthetic-owner-token\n' > "$result_directory/secrets/owner-token"
  printf '{"recipeId":"private-synthetic-record"}\n' > "$result_directory/test-record.json"
  printf 'safe diagnostic\n' > "$result_directory/logs/restore.log"
  # shellcheck disable=SC2016
  sed -n '/^python3 - "\$result_directory\/secrets"/,/^PY$/p' \
    .scripts/backup-recovery-k3d.sh > privacy-step.sh
  run bash privacy-step.sh
  [ "$status" -eq 0 ]
  cat "$result_directory/secrets/owner-token" >> "$result_directory/logs/restore.log"
  run bash privacy-step.sh
  [ "$status" -ne 0 ]
  [[ $output == *"synthetic credential or test data was written to a log"* ]]
}

prepare_cleanup_harness() {
  mkdir -p "$result_directory/logs" "$result_directory/secrets" "$result_directory/snapshots" \
    "$result_directory/packages" "$result_directory/fake-remote"
  printf '[]\n' > "$result_directory/phases.json"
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

@test "fixture creation and verification follow each release's tag category schema" {
  local function_name response="$FIXTURE_ROOT/response.json" calls="$FIXTURE_ROOT/graphql-calls"
  local recipe_id='' tag_id='' image_url='' thumb_url='' graphql_http_status='' wrong_category=false
  local digest
  mkdir -p "$result_directory"
  digest=$(printf image | sha256sum | cut -d ' ' -f1)
  : > fixture-graphql-functions.sh
  for function_name in tag_category_shape create_fixture_recipe verify_fixture_recipe; do
    sed -n "/^${function_name}() {/,/^}/p" .scripts/backup-recovery-k3d.sh >> fixture-graphql-functions.sh
  done
  # shellcheck source=/dev/null
  source fixture-graphql-functions.sh
  graphql_at() {
    local values=$1 query=$2 variables=${3:-'{}'}
    printf '%s %s %s\n' "$values" "$query" "$variables" >> "$calls"
    if [[ $query == *'@skip'* ]]; then
      graphql_http_status=200
      if [[ $values == source ]]; then
        jq -n '{data:{}}' > "$response"
      else
        jq -n '{data:null,errors:[{message:"Field \"category\" of type \"TagCategory\" must have a selection of subfields"}]}' > "$response"
        return 1
      fi
    elif [[ $query == *'createRecipe'* ]]; then
      jq -n '{data:{createRecipe:{id:"recipe"}}}' > "$response"
    elif [[ $query == *'createTag'* ]]; then
      if [[ $values == source ]]; then
        [[ $query == *"\$category: TagCategory!"* ]] && jq -e '.category == "CUISINE"' <<< "$variables" > /dev/null || return 1
      else
        [[ $query == *"\$category: ID!"* ]] && jq -e '.category == "cuisine"' <<< "$variables" > /dev/null || return 1
      fi
      jq -n '{data:{createTag:{id:"tag"}}}' > "$response"
    elif [[ $query == *'addRecipeTag'* ]]; then
      jq -n '{data:{addRecipeTag:true}}' > "$response"
    elif [[ $query == *'rate('* ]]; then
      jq -n '{data:{rate:{count:1}}}' > "$response"
    elif [[ $query == *'recipe(id:'* ]]; then
      local category
      if [[ $values == source ]]; then
        [[ $query != *'category { id }'* ]] || return 1
        category='"CUISINE"'
      else
        [[ $query == *'category { id }'* ]] || return 1
        if [[ $wrong_category == true ]]; then category='{"id":"other"}'; else category='{"id":"cuisine"}'; fi
      fi
      jq -n --arg digest "$digest" --argjson category "$category" '{
        data:{recipe:{id:"recipe",name:"Fixture",method:"synthetic backup rehearsal",
          rating:{count:1,average:5},inspirations:[{url:"https://backup-e2e.invalid/fixture"}],
          tags:[{id:"tag",category:$category,name:"Fixture"}],
          image:{url:("/public/x-" + $digest + ".png"),thumbUrl:("/public/x-" + $digest + "-thumb.png")}}}
      }' > "$response"
    else
      return 1
    fi
  }
  yq() { printf 'http://example.invalid'; }
  curl() {
    while (($#)); do
      if [[ $1 == --output ]]; then
        printf image > "$2"
        return
      fi
      shift
    done
    return 1
  }
  local curl_config=unused
  create_fixture_recipe source Fixture https://backup-e2e.invalid/fixture
  [ "$recipe_id" = recipe ] && [ "$tag_id" = tag ]
  verify_fixture_recipe source Fixture
  [ "$image_url" = "/public/x-$digest.png" ]
  [ "$thumb_url" = "/public/x-$digest-thumb.png" ]
  verify_fixture_recipe candidate Fixture
  create_fixture_recipe candidate Fixture https://backup-e2e.invalid/fixture
  wrong_category=true
  run verify_fixture_recipe candidate Fixture
  [ "$status" -ne 0 ]
}

@test "fixture schema probe rejects unrelated failures before mutation" {
  local response="$FIXTURE_ROOT/response.json" graphql_http_status='' calls="$FIXTURE_ROOT/graphql-calls"
  local function_name
  : > fixture-graphql-functions.sh
  for function_name in tag_category_shape create_fixture_recipe verify_fixture_recipe; do
    sed -n "/^${function_name}() {/,/^}/p" .scripts/backup-recovery-k3d.sh >> fixture-graphql-functions.sh
  done
  # shellcheck source=/dev/null
  source fixture-graphql-functions.sh
  graphql_at() {
    printf '%s\n' "$2" >> "$calls"
    graphql_http_status=200
    jq -n '{data:null,errors:[{message:"service unavailable"}]}' > "$response"
    return 1
  }
  run create_fixture_recipe source Fixture https://backup-e2e.invalid/fixture
  [ "$status" -ne 0 ]
  [ "$(wc -l < "$calls")" -eq 1 ]
  run verify_fixture_recipe source Fixture
  [ "$status" -ne 0 ]
  [ "$(wc -l < "$calls")" -eq 2 ]
  graphql_at() {
    # Read by the dynamically sourced tag_category_shape function.
    # shellcheck disable=SC2034
    graphql_http_status=503
    jq -n '{data:null,errors:[{message:"Field \"category\" of type \"TagCategory\" must have a selection of subfields"}]}' > "$response"
    return 1
  }
  run tag_category_shape source
  [ "$status" -ne 0 ]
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
kubectl --context k3d-disposable-target exec backup-volume-recipes -- sh -ec 'set -o pipefail; tar -C /data -cf - . | wc -c'
kubectl --context k3d-disposable-target exec backup-volume-recipes -- tar -C /data -cf - .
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
        jq -e 'if .kind == "PersistentVolumeClaim" then
            .spec.storageClassName == "local-path"
            and .metadata.labels["app.kubernetes.io/part-of"] == null
          else .spec.automountServiceAccountToken == false
            and .spec.volumes[0].persistentVolumeClaim.claimName == .metadata.name
          end' "$manifest" > /dev/null
        ;;
      *" logs "*) printf '%s\n' "${SENTINEL_CONTENT:-unrelated-storage-must-survive}" ;;
      *" get pvc "*) printf '{"metadata":{"uid":"%s"}}\n' "${SENTINEL_UID:-original-uid}" ;;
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
}

@test "preservation checks reject changed application PVC and PV identities before sentinel verification" {
  use_mise_tools
  mkdir -p "$result_directory"
  export target_values=target.json driver=driver.sh
  sed -n '/^verify_preserved_storage() {/,/^}/p' .scripts/backup-recovery-k3d.sh > preserved-function.sh
  # shellcheck source=/dev/null
  source ./preserved-function.sh
  printf '[{"name":"recipes","uid":"original","volume":"pv-original"}]\n' \
    > "$result_directory/recovery-before-pvcs.json"
  bash() {
    jq -nc --arg uid "${PVC_UID:-original}" --arg volume "${PV_NAME:-pv-original}" \
      '{items:[{metadata:{name:"recipes",uid:$uid},spec:{volumeName:$volume}}]}'
  }
  sentinel_volume() { printf '%s\n' "$*" >> "$result_directory/sentinel-calls"; }
  run verify_preserved_storage unchanged
  [ "$status" -eq 0 ]
  [ "$(cat "$result_directory/sentinel-calls")" = $'recipe-db rehearsal-unrelated verify\nkube-system recipe-db-acme verify' ]
  PVC_UID=replaced run verify_preserved_storage replaced
  [ "$status" -ne 0 ]
  PV_NAME=other-volume run verify_preserved_storage rebound
  [ "$status" -ne 0 ]
  [ "$(wc -l < "$result_directory/sentinel-calls")" -eq 2 ]
}

@test "recovery isolation requires retained holder, stopped workers and every public barrier route" {
  use_mise_tools
  mkdir -p "$result_directory/state"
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
  curl() {
    if [[ ${BARRIER_FAIL:-false} == true && ${!#} == */graphql ]]; then
      printf 200
    else
      printf 503
    fi
  }
  run verify_recovery_isolation "$result_directory/state"
  [ "$status" -eq 0 ]
  LEASE_HOLDER=another-holder run verify_recovery_isolation "$result_directory/state"
  [ "$status" -ne 0 ]
  BARRIER_FAIL=true run verify_recovery_isolation "$result_directory/state"
  [ "$status" -ne 0 ]
  [[ $output == *"did not block /graphql"* ]]
  printf '{"items":[{"metadata":{"labels":{"app.kubernetes.io/part-of":"recipe-db"}},"status":{"phase":"Running"},"spec":{"volumes":[]}}]}\n' \
    > "$result_directory/pods.json"
  run verify_recovery_isolation "$result_directory/state"
  [ "$status" -ne 0 ]
  printf '{"items":[{"metadata":{},"status":{"phase":"Running"},"spec":{"volumes":[{"persistentVolumeClaim":{"claimName":"recipes"}}]}}]}\n' \
    > "$result_directory/pods.json"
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
  sed -n '/^phase=retained-release-preparation$/,/^phase=retained-failed-release$/p' \
    .scripts/backup-recovery-k3d.sh | sed '$d' > retained-release-steps.sh
  cat > retained-release-test.sh << 'SH'
set -e
target_values=target.yaml release=source candidate_release=candidate recipe_name=fixture
upload=upload.py
root=$PWD driver=driver.sh capture_command="$result_directory/capture-command"
run_logged() { shift; "$@"; }
die() { printf '%s\n' "$*" >&2; exit 1; }
mark() { :; }
sleep() { :; }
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
      [[ $4 == passed && $6 == READONLY-backup-1-2-passed ]]
      jq -e '.status == "release-ready" and .phase == "ready"' "$2/backup-state.json" > /dev/null
      grep -Fxq 'fixture-read' "$result_directory/operations"
      printf '{"readOnlyCheck":{"outcome":"passed"}}\n' > "$2/backup-state.json" ;;
    release-reopen)
      jq -e '.readOnlyCheck.outcome == "passed"' "$2/backup-state.json" > /dev/null ;;
    release-website-result) : ;;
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
verify_fixture_recipe() {
  printf 'fixture-read\n' >> "$result_directory/operations"
  [[ ${FAIL_READ:-false} != true ]]
}
source ./retained-release-steps.sh
SH
  run bash retained-release-test.sh
  [ "$status" -eq 0 ]
  [ "$(cat "$result_directory/operations")" = $'maintenance-enter\nbackup-capture\nrelease-stage\nrelease-migration-plan\nrelease-start\nfixture-read\nrelease-readonly-result\nrelease-reopen\nfixture-read\nrelease-website-result' ]

  rm -rf "$result_directory/state/maintenance"
  : > "$result_directory/operations"
  FAIL_READ=true run bash retained-release-test.sh
  [ "$status" -ne 0 ]
  run ! grep -Eq 'release-readonly-result|release-reopen' "$result_directory/operations"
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

@test "retained failed release requires its exact phase and a successful fixture read after the failure" {
  use_mise_tools
  mkdir -p "$result_directory/logs" "$result_directory/release-state"
  local driver=driver.sh target_values=target.yaml candidate_release=candidate recipe_name=fixture
  local release_state="$result_directory/release-state" release_holder=original-holder
  sed -n '/^phase=retained-failed-release$/,/^phase=retained-failed-release-closeout$/p' \
    .scripts/backup-recovery-k3d.sh | sed '$d' > failed-release-steps.sh
  run_faulted_recovery() {
    printf 'failure\n' >> "$result_directory/order"
    jq -nc --arg phase "${FAILED_PHASE:-post-release-backup-failed}" \
      '{status:"recovery-required",phase:$phase}' > "$release_state/backup-state.json"
  }
  verify_preserved_storage() { return 0; }
  bash() { printf '{"metadata":{"uid":"original-uid"},"spec":{"holderIdentity":"original-holder"}}\n'; }
  verify_fixture_recipe() {
    printf 'normal-read\n' >> "$result_directory/order"
    [[ ${READ_FAIL:-false} != true ]]
  }
  mark() { printf 'verified\n' >> "$result_directory/order"; }
  {
    printf 'set -e\n'
    declare -p result_directory driver target_values candidate_release recipe_name release_state release_holder
    declare -f run_faulted_recovery verify_preserved_storage bash verify_fixture_recipe mark
    printf 'source ./failed-release-steps.sh\n'
  } > failed-release-harness.sh
  run command bash failed-release-harness.sh
  [ "$status" -eq 0 ]
  [ "$(cat "$result_directory/order")" = $'failure\nnormal-read\nverified' ]
  FAILED_PHASE=post-release-backup-recovery-required run command bash failed-release-harness.sh
  [ "$status" -ne 0 ]
  READ_FAIL=true run command bash failed-release-harness.sh
  [ "$status" -ne 0 ]
}
