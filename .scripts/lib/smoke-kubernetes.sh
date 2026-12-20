#!/usr/bin/env bash

# Source this file and call smoke_verifier_run INVENTORY COMMAND MANIFEST.
# The caller supplies kube() (the existing kubectl wrapper), namespace, work,
# smoke_verifier_timeout (seconds, 1..86400), and, for writes,
# smoke_verifier_secret and smoke_verifier_secret_key. Seed and read-write also
# require smoke_verifier_storage_class, a dynamic-provisioning StorageClass
# with reclaimPolicy Delete (not the retained production storage class).
# An orchestrator may set smoke_verifier_retain_success=true and
# smoke_verifier_resources_file to defer cleanup of successful Jobs and their
# inputs until its whole workflow succeeds, then call
# smoke_verifier_cleanup_retained. Failed and interrupted resources are always
# retained. Set smoke_verifier_private_ingress=true only when that release's
# public routes are blocked and private verifier routes have been installed.
# HTTP restore checks may instead use the cluster-only actual web entrypoint.
# Isolation probes use the separate service for the actual web entrypoint.
# The inherited kube() configuration selects the Kubernetes context.
#
# MANIFEST is an existing, unchanged input for unseed and optionally read-only.
# For seed and read-write it is a new output path; read-write uses its own
# temporary fixture manifest, never the preservation manifest. Read-only must
# not be given credentials. No caller passes credential values to this library.
# Verifier output is forwarded and saved as work/JOB.log (the verifier must
# never log credentials). Return 0 on success, 2 if the inventory has no
# smokeTest, or 1 on error, including inaccessible or incomplete results.
#
# Every invocation creates a uniquely named Job. Seed and read-write write to a
# retained PVC so partial state survives container termination, Job deadlines,
# and interruption of the caller. The Job and all resources are retained on
# failure. The reported PVC can be read later with:
# smoke_verifier_recover INVENTORY JOB OUTPUT
# This creates a recovery Pod (also retained); OUTPUT and OUTPUT.next must not
# already exist. An interrupted update may leave an additional OUTPUT.next,
# which must be inspected alongside OUTPUT before any explicit cleanup.
# Inspect and explicitly remove retained resources after investigation. The
# manifest is verifier-owned opaque data and must not contain credentials.

smoke_verifier_image() {
  local present
  present=$(jq -er '
    if type != "object" then error("invalid inventory")
    elif has("smokeTest") then "declared"
    elif .schemaVersion == 1 or .schemaVersion == 2 then "unavailable"
    else error("missing verifier in current or invalid inventory") end' "$1") || {
    echo "smoke verifier: invalid release inventory" >&2
    return 1
  }
  if [[ $present == unavailable ]]; then
    echo "smoke verifier unavailable in this release; checks not exercised" >&2
    return 2
  fi
  jq -er '.smokeTest | select(type == "string" and test("^ghcr\\.io/dhhyi/recipe-db-smoke-test@sha256:[0-9a-f]{64}$"))' "$1" || {
    echo "smoke verifier: malformed declared image" >&2
    return 1
  }
}

# Sets smoke_verifier_recovery_pod in the calling shell, if Pod creation succeeds.
smoke_verifier_recover() {
  local inventory=$1 job=$2 output=$3 image response pods node deadline next
  [[ $job =~ ^smoke-[a-f0-9]{24}$ && -n $output && ! -e $output && ! -e $output.next &&
    ${smoke_verifier_timeout:-} =~ ^[1-9][0-9]*$ && $smoke_verifier_timeout -le 86400 ]] || return 1
  image=$(smoke_verifier_image "$inventory") || return $?
  deadline=$((SECONDS + smoke_verifier_timeout))
  node=
  while ((SECONDS < deadline)); do
    pods=$(kube --namespace "$namespace" --request-timeout=30s get pods -l "job-name=$job" -o json) || return 1
    node=$(jq -r '
      if (.items | length) == 1 and
         (.items[0].status.phase == "Succeeded" or .items[0].status.phase == "Failed") and
         (.items[0].spec.nodeName | type == "string" and length > 0)
      then .items[0].spec.nodeName else empty end' <<< "$pods") || return 1
    [[ -z $node ]] || break
    sleep 1
  done
  if [[ -z $node ]]; then
    echo "smoke verifier: verifier Pod did not terminate; PVC $job-manifest retained" >&2
    return 1
  fi
  response=$(
    set -o pipefail
    jq -nc --arg prefix "$job-recover-" --arg image "$image" --arg claim "$job-manifest" --arg node "$node" '
    {apiVersion:"v1",kind:"Pod",metadata:{generateName:$prefix},
     spec:{nodeName:$node,restartPolicy:"Never",automountServiceAccountToken:false,
       containers:[{name:"reader",image:$image,command:["python","-c","import signal,sys,time; signal.signal(signal.SIGTERM, lambda *_: sys.exit(0)); time.sleep(86400)"],
         volumeMounts:[{name:"manifest",mountPath:"/manifest",readOnly:true}]}],
       volumes:[{name:"manifest",persistentVolumeClaim:{claimName:$claim,readOnly:true}}]}}' \
      | kube --namespace "$namespace" --request-timeout=30s create -f - -o json
  ) || {
    echo "smoke verifier: recovery Pod creation failed; PVC $job-manifest retained" >&2
    return 1
  }
  smoke_verifier_recovery_pod=$(jq -er '.metadata.name | select(type == "string" and length > 0)' <<< "$response") || return 1
  echo "smoke verifier: recovery Pod $smoke_verifier_recovery_pod; PVC $job-manifest retained" >&2
  kube --namespace "$namespace" --request-timeout="$((smoke_verifier_timeout + 30))s" \
    wait --for=condition=Ready "pod/$smoke_verifier_recovery_pod" --timeout="${smoke_verifier_timeout}s" >&2 || return 1
  (
    set -o noclobber
    kube --namespace "$namespace" --request-timeout=30s \
      exec "$smoke_verifier_recovery_pod" -c reader -- python -c \
      'import sys; sys.stdout.buffer.write(open("/manifest/manifest.json", "rb").read())' > "$output"
  ) || {
    echo "smoke verifier: manifest copy failed; inspect PVC $job-manifest and $output" >&2
    return 1
  }
  next=$(kube --namespace "$namespace" --request-timeout=30s exec "$smoke_verifier_recovery_pod" -c reader -- \
    python -c 'import pathlib; print("present" if pathlib.Path("/manifest/manifest.json.next").exists() else "absent")') || return 1
  case $next in
    absent) ;;
    present)
      (
        set -o noclobber
        kube --namespace "$namespace" --request-timeout=30s \
          exec "$smoke_verifier_recovery_pod" -c reader -- python -c \
          'import sys; sys.stdout.buffer.write(open("/manifest/manifest.json.next", "rb").read())' > "$output.next"
      ) || return 1
      echo "smoke verifier: interrupted update retained at $output.next; inspect both files" >&2
      ;;
    *) return 1 ;;
  esac
}

smoke_verifier_cleanup_retained() {
  local resources_file=${smoke_verifier_resources_file:-} run_id=${smoke_verifier_run_id:-}
  local record kind name failed=false
  [[ -n $resources_file && -f $resources_file &&
    $run_id =~ ^[a-f0-9]{24}$ ]] || {
    echo "smoke verifier: retained-resource ownership state is unavailable" >&2
    return 1
  }
  # shellcheck disable=SC2154 # work is supplied by the sourcing orchestrator.
  : > "$work/smoke-cleanup-resources.jsonl" || return 1
  while IFS=$'\t' read -r kind name; do
    [[ -n $kind && -n $name ]] || continue
    case $kind in
      job) [[ $name =~ ^smoke-[a-f0-9]{24}$ ]] || return 1 ;;
      configmap) [[ $name =~ ^smoke-[a-f0-9]{24}-input$ ]] || return 1 ;;
      pvc) [[ $name =~ ^smoke-[a-f0-9]{24}-manifest$ ]] || return 1 ;;
      *)
        echo "smoke verifier: refusing unknown retained resource type" >&2
        return 1
        ;;
    esac
    kube --namespace "$namespace" --request-timeout=30s \
      get "$kind/$name" --ignore-not-found -o json > "$work/smoke-cleanup-resource.json" || {
      echo "smoke verifier: cannot inspect retained $kind/$name" >&2
      failed=true
      continue
    }
    if [[ ! -s $work/smoke-cleanup-resource.json ]] \
      || jq -e '.metadata == null' "$work/smoke-cleanup-resource.json" > /dev/null; then
      continue
    fi
    if ! jq -e --arg name "$name" --arg run "$run_id" '
      .metadata.name == $name
      and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
      and .metadata.labels["recipe-db/smoke-run"] == $run
    ' "$work/smoke-cleanup-resource.json" > /dev/null; then
      echo "smoke verifier: refusing to delete unowned $kind/$name" >&2
      failed=true
      continue
    fi
    jq -nc --arg kind "$kind" --arg name "$name" '{kind:$kind,name:$name}' \
      >> "$work/smoke-cleanup-resources.jsonl" || failed=true
  done < "$resources_file"
  [[ $failed == false ]] || return 1
  while IFS= read -r record; do
    kind=$(jq -er .kind <<< "$record") || return 1
    name=$(jq -er .name <<< "$record") || return 1
    kube --namespace "$namespace" --request-timeout=30s \
      delete "$kind/$name" --ignore-not-found=true --wait=true \
      --timeout="${smoke_verifier_timeout}s" >&2 || {
      echo "smoke verifier: could not remove retained $kind/$name" >&2
      failed=true
    }
  done < "$work/smoke-cleanup-resources.jsonl"
  [[ $failed == false ]] || return 1
  : > "$resources_file"
}

smoke_verifier_run() (
  set -o pipefail
  if [[ $# != 3 ]]; then
    echo "smoke verifier: expected inventory, command and manifest path" >&2
    return 1
  fi
  local inventory=$1 op=$2 manifest=$3 image job rc=0 config_created=false
  local retain_success=${smoke_verifier_retain_success:-false}
  local private_ingress=${smoke_verifier_private_ingress:-false}
  local web_ingress=${smoke_verifier_web_ingress:-false} base_url=http://traefik frontend_url=http://traefik
  local resources_file=${smoke_verifier_resources_file:-} run_id=${smoke_verifier_run_id:-}
  local smoke_verifier_recovery_pod=
  [[ -n ${namespace:-} && -d ${work:-} && ${smoke_verifier_timeout:-} =~ ^[1-9][0-9]*$ &&
    $smoke_verifier_timeout -le 86400 ]] || {
    echo "smoke verifier: namespace, work and bounded timeout are required" >&2
    return 1
  }
  case $op in read-only | unseed | seed | read-write) ;; *)
    echo "smoke verifier: invalid operation" >&2
    return 1
    ;;
  esac
  [[ $retain_success == true || $retain_success == false ]] || {
    echo "smoke verifier: invalid successful-resource retention setting" >&2
    return 1
  }
  [[ $private_ingress == true || $private_ingress == false ]] || {
    echo "smoke verifier: invalid private-ingress setting" >&2
    return 1
  }
  [[ $web_ingress == false || ($web_ingress == true && $private_ingress == true) ]] || {
    echo "smoke verifier: invalid internal web-ingress setting" >&2
    return 1
  }
  if [[ $web_ingress == true ]]; then
    base_url=http://recipe-db-web.kube-system.svc.cluster.local
    frontend_url=$base_url
  elif [[ $private_ingress == true ]]; then
    base_url=http://traefik:3000
    frontend_url=http://traefik:3001
  fi
  if [[ $retain_success == true ]]; then
    [[ -n $resources_file && -f $resources_file &&
      $run_id =~ ^[a-f0-9]{24}$ ]] || {
      echo "smoke verifier: successful-resource retention requires ownership state" >&2
      return 1
    }
  fi
  image=$(smoke_verifier_image "$inventory") || return $?
  case $op in
    read-only) [[ -z $manifest || -f $manifest ]] || return 1 ;;
    unseed) [[ -n $manifest && -f $manifest ]] || return 1 ;;
    seed | read-write)
      [[ -n $manifest && ! -e $manifest && ! -e $manifest.next && -n ${smoke_verifier_storage_class:-} ]] || return 1
      ;;
  esac
  if [[ $op != read-only ]]; then
    [[ -n ${smoke_verifier_secret:-} && -n ${smoke_verifier_secret_key:-} ]] || {
      echo "smoke verifier: Secret name and key are required for writes" >&2
      return 1
    }
  fi
  if [[ $op == seed || $op == read-write ]]; then
    kube --namespace "$namespace" --request-timeout=30s get storageclass "$smoke_verifier_storage_class" -o json \
      | jq -e '(.reclaimPolicy // "Delete") == "Delete"' > /dev/null || {
      echo "smoke verifier: storage class must exist and reclaim volumes on deletion" >&2
      return 1
    }
  fi
  job="smoke-$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
  [[ $job =~ ^smoke-[a-f0-9]{24}$ ]] || return 1
  echo "smoke verifier: Job $job; failure resources will be retained" >&2
  if [[ -n $manifest && ($op == read-only || $op == unseed) ]]; then
    jq -nc --arg name "$job-input" --arg run "$run_id" --rawfile manifest "$manifest" \
      '{apiVersion:"v1",kind:"ConfigMap",metadata:{name:$name,labels:{
        "app.kubernetes.io/part-of":"recipe-db","recipe-db/smoke-run":$run
      }},data:{"manifest.json":$manifest}}' \
      | kube --namespace "$namespace" --request-timeout=30s create -f - >&2 || return 1
    config_created=true
  fi
  if [[ $op == seed || $op == read-write ]]; then
    jq -nc --arg name "$job-manifest" --arg class "$smoke_verifier_storage_class" --arg run "$run_id" '
      {apiVersion:"v1",kind:"PersistentVolumeClaim",metadata:{name:$name,labels:{
        "app.kubernetes.io/part-of":"recipe-db","recipe-db/smoke-run":$run
      }},
       spec:{accessModes:["ReadWriteOnce"],storageClassName:$class,resources:{requests:{storage:"1Gi"}}}}' \
      | kube --namespace "$namespace" --request-timeout=30s create -f - >&2 || return 1
  fi
  jq -nc --arg name "$job" --arg image "$image" --arg op "$op" --arg run "$run_id" \
    --arg base "$base_url" --arg frontend "$frontend_url" \
    --arg secret "${smoke_verifier_secret:-}" --arg key "${smoke_verifier_secret_key:-}" \
    --arg manifest "$manifest" --argjson deadline "$smoke_verifier_timeout" '
    {apiVersion:"batch/v1",kind:"Job",metadata:{name:$name,labels:{
       "app.kubernetes.io/part-of":"recipe-db","recipe-db/smoke-run":$run
     }},
     spec:{backoffLimit:0,activeDeadlineSeconds:$deadline,template:{spec:{
       restartPolicy:"Never",automountServiceAccountToken:false,
       containers:[{name:"verifier",image:$image,
         args:([$op] + (if $op == "seed" or $op == "read-write" then ["--manifest","/output/manifest.json"]
           elif $manifest != "" then ["--manifest","/input/manifest.json"] else [] end)),
         env:([{name:"SMOKE_BASE_URL",value:$base},{name:"SMOKE_FRONTEND_URL",value:$frontend},
           {name:"SMOKE_ISOLATION_URL",value:"http://recipe-db-web.kube-system.svc.cluster.local"}]
           + (if $op == "read-only" then [] else [{name:"SMOKE_OWNER_TOKEN",valueFrom:{secretKeyRef:{name:$secret,key:$key}}}] end)),
         volumeMounts:(if $op == "seed" or $op == "read-write" then [{name:"output",mountPath:"/output"}]
           elif $manifest != "" then [{name:"input",mountPath:"/input",readOnly:true}] else [] end)}],
       volumes:(if $op == "seed" or $op == "read-write" then [{name:"output",persistentVolumeClaim:{claimName:($name+"-manifest")}}]
         elif $manifest != "" then [{name:"input",configMap:{name:($name+"-input")}}] else [] end)}}}}' \
    | kube --namespace "$namespace" --request-timeout=30s create -f - >&2 || return 1
  kube --namespace "$namespace" --request-timeout="$((smoke_verifier_timeout + 30))s" \
    wait --for=condition=complete "job/$job" --timeout="${smoke_verifier_timeout}s" >&2 || rc=1
  if (
    set -o noclobber
    kube --namespace "$namespace" --request-timeout=30s \
      logs "job/$job" -c verifier > "$work/$job.log"
  ); then
    cat "$work/$job.log"
    if ((rc == 0)) && ! grep -Fxq "$op: passed" "$work/$job.log"; then
      echo "smoke verifier: Job $job produced no successful result" >&2
      rc=1
    fi
  else
    echo "smoke verifier: could not retrieve Job $job results; resources retained" >&2
    rc=1
  fi
  if [[ $op == seed || ($op == read-write && $rc != 0) ]]; then
    smoke_verifier_recover "$inventory" "$job" "$manifest" || rc=1
  fi
  if ((rc != 0)); then
    echo "smoke verifier: Job $job failed; PVC $job-manifest and other resources retained" >&2
    return 1
  fi
  if [[ -n $smoke_verifier_recovery_pod ]]; then
    kube --namespace "$namespace" --request-timeout=30s delete "pod/$smoke_verifier_recovery_pod" --wait=true >&2 || return 1
  fi
  if [[ $retain_success == true ]]; then
    {
      printf 'job\t%s\n' "$job"
      if [[ -n $manifest && ($op == read-only || $op == unseed) ]]; then
        printf 'configmap\t%s-input\n' "$job"
      fi
      if [[ $op == seed || $op == read-write ]]; then
        printf 'pvc\t%s-manifest\n' "$job"
      fi
    } >> "$resources_file" || return 1
    echo "smoke verifier: successful Job $job and its input resources retained until workflow cleanup" >&2
    return 0
  fi
  kube --namespace "$namespace" --request-timeout=30s delete "job/$job" --wait=true >&2 || return 1
  if [[ $config_created == true ]]; then
    kube --namespace "$namespace" --request-timeout=30s delete "configmap/$job-input" >&2 || return 1
  fi
  if [[ $op == seed || $op == read-write ]]; then
    kube --namespace "$namespace" --request-timeout=30s delete "pvc/$job-manifest" --wait=true >&2 || return 1
  fi
)
