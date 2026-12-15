#!/usr/bin/env bats
# Test-local environment overrides are intentional; MOCK_LOG comes from test_helper.
# shellcheck disable=SC2030,SC2031,SC2153

load production-k3d-setup
load production-k3d-restore-setup

@test "restore status reports pending progress lease maintenance and active public reads" {
  restore_fixture
  run_restore
  [ "$status" -eq 0 ]
  run bash .scripts/production-k3d.sh restore-status "$VALUES" "$RESTORE_STATE"
  [ "$status" -eq 0 ]
  jq -e '.savedProgress.status == "awaiting-signoff"
    and .savedProgress.import.status == "complete"
    and .savedProgress.readChecks.status == "passed"
    and .savedProgress.writesMayHaveOpened == false
    and .lease.present and .lease.ownedByRestore
    and .lease.phase == "awaiting-signoff"
    and .observed.graphql.mode == "maintenance"
    and .observed.graphql.maintenanceQuery == true
    and .observed.graphql.maintenanceVerified
    and any(.observed.publicRoutes.active[];
      (.name | endswith("@kubernetescrd")))
    and .observed.publicRoutes.normalRoutesObserved
    and .writesMayHaveOpened == false' <<< "$output"
}

@test "restore status reports route uncertainty when release reconstruction fails" {
  restore_fixture
  run_restore
  [ "$status" -eq 0 ]
  export XDG_CACHE_HOME="$FIXTURE_ROOT/route-failure-cache"
  mkdir -p "$XDG_CACHE_HOME"
  export MOCK_RELEASE_PULL_FAIL=true
  run --separate-stderr bash .scripts/production-k3d.sh restore-status "$VALUES" "$RESTORE_STATE"
  [ "$status" -eq 0 ]
  [[ $stderr == *"saved public routes could not be reconstructed"* ]]
  jq -e '.observed.publicRoutes.routeConfigurationAvailable == false
    and .observed.publicRoutes.activeRoutesMatchConfiguration == null
    and .writesMayHaveOpened == true
    and (.nextAction | contains("Inspect this status and recent application writes"))' \
    <<< "$output"
}

@test "restore status compares durable state larger than a command argument" {
  restore_fixture
  run_restore
  [ "$status" -eq 0 ]
  jq '.restoreStatusRegressionPayload=("x"*140000)' \
    "$RESTORE_STATE/restore-state.json" > "$RESTORE_STATE/restore-state.next"
  mv "$RESTORE_STATE/restore-state.next" "$RESTORE_STATE/restore-state.json"
  jq '.data["restore-state.json"] |=
    (fromjson | .restoreStatusRegressionPayload=("x"*140000) | tojson)' \
    "$MOCK_LOG.cluster-restore-state" > "$MOCK_LOG.cluster-restore-state.next"
  mv "$MOCK_LOG.cluster-restore-state.next" "$MOCK_LOG.cluster-restore-state"
  run bash .scripts/production-k3d.sh restore-status "$VALUES" "$RESTORE_STATE"
  [ "$status" -eq 0 ]
  jq -e '.savedStateMatchesCluster and (.writesMayHaveOpened | not)' <<< "$output"
}

@test "restore status withholds reopening recommendation for a mismatched Lease" {
  restore_fixture
  run_restore
  [ "$status" -eq 0 ]
  local saved_lease_uid
  saved_lease_uid=$(jq -er .leaseUid "$RESTORE_STATE/restore-state.json")
  jq '.metadata.uid="replacement-lease-uid"' "$MOCK_LOG.lease" > "$MOCK_LOG.lease.next"
  mv "$MOCK_LOG.lease.next" "$MOCK_LOG.lease"
  run bash .scripts/production-k3d.sh restore-status "$VALUES" "$RESTORE_STATE"
  [ "$status" -eq 0 ]
  jq -e '.lease.present and .lease.holder != null
    and (.lease.ownedByRestore | not)
    and (.nextAction | contains("Inspect saved progress, actual access mode/routes, and Lease"))
    and (.nextAction | contains("Operator may approve reopening separately") | not)' <<< "$output"
  jq --arg uid "$saved_lease_uid" \
    '.metadata.uid=$uid | .metadata.annotations["recipe-db/phase"]="reopening"' \
    "$MOCK_LOG.lease" > "$MOCK_LOG.lease.next"
  mv "$MOCK_LOG.lease.next" "$MOCK_LOG.lease"
  run bash .scripts/production-k3d.sh restore-status "$VALUES" "$RESTORE_STATE"
  [ "$status" -eq 0 ]
  jq -e '.lease.ownedByRestore and .lease.phase == "reopening"
    and (.nextAction | contains("Inspect saved progress, actual access mode/routes, and Lease"))
    and (.nextAction | contains("Operator may approve reopening separately") | not)' <<< "$output"
}

@test "restore status fails closed when the Lease cannot be inspected" {
  restore_fixture
  run_restore
  [ "$status" -eq 0 ]
  export MOCK_RESTORE_LEASE_QUERY_FAIL=true
  run bash .scripts/production-k3d.sh restore-status "$VALUES" "$RESTORE_STATE"
  [ "$status" -ne 0 ]
  [[ $output == *"could not inspect the current restore Lease"* ]]
}

@test "restore status reports possible write exposure when maintenance cannot be queried" {
  restore_fixture
  run_restore
  [ "$status" -eq 0 ]
  export MOCK_RESTORE_HTTP_FAIL=true
  run --separate-stderr bash .scripts/production-k3d.sh restore-status "$VALUES" "$RESTORE_STATE"
  [ "$status" -eq 0 ]
  [[ $stderr == *"GraphQL probe failed"* ]]
  jq -e '.observed.graphql.mode == "maintenance"
    and .observed.graphql.maintenanceQuery == null
    and .writesMayHaveOpened == true
    and (.nextAction | contains("Inspect this status and recent application writes"))' <<< "$output"
}

@test "restore status detects exposure recorded by another operator despite stale local phase" {
  restore_fixture
  run_restore
  [ "$status" -eq 0 ]
  jq '.data["restore-state.json"] |= (fromjson | .writesMayHaveOpened=true |
    .status="reopening" | .phase="reopening" | tojson)' "$MOCK_LOG.cluster-restore-state" \
    > "$MOCK_LOG.cluster-restore-state.next"
  mv "$MOCK_LOG.cluster-restore-state.next" "$MOCK_LOG.cluster-restore-state"
  jq '(.items[] | select(.metadata.name == "graphql").spec.template.spec.containers[] |
    select(.name == "graphql").env[] | select(.name == "MODE").value)="production"' \
    "$MOCK_LOG.restore-deployments" > "$MOCK_LOG.restore-deployments.next"
  mv "$MOCK_LOG.restore-deployments.next" "$MOCK_LOG.restore-deployments"
  run bash .scripts/production-k3d.sh restore-status "$VALUES" "$RESTORE_STATE"
  [ "$status" -eq 0 ]
  jq -e '.savedProgress.status == "awaiting-signoff"
    and .savedStateMatchesCluster == false
    and .observed.graphql.mode == "production"
    and .observed.graphql.maintenanceQuery == false
    and .writesMayHaveOpened == true
    and (.nextAction | contains("Inspect this status and recent application writes"))' <<< "$output"
}

@test "restore status treats local and durable state mismatch as possible write exposure" {
  restore_fixture
  run_restore
  [ "$status" -eq 0 ]
  jq '.data["restore-state.json"] |= (fromjson | .phase="inconsistent" | tojson)' \
    "$MOCK_LOG.cluster-restore-state" > "$MOCK_LOG.cluster-restore-state.next"
  mv "$MOCK_LOG.cluster-restore-state.next" "$MOCK_LOG.cluster-restore-state"
  run bash .scripts/production-k3d.sh restore-status "$VALUES" "$RESTORE_STATE"
  [ "$status" -eq 0 ]
  jq -e '.savedProgress.writesMayHaveOpened == false
    and .savedStateMatchesCluster == false
    and .observed.graphql.maintenanceVerified
    and .observed.publicRoutes.normalRoutesObserved
    and .writesMayHaveOpened == true
    and (.nextAction | contains("Inspect this status and recent application writes"))' <<< "$output"
}

@test "restore status treats an unexpected public router as possible write exposure" {
  restore_fixture
  run_restore
  [ "$status" -eq 0 ]
  export MOCK_RESTORE_ROUTE_UNEXPECTED=true
  run bash .scripts/production-k3d.sh restore-status "$VALUES" "$RESTORE_STATE"
  [ "$status" -eq 0 ]
  jq -e '.observed.publicRoutes.configuredRoutesMatchSaved
    and (.observed.publicRoutes.activeRoutesMatchConfiguration | not)
    and (.observed.publicRoutes.normalRoutesObserved | not)
    and .writesMayHaveOpened == true
    and (.nextAction | contains("Inspect this status and recent application writes"))' <<< "$output"
  local holder
  holder=$(jq -r .holder "$RESTORE_STATE/restore-state.json")
  run bash .scripts/production-k3d.sh restore-reopen "$VALUES" "$RESTORE_STATE" \
    "OPEN-RESTORE-$RESTORE_ID-$holder"
  [ "$status" -ne 0 ]
  [[ $output == *"active public routers do not match"* ||
    $output == *"configured public routes differ"* ]]
  jq -e '.status == "awaiting-signoff" and .writesMayHaveOpened == false' \
    "$RESTORE_STATE/restore-state.json"
  [ -e "$MOCK_LOG.lease" ]
  [ ! -e "$MOCK_LOG.reopening" ]
}

@test "restore refuses reopening when an active public router has unexpected middleware" {
  restore_fixture
  run_restore
  [ "$status" -eq 0 ]
  export MOCK_RESTORE_ROUTE_MIDDLEWARE_DRIFT=true
  run bash .scripts/production-k3d.sh restore-status "$VALUES" "$RESTORE_STATE"
  [ "$status" -eq 0 ]
  jq -e '(.observed.publicRoutes.activeRoutesMatchConfiguration | not)
    and (.observed.publicRoutes.normalRoutesObserved | not)
    and .writesMayHaveOpened' <<< "$output"
  local holder
  holder=$(jq -r .holder "$RESTORE_STATE/restore-state.json")
  run bash .scripts/production-k3d.sh restore-reopen "$VALUES" "$RESTORE_STATE" \
    "OPEN-RESTORE-$RESTORE_ID-$holder"
  [ "$status" -ne 0 ]
  [[ $output == *"active public routers do not match"* ]]
  jq -e '.status == "awaiting-signoff" and .writesMayHaveOpened == false' \
    "$RESTORE_STATE/restore-state.json"
  [ -e "$MOCK_LOG.lease" ]
  [ ! -e "$MOCK_LOG.reopening" ]
}

@test "restore status rejects Kubernetes route service rule priority and set drift" {
  restore_fixture
  run_restore
  [ "$status" -eq 0 ]
  local drift
  for drift in service rule priority missing unexpected resource backend; do
    unset MOCK_RESTORE_CRD_ROUTE_RULE_DRIFT MOCK_RESTORE_CRD_ROUTE_PRIORITY_DRIFT \
      MOCK_RESTORE_CRD_ROUTE_SERVICE_DRIFT MOCK_RESTORE_CRD_ROUTE_MISSING \
      MOCK_RESTORE_CRD_ROUTE_UNEXPECTED MOCK_KUBERNETES_ROUTE_RESOURCE_DRIFT \
      MOCK_RESTORE_CRD_SERVICE_BACKEND_DRIFT
    case $drift in
      service) export MOCK_RESTORE_CRD_ROUTE_SERVICE_DRIFT=true ;;
      rule) export MOCK_RESTORE_CRD_ROUTE_RULE_DRIFT=true ;;
      priority) export MOCK_RESTORE_CRD_ROUTE_PRIORITY_DRIFT=true ;;
      missing) export MOCK_RESTORE_CRD_ROUTE_MISSING=true ;;
      unexpected) export MOCK_RESTORE_CRD_ROUTE_UNEXPECTED=true ;;
      resource) export MOCK_KUBERNETES_ROUTE_RESOURCE_DRIFT=true ;;
      backend) export MOCK_RESTORE_CRD_SERVICE_BACKEND_DRIFT=true ;;
    esac
    run bash .scripts/production-k3d.sh restore-status "$VALUES" "$RESTORE_STATE"
    [ "$status" -eq 0 ]
    jq -e '(.observed.publicRoutes.activeRoutesMatchConfiguration | not)
      and .writesMayHaveOpened' <<< "$output"
  done
  unset MOCK_RESTORE_CRD_ROUTE_RULE_DRIFT MOCK_RESTORE_CRD_ROUTE_PRIORITY_DRIFT \
    MOCK_RESTORE_CRD_ROUTE_SERVICE_DRIFT MOCK_RESTORE_CRD_ROUTE_MISSING \
    MOCK_RESTORE_CRD_ROUTE_UNEXPECTED MOCK_KUBERNETES_ROUTE_RESOURCE_DRIFT \
    MOCK_RESTORE_CRD_SERVICE_BACKEND_DRIFT
  export MOCK_RESTORE_CRD_SERVICE_BACKEND_DRIFT=true
  local holder
  holder=$(jq -r .holder "$RESTORE_STATE/restore-state.json")
  run bash .scripts/production-k3d.sh restore-reopen "$VALUES" "$RESTORE_STATE" \
    "OPEN-RESTORE-$RESTORE_ID-$holder"
  [ "$status" -ne 0 ]
  [[ $output == *"active public routers do not match"* ]]
  [ ! -e "$MOCK_LOG.reopening" ]
}
