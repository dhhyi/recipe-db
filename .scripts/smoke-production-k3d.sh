#!/usr/bin/env bash
set -Eeuo pipefail
set +x
umask 077

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
driver="$root/.scripts/production-k3d.sh"
# shellcheck source=.scripts/lib/smoke-kubernetes.sh
source "$root/.scripts/lib/smoke-kubernetes.sh"
die() { printf 'Production smoke: %s\n' "$*" >&2; exit 1; }
if [[ ${1:-} == --release-sources-from-git ]]; then shift; fi
[[ $# == 4 || $# == 6 ]] || die 'usage: smoke-production-k3d.sh [--release-sources-from-git] <absolute values.yaml> <release-artifact@sha256:digest> <absolute bearer-token-file> <absolute result.json> [--release-state <state-directory>]'
values=$1 artifact=$2 token_file=$3 result=$4
release_state=
if [[ $# == 6 ]]; then
  [[ $5 == --release-state ]] || die 'optional release state must use --release-state'
  release_state=$6
fi
for path in "$values" "$token_file" "$result"; do
  [[ $path == /* ]] || die 'all file arguments must be absolute paths'
done
[[ -r $values && -s $token_file ]] || die 'values and nonempty bearer token file must be readable'
[[ $artifact =~ ^ghcr\.io/dhhyi/recipe-db-releases@sha256:[a-f0-9]{64}$ ]] || die 'release must be an immutable release inventory digest'
[[ $result != "$values" && $result != "$token_file" && ! -L $result && ! $result -ef $values && ! $result -ef $token_file ]] || die 'result must be a separate, non-symlink file'
if [[ -n $release_state ]]; then
  [[ $release_state == /* && -d $release_state && ! -L $release_state && -r $release_state/backup-state.json && ! -L $release_state/backup-state.json ]] || die 'release state must be an absolute private state directory'
  jq -e --arg artifact "$artifact" '.status == "access-open" and .phase == "operator-reopened" and .candidate.artifact == $artifact and (.backupId | type == "string" and length > 0) and (.source.artifact | type == "string" and length > 0)' "$release_state/backup-state.json" > /dev/null || die 'release state must describe this reopened candidate and its operation holder'
fi
for tool in jq yq oras sha256sum; do command -v "$tool" > /dev/null || die "required tool not found: $tool"; done
[[ -f $driver ]] || die 'production-k3d driver not found'
[[ $(yq -r '.target' "$values") == local ]] || die 'only disposable local rehearsal targets are allowed'
bash "$driver" verify "$values"
origin=$(yq -r '.origin' "$values")
http_port=$(yq -r '.httpPort' "$values")
smoke_verifier_timeout=$(yq -r '.timeoutSeconds' "$values")
namespace=$(yq -r '.namespace' "$values")
# Consumed by smoke_verifier_run.
# shellcheck disable=SC2034
smoke_verifier_storage_class=$(yq -r '.storageClass' "$values")
smoke_verifier_retain_success=true
[[ $http_port =~ ^[0-9]+$ && $http_port -gt 1024 && $http_port -le 65535 && $origin == "http://127.0.0.1:$http_port" ]] || die 'smoke only supports the configured managed loopback rehearsal origin'
[[ $smoke_verifier_timeout =~ ^[1-9][0-9]*$ && $smoke_verifier_timeout -le 3600 ]] || die 'timeoutSeconds must be between 1 and 3600'
mkdir -p "$root/.secrets"
work="$root/.secrets/production-smoke-$$-$RANDOM"
mkdir -m 700 "$work"
smoke_verifier_resources_file="$work/retained-resources.tsv"
: > "$smoke_verifier_resources_file"
smoke_verifier_run_id=$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')
[[ $smoke_verifier_run_id =~ ^[a-f0-9]{24}$ ]] || die 'could not create smoke resource identity'
kube() { bash "$driver" kubectl "$values" "$@"; }
phase=initialization
outcome=failed
revision=
finish() {
  local rc=$?
  trap - EXIT INT TERM
  rm -f -- "$work/token"
  if (( rc != 0 )); then
    printf 'Production smoke failed during %s; fixtures, manifests, Jobs and cluster retained in %s.\n' "$phase" "$work" >&2
  fi
  jq -n --arg artifact "$artifact" --arg revision "$revision" --arg phase "$phase" --arg outcome "$outcome" --arg work "$work" \
    '{schemaVersion:2, artifact:$artifact, revision:$revision, phase:$phase, outcome:$outcome, success:($outcome == "passed"), cleanupSucceeded:($outcome == "passed"), workDirectory:$work}' > "$result" || rc=1
  exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
verify_release_operation() {
  [[ -n $release_state ]] || return 0
  local holder source_release lease
  holder=$(jq -er .backupId "$release_state/backup-state.json")
  source_release=$(jq -er .source.artifact "$release_state/backup-state.json")
  lease=$(bash "$driver" lock-status "$values") || die 'could not inspect the release operation lock'
  jq -e --arg holder "$holder" --arg release "$source_release" '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db" and .metadata.name == "recipe-db-deploy" and .metadata.namespace == "kube-system" and .metadata.annotations["recipe-db/operation"] == "backup" and .metadata.annotations["recipe-db/phase"] == "operator-reopened" and .metadata.annotations["recipe-db/release"] == $release and .spec.holderIdentity == $holder' <<< "$lease" > /dev/null || die 'release operation lock no longer matches the reopened state'
}
verify_release_operation
phase=release-identity
kube get configmap recipe-db-release -o json > "$work/deployed.json"
jq -e --arg artifact "$artifact" '.data.artifact == $artifact and (.data.revision | test("^[a-f0-9]{40}$"))' "$work/deployed.json" > /dev/null || die 'running release does not match the requested artifact'
revision=$(jq -r '.data.revision' "$work/deployed.json")
oras manifest fetch "$artifact" > "$work/artifact.json" || die 'could not fetch running release artifact'
[[ $(sha256sum "$work/artifact.json" | cut -d ' ' -f 1) == "${artifact##*sha256:}" ]] || die 'release artifact digest mismatch'
jq -e --arg revision "$revision" '.schemaVersion == 2 and .artifactType == "application/vnd.dhhyi.recipe-db.release.v1+json" and .annotations["org.opencontainers.image.source"] == "https://github.com/dhhyi/recipe-db" and .annotations["org.opencontainers.image.revision"] == $revision and (.layers | length) == 1 and .layers[0].mediaType == "application/json" and .layers[0].annotations["org.opencontainers.image.title"] == "release.json" and (.layers[0].digest | test("^sha256:[0-9a-f]{64}$")) and (.layers[0].size | type == "number" and . > 0 and . <= 1048576)' "$work/artifact.json" > /dev/null || die 'invalid release artifact'
inventory_digest=$(jq -r '.layers[0].digest' "$work/artifact.json")
oras blob fetch --output "$work/inventory.json" "${artifact%@*}@$inventory_digest" || die 'could not fetch running release inventory'
[[ $(wc -c < "$work/inventory.json") == "$(jq -r '.layers[0].size' "$work/artifact.json")" && $(sha256sum "$work/inventory.json" | cut -d ' ' -f 1) == "${inventory_digest#sha256:}" ]] || die 'release inventory digest or size mismatch'
jq -e --arg revision "$revision" '.revision == $revision' "$work/inventory.json" > /dev/null || die 'inventory revision mismatch'
phase=verifier-selection
if smoke_verifier_image "$work/inventory.json" > /dev/null; then
  :
else
  rc=$?
  if (( rc == 2 )); then
    outcome=unavailable
    phase=complete
    printf 'Production smoke: release has no verifier; checks not exercised.\n' >&2
    exit 0
  fi
  die 'declared verifier is invalid'
fi
phase=initial-readiness
kube rollout status deployment/nats "--timeout=${smoke_verifier_timeout}s" > /dev/null
kube wait --for=condition=complete job/nats-init "--timeout=${smoke_verifier_timeout}s" > /dev/null
kube get deployments -o json > "$work/deployments.json"
jq -er '.items | select(length > 0) | .[].metadata.name' "$work/deployments.json" > "$work/deployments.txt"
while IFS= read -r deployment; do kube rollout status "deployment/$deployment" "--timeout=${smoke_verifier_timeout}s" > /dev/null; done < "$work/deployments.txt"
phase=credentials
token=$(cat "$token_file")
[[ $token =~ ^[A-Za-z0-9._~+/-]+=*$ ]] || die 'bearer token is not a single valid token'
accounts_file=$(yq -r '.secrets."auth-accounts.json"' "$values")
[[ $accounts_file == /* && -r $accounts_file ]] || die 'configured auth accounts must be an absolute readable file'
jq -e --rawfile token "$token_file" 'any(.tokens[]; .secret == ($token | rtrimstr("\n")) and .role == "owner")' "$accounts_file" > /dev/null 2>&1 || die 'smoke token must match an explicit owner principal in configured auth accounts'
printf '%s' "$token" > "$work/token"
unset token
smoke_verifier_secret="smoke-owner-$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
# shellcheck disable=SC2034
smoke_verifier_secret_key=owner
kube --namespace "$namespace" create secret generic "$smoke_verifier_secret" "--from-file=owner=$work/token" > /dev/null
rm -f -- "$work/token"
for phase in seed read-only read-write unseed; do
  verify_release_operation
  manifest="$work/manifest.json"
  [[ $phase != read-write ]] || manifest="$work/read-write-manifest.json"
  smoke_verifier_run "$work/inventory.json" "$phase" "$manifest" || die "verifier $phase failed"
done
phase=cleanup
verify_release_operation
kube --namespace "$namespace" delete "secret/$smoke_verifier_secret" --wait=true > /dev/null
smoke_verifier_cleanup_retained || die 'could not clean up successful verifier resources'
phase=complete
outcome=passed
printf 'Production smoke passed; cluster retained. Result: %s\n' "$result"
