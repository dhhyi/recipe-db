#!/usr/bin/env bash
# Shared with the lifecycle driver: local and Pi use the identical restore state machine.
# SC2016: GraphQL variables and remote shell expressions must stay literal.
# shellcheck disable=SC2034,SC2154,SC2016

production_monitoring_jq='
  def monitoring:
    .metadata.labels["app.kubernetes.io/name"] as $name |
    .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and ($name == "prometheus" or $name == "grafana" or $name == "kube-state-metrics" or $name == "grafana-public-share")
    and (.kind == "Pod" or .kind == "Deployment" or .kind == "ReplicaSet" or .kind == "Job")
    and (if .kind == "Pod" then .spec else .spec.template.spec end |
      type == "object" and (.containers | type == "array" and length > 0)
      and all(.volumes[]?;
        .hostPath == null and
        (.persistentVolumeClaim == null or .persistentVolumeClaim.claimName == $name)));
'
restore_validate_staging_limit() {
  local value=$1
  [[ $value =~ ^[0-9]+$ ]] \
    && ((10#$value >= 268435456 && 10#$value <= 107374182400))
}

restore_ingress_values() {
  local service_type=LoadBalancer
  yq -o=json -I=0 'select(.kind == "HelmChartConfig" and .metadata.name == "traefik" and
    .metadata.namespace == "kube-system")' "$work/rendered-base.yml" | jq -se '
      length == 1 and (.[0].spec.valuesContent | type == "string")' > /dev/null \
    || production_fail "restore requires exactly one Traefik HelmChartConfig"
  SERVICE_TYPE="$service_type" APP_NAMESPACE="$namespace" yq -i '
    (select(.kind == "HelmChartConfig" and .metadata.name == "traefik" and
      .metadata.namespace == "kube-system").spec.valuesContent) |=
      (from_yaml | .service.spec.type = strenv(SERVICE_TYPE) |
        .service.spec.allocateLoadBalancerNodePorts = false |
        .providers.kubernetesCRD.enabled = true |
        .providers.kubernetesCRD.allowEmptyServices = true |
        .providers.kubernetesCRD.namespaces = [strenv(APP_NAMESPACE)] |
        .providers.kubernetesCRD.crossProviderNamespaces = [strenv(APP_NAMESPACE)] |
        to_yaml)' "$work/rendered-base.yml"
}

restore_helm_ingress_converged() {
  local service_type=$1
  kube --namespace kube-system get job helm-install-traefik -o json \
    > "$work/traefik-helm-job.json" 2> /dev/null \
    && kube --namespace kube-system get secrets -l owner=helm,name=traefik,status=deployed -o json \
      > "$work/traefik-helm-releases.json" 2> /dev/null \
    && jq -er --slurpfile job "$work/traefik-helm-job.json" '
      $job[0] as $job |
      select(any($job.status.conditions[]?; .type == "Complete" and .status == "True")) |
      ($job.spec.template.metadata.annotations["helmcharts.helm.cattle.io/configHash"]
        | select(startswith("SHA256=")) | ltrimstr("SHA256=") | .[0:63]) as $hash |
      [.items[] | select(.metadata.labels["helmcharts.helm.cattle.io/configHash"] == $hash)]
      | sort_by(.metadata.labels.version | tonumber) | last
      | .data.release | @base64d
    ' "$work/traefik-helm-releases.json" 2> /dev/null \
    | base64 -d 2> /dev/null | gzip -dc 2> /dev/null \
      | jq -e --arg serviceType "$service_type" --slurpfile desired "$work/restore-helm-desired.json" '
        def matches($expected):
          . as $actual |
          if ($expected | type) == "object" then
            type == "object" and all($expected | keys[]; . as $key |
              ($actual | has($key)) and ($actual[$key] | matches($expected[$key])))
          elif ($expected | type) == "array" then
            type == "array" and length == ($expected | length)
              and all(range(0; length); . as $index | $actual[$index] | matches($expected[$index]))
          else . == $expected end;
        .info.status == "deployed" and .config.service.spec.type == $serviceType
          and (if $serviceType == "ClusterIP"
            then (.config.service.spec | has("allocateLoadBalancerNodePorts") | not)
            else true end)
          and (.config | matches($desired[0]))
      ' \
        > /dev/null 2>&1
}

wait_ingress_service_convergence() {
  local require_no_nodeports=$1 deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    if kube --namespace kube-system get service traefik -o json \
      > "$work/traefik-service.json" 2> /dev/null \
      && jq -e --slurpfile config "$work/config.json" \
        --argjson requireNoNodePorts "$require_no_nodeports" '
        .spec.type == "LoadBalancer" and .spec.allocateLoadBalancerNodePorts == false and
        ((.spec.externalIPs // []) | length == 0) and
        ([.spec.ports[] | {name,port,targetPort,protocol}] | sort_by(.port)) ==
          (if $config[0].https then
            [{name:"public-http",port:8081,targetPort:"public-http",protocol:"TCP"},
             {name:"websecure",port:8443,targetPort:"websecure",protocol:"TCP"}]
          else [{name:"web",port:80,targetPort:"web",protocol:"TCP"}] end) and
        (.metadata.resourceVersion | type == "string" and length > 0) and
        (if $requireNoNodePorts then all(.spec.ports[]; .nodePort == null) else true end)
      ' "$work/traefik-service.json" > /dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  return 1
}

remove_ingress_nodeports() {
  local unsafe_message=${1:-"ingress does not match the requested exposure without NodePorts"}
  wait_ingress_service_convergence false \
    || production_fail "$unsafe_message"
  if jq -e 'any(.spec.ports[]; .nodePort != null)' "$work/traefik-service.json" > /dev/null; then
    jq '{metadata:{resourceVersion:.metadata.resourceVersion},
      spec:{ports:[.spec.ports[] | select(.nodePort != null) | {port, nodePort:null}]}}' \
      "$work/traefik-service.json" > "$work/restore-ingress-patch.json"
    kube --namespace kube-system patch service traefik --type=strategic \
      --patch-file "$work/restore-ingress-patch.json" > /dev/null \
      || production_fail "could not remove allocated ingress NodePorts"
  fi
}

restore_set_public_ingress_type() {
  local service_type=$1 config_source=${2:-rendered} rendered=$work/rendered.yml
  local transition
  kube --namespace kube-system get helmchartconfig traefik --ignore-not-found -o json \
    > "$work/restore-active-helmchartconfig.json" \
    || {
      printf 'production: cannot read the installed Traefik HelmChartConfig\n' >&2
      return 1
    }
  if [[ -s $work/restore-active-helmchartconfig.json ]]; then
    jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
      and (.spec.valuesContent | type == "string")' \
      "$work/restore-active-helmchartconfig.json" > /dev/null \
      || {
        printf 'production: installed Traefik HelmChartConfig is not owned or is malformed\n' >&2
        return 1
      }
    if jq -e '
      (.metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"] // "{}"
        | try fromjson catch {} | .metadata // {}) as $metadata |
      ($metadata | type == "object") and
      (["resourceVersion","uid","creationTimestamp","generation","managedFields"] |
        any(. as $key | $metadata | has($key)))
    ' "$work/restore-active-helmchartconfig.json" > /dev/null; then
      kube --namespace kube-system annotate helmchartconfig traefik \
        kubectl.kubernetes.io/last-applied-configuration- > /dev/null \
        || {
          printf 'production: cannot repair Traefik HelmChartConfig apply metadata\n' >&2
          return 1
        }
    fi
  fi
  if [[ $config_source == installed || ! -s $rendered ]]; then
    if [[ ! -s $work/restore-active-helmchartconfig.json ]]; then
      jq -n --arg serviceType "$service_type" '{
        apiVersion:"helm.cattle.io/v1",kind:"HelmChartConfig",
        metadata:{name:"traefik",namespace:"kube-system",
          labels:{"app.kubernetes.io/part-of":"recipe-db"}},
        spec:{valuesContent:("service:\n  spec:\n    type: " + $serviceType +
          "\n    allocateLoadBalancerNodePorts: false\n")}
      }' > "$work/restore-active-helmchartconfig.json" || return 1
    fi
    jq 'del(.metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"],
      .metadata.resourceVersion, .metadata.uid, .metadata.creationTimestamp,
      .metadata.generation, .metadata.managedFields, .status)' \
      "$work/restore-active-helmchartconfig.json" \
      | yq -o=yaml '.' \
        > "$work/restore-active-helmchartconfig.yml" || return 1
    rendered=$work/restore-active-helmchartconfig.yml
  fi
  transition=$(openssl rand -hex 16) \
    || {
      printf 'production: cannot generate Traefik ingress transition identity\n' >&2
      return 1
    }
  SERVICE_TYPE="$service_type" TRANSITION="$transition" APP_NAMESPACE="$namespace" yq '
    select(.kind == "HelmChartConfig" and .metadata.name == "traefik" and
      .metadata.namespace == "kube-system") |
    (.spec.valuesContent) |=
      (from_yaml | .service.spec.type = strenv(SERVICE_TYPE) |
        if strenv(SERVICE_TYPE) == "ClusterIP" then
          del(.service.spec.allocateLoadBalancerNodePorts)
        else .service.spec.allocateLoadBalancerNodePorts = false end |
        .providers.kubernetesCRD.enabled = true |
        .providers.kubernetesCRD.allowEmptyServices = true |
        .providers.kubernetesCRD.namespaces = [strenv(APP_NAMESPACE)] |
        .providers.kubernetesCRD.crossProviderNamespaces = [strenv(APP_NAMESPACE)] |
        .deployment.podAnnotations."recipe-db/ingress-transition" = strenv(TRANSITION) | to_yaml)
  ' "$rendered" > "$work/restore-ingress-config.yml"
  [[ -s $work/restore-ingress-config.yml ]] || {
    printf 'production: rendered Traefik ingress configuration is missing\n' >&2
    return 1
  }
  yq -o=json '.spec.valuesContent | from_yaml' "$work/restore-ingress-config.yml" \
    > "$work/restore-helm-desired.json" || return 1
  kube --namespace kube-system apply -f "$work/restore-ingress-config.yml" > /dev/null \
    || {
      printf 'production: Traefik public ingress type could not be changed\n' >&2
      return 1
    }
  [[ $service_type == ClusterIP ]] || restore_patch_public_ingress_type "$service_type"
}

restore_patch_public_ingress_type() {
  local service_type=$1 patch=$work/restore-service-type-patch.json deadline=$((SECONDS + timeout))
  kube --namespace kube-system get service traefik -o json \
    > "$work/restore-public-service.json" \
    || {
      printf 'production: cannot read the Traefik public Service\n' >&2
      return 1
    }
  if [[ $service_type == ClusterIP ]]; then
    while jq -e '((.spec.externalIPs // []) | length > 0)' \
      "$work/restore-public-service.json" > /dev/null; do
      if ((SECONDS >= deadline)); then
        printf 'production: public Traefik ingress did not close\n' >&2
        return 1
      fi
      sleep 1
      kube --namespace kube-system get service traefik -o json \
        > "$work/restore-public-service.json" || return 1
    done
  fi
  jq -e '.metadata.name == "traefik" and .metadata.namespace == "kube-system"
    and .spec.selector["app.kubernetes.io/name"] == "traefik"
    and (.spec.ports | type == "array" and length > 0)' \
    "$work/restore-public-service.json" > /dev/null \
    || {
      printf 'production: installed Traefik public Service is not owned or is malformed\n' >&2
      return 1
    }
  jq --arg serviceType "$service_type" '
    {spec:({type:$serviceType} +
      (if $serviceType == "ClusterIP" then
        {ports:[.spec.ports[] | {port,nodePort:null}]}
      else {allocateLoadBalancerNodePorts:false} end))}
  ' "$work/restore-public-service.json" > "$patch" \
    || {
      printf 'production: cannot build the Traefik public Service type patch\n' >&2
      return 1
    }
  kube --namespace kube-system patch service traefik --type=strategic \
    --patch-file "$patch" > /dev/null \
    || {
      printf 'production: Traefik public Service type could not be changed\n' >&2
      return 1
    }
}

restore_wait_public_ingress_type() {
  local service_type=$1 defer_readiness=${2:-false} deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    if kube --namespace kube-system get service traefik -o json \
      > "$work/traefik-service.json" 2> /dev/null; then
      if jq -e --arg serviceType "$service_type" '
        .metadata.name == "traefik" and .metadata.namespace == "kube-system" and
        .spec.selector["app.kubernetes.io/name"] == "traefik" and
        (.spec.ports | type == "array" and length > 0) and
        .spec.type == $serviceType and
        ((.spec.externalIPs // []) | length == 0) and
        ((.status.loadBalancer.ingress // []) | length == 0) and
        (if $serviceType == "ClusterIP"
          then all(.spec.ports[]; .nodePort == null)
          else true end)
      ' "$work/traefik-service.json" > /dev/null 2>&1; then
        if restore_helm_ingress_converged "$service_type"; then return 0; fi
      elif [[ $service_type == ClusterIP ]] \
        && jq -e '.spec.type == "LoadBalancer" or .spec.type == "NodePort"' \
          "$work/traefik-service.json" > /dev/null; then
        if ! restore_patch_public_ingress_type ClusterIP; then
          restore_restart_traefik \
            || printf 'production: could not terminate public ingress connections; isolate it immediately\n' >&2
          return 1
        fi
        if [[ $defer_readiness == true ]]; then
          kube --namespace kube-system rollout restart deployment/traefik > /dev/null || return 1
        else
          restore_restart_traefik || return 1
        fi
      fi
    fi
    sleep 1
  done
  return 1
}

restore_restart_traefik() {
  kube --namespace kube-system rollout restart deployment/traefik > /dev/null \
    && kube --namespace kube-system rollout status deployment/traefik --timeout="${timeout}s" > /dev/null
}

restore_apply_public_ingress_barrier() {
  if ! restore_set_public_ingress_type ClusterIP installed; then
    restore_patch_public_ingress_type ClusterIP \
      || printf 'production: could not close public ingress; isolate it immediately\n' >&2
    restore_restart_traefik \
      || printf 'production: could not terminate public ingress connections; isolate it immediately\n' >&2
    printf 'production: cannot prevent Helm from reopening public ingress; isolate it immediately\n' >&2
    return 1
  fi
  if ! restore_patch_public_ingress_type ClusterIP; then
    restore_restart_traefik \
      || printf 'production: could not terminate public ingress connections; isolate it immediately\n' >&2
    return 1
  fi
  kube --namespace kube-system rollout restart deployment/traefik > /dev/null || return 1
  restore_wait_public_ingress_type ClusterIP true || {
    printf 'production: public Traefik ingress did not close; isolate it immediately\n' >&2
    return 1
  }
  if ! restore_ensure_route_secret; then
    restore_restart_traefik \
      || printf 'production: could not terminate public ingress connections; isolate it immediately\n' >&2
    return 1
  fi
  restore_restart_traefik || return 1
}

restore_open_public_ingress() {
  restore_set_public_ingress_type LoadBalancer || return 1
  wait_ingress_service_convergence false || return 1
  remove_ingress_nodeports || return 1
  wait_ingress_service_convergence true || return 1
  local deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    if restore_helm_ingress_converged LoadBalancer; then
      kube --namespace kube-system rollout status deployment/traefik --timeout="${timeout}s" > /dev/null \
        || {
          printf 'production: public Traefik ingress rollout did not complete\n' >&2
          return 1
        }
      return 0
    fi
    sleep 1
  done
  printf 'production: public Traefik ingress did not reconcile with Helm\n' >&2
  return 1
}

restore_state_write() {
  local status=$1 phase=$2
  jq --arg status "$status" --arg phase "$phase" \
    --arg updatedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '.status=$status | .phase=$phase | .updatedAt=$updatedAt' \
    "$restore_state/restore-state.json" > "$restore_state/restore-state.next" \
    && mv "$restore_state/restore-state.next" "$restore_state/restore-state.json" || return 1
  [[ ${restore_cluster_state:-false} == true ]] || return 0
  jq -n --arg ns "$namespace" --rawfile state "$restore_state/restore-state.json" \
    '{apiVersion:"v1",kind:"ConfigMap",metadata:{name:"recipe-db-restore",namespace:$ns,
      labels:{"app.kubernetes.io/part-of":"recipe-db"}},data:{"restore-state.json":$state}}' \
    > "$work/restore-state-configmap.json" || return 1
  kube apply -f "$work/restore-state-configmap.json" > /dev/null
}

restore_state_sync() {
  [[ ${restore_cluster_state:-false} == true ]] || return 0
  jq -n --arg ns "$namespace" --rawfile state "$restore_state/restore-state.json" \
    '{apiVersion:"v1",kind:"ConfigMap",metadata:{name:"recipe-db-restore",namespace:$ns,
      labels:{"app.kubernetes.io/part-of":"recipe-db"}},data:{"restore-state.json":$state}}' \
    > "$work/restore-state-configmap.json" || return 1
  kube apply -f "$work/restore-state-configmap.json" > /dev/null
}

restore_state_update() {
  local update jq_args=()
  while [[ ${1:-} == --arg || ${1:-} == --argjson ]]; do
    jq_args+=("$1" "$2" "$3")
    shift 3
  done
  update=$1
  jq "${jq_args[@]}" --arg updatedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    "$update | .updatedAt=\$updatedAt" \
    "$restore_state/restore-state.json" > "$restore_state/restore-state.next" \
    && mv "$restore_state/restore-state.next" "$restore_state/restore-state.json" \
    && restore_state_sync
}

restore_record_read_check() {
  local result=$1
  jq --arg result "$result" --arg checkedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
    .readChecks = {
      status:$result,method:"read-only",checkedAt:$checkedAt,
      attempts:((.readChecks.attempts // []) + [{status:$result,checkedAt:$checkedAt}])
    }' "$restore_state/restore-state.json" > "$work/restore-state-read-check.json" \
    && mv "$work/restore-state-read-check.json" "$restore_state/restore-state.json" \
    && restore_state_sync
}

restore_record_import_complete() {
  local completed_at
  completed_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  if [[ ${restore_mode:-standalone} == migration-recovery ]]; then
    release_recovery_state_write recovery-required migration-recovery-import-complete \
      "$(jq -cn --arg completedAt "$completed_at" \
        '{migrationRecovery:{importStatus:"complete",importCompletedAt:$completedAt}}')"
    return
  fi
  recovery_identity || return 1
  jq --arg completedAt "$completed_at" --slurpfile identity "$work/reset-identity.json" '
    .import={status:"complete",completedAt:$completedAt}
    | .restoreIdentity=$identity[0]
  ' "$restore_state/restore-state.json" > "$work/restore-state-import.json" \
    && mv "$work/restore-state-import.json" "$restore_state/restore-state.json" \
    && restore_state_sync
}

restore_mark_pending_signoff() {
  restore_state_update '
    .status="awaiting-signoff" | .phase="pending-signoff"
    | .writesMayHaveOpened=(.writesMayHaveOpened // false)
  ' && cluster_operation_lock_update awaiting-signoff
}

restore_phase() {
  restore_current_phase=$1
  if [[ ${restore_guard_started:-false} == true &&
    ${restore_mode:-standalone} != migration-recovery ]]; then
    restore_guard_check || production_fail "recovery shutdown guard or heartbeat was lost"
  fi
  if [[ ${command:-} == recovery-reset ]]; then
    restore_state_write in-progress "$1" || return 1
    cluster_operation_lock_update "$1"
    return
  fi
  if [[ ${restore_mode:-standalone} == migration-recovery ]]; then
    if [[ ${restore_guard_started:-false} == true ]]; then
      restore_guard_check || production_fail "recovery shutdown guard or heartbeat was lost"
    fi
    release_recovery_state_write recovery-required "migration-recovery-$1" \
      "$(jq -cn --arg phase "$1" --arg updatedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{migrationRecovery:{status:"in-progress",phase:$phase,updatedAt:$updatedAt}}')" || return 1
    return
  fi
  restore_state_write in-progress "$1" || return 1
  cluster_operation_lock_update "restore-$1"
}

restore_apply_route_secret() {
  local file=$1
  {
    kube --namespace kube-system create secret generic recipe-db-routes \
      "--from-file=routes.yml=$file" --dry-run=client -o json \
      | jq '.metadata.labels["app.kubernetes.io/part-of"]="recipe-db"' \
      | kube --namespace kube-system apply -f - > /dev/null
  } 2> "$work/restore-route-error"
}

restore_ensure_route_secret() {
  kube --namespace kube-system get secret recipe-db-routes --ignore-not-found -o json \
    > "$work/restore-existing-route-secret.json" \
    || {
      printf 'production: cannot inspect the Traefik route Secret\n' >&2
      return 1
    }
  [[ ! -s $work/restore-existing-route-secret.json ]] || return 0
  [[ -s $work/restore-barrier-routes.json ]] \
    || {
      printf 'production: cannot prepare the missing Traefik route Secret\n' >&2
      return 1
    }
  restore_apply_route_secret "$work/restore-barrier-routes.json" \
    || {
      printf 'production: cannot create the missing Traefik route Secret\n' >&2
      return 1
    }
}

restore_routes_apply() {
  local file=$1
  restore_apply_route_secret "$file" || return 1
  restore_apply_kubernetes_routes "$work/kubernetes-routes.yml" || return 1
}

restore_delete_with_uid_precondition() {
  local resource=$1 resource_namespace=$2 name=$3 uid=$4 api_path
  case "$resource" in
    ingressroute.traefik.io)
      api_path="/apis/traefik.io/v1alpha1/namespaces/$resource_namespace/ingressroutes/$name"
      ;;
    job)
      api_path="/apis/batch/v1/namespaces/$resource_namespace/jobs/$name"
      ;;
    configmap)
      api_path="/api/v1/namespaces/$resource_namespace/configmaps/$name"
      ;;
    pod)
      api_path="/api/v1/namespaces/$resource_namespace/pods/$name"
      ;;
    role)
      api_path="/apis/rbac.authorization.k8s.io/v1/namespaces/$resource_namespace/roles/$name"
      ;;
    rolebinding)
      api_path="/apis/rbac.authorization.k8s.io/v1/namespaces/$resource_namespace/rolebindings/$name"
      ;;
    secret)
      api_path="/api/v1/namespaces/$resource_namespace/secrets/$name"
      ;;
    serviceaccount)
      api_path="/api/v1/namespaces/$resource_namespace/serviceaccounts/$name"
      ;;
    *)
      printf 'production: cannot safely delete unsupported Kubernetes resource %s\n' "$resource" >&2
      return 1
      ;;
  esac
  jq -cn --arg uid "$uid" '{
    apiVersion:"meta.k8s.io/v1",kind:"DeleteOptions",preconditions:{uid:$uid}
  }' > "$work/restore-delete-options.json" \
    || return 1
  kube --namespace "$resource_namespace" delete --raw "$api_path" \
    -f "$work/restore-delete-options.json" > /dev/null \
    || return 1
  kube --namespace "$resource_namespace" wait --for=delete "$resource" "$name" \
    --timeout="${timeout}s" > /dev/null
}

restore_apply_kubernetes_routes() {
  local file=$1 desired="$work/kubernetes-route-names.json"
  local existing="$work/kubernetes-routes-existing.json" name uid deadline remaining
  [[ -f $file ]] || return 0
  if ! kube wait --for=create crd/ingressroutes.traefik.io --timeout="${timeout}s"; then
    printf 'production: Traefik IngressRoute CRD did not become established\n' >&2
    return 1
  fi
  deadline=$((SECONDS + timeout))
  remaining=$timeout
  while ! kube wait --for=condition=Established crd/ingressroutes.traefik.io \
    --timeout="${remaining}s" > "$work/restore-crd-wait.log" 2>&1; do
    if ! grep -Fq '.status.conditions accessor error: <nil>' "$work/restore-crd-wait.log" \
      || ((SECONDS >= deadline)); then
      cat "$work/restore-crd-wait.log" >&2
      printf 'production: Traefik IngressRoute CRD did not become established\n' >&2
      return 1
    fi
    sleep 1
    remaining=$((deadline - SECONDS))
    if ((remaining <= 0)); then
      cat "$work/restore-crd-wait.log" >&2
      printf 'production: Traefik IngressRoute CRD did not become established\n' >&2
      return 1
    fi
  done
  if [[ -s $file ]]; then
    yq -o=json -I=0 '.' "$file" | jq -se --arg ns "$namespace" '
      length > 0 and all(.[];
        .apiVersion == "traefik.io/v1alpha1" and .kind == "IngressRoute"
        and .metadata.namespace == $ns
        and .metadata.labels["recipe-db/traefik-managed"] == "true"
        and (.metadata.name | type == "string" and length > 0))
    ' > /dev/null || return 1
    yq -o=json -I=0 '.' "$file" | jq -s '[.[].metadata.name]' > "$desired" || return 1
    kube --namespace "$namespace" apply -f "$file" > /dev/null || return 1
  else
    printf '[]\n' > "$desired"
  fi
  kube --namespace "$namespace" get ingressroutes.traefik.io \
    -l recipe-db/traefik-managed=true -o json > "$existing" || return 1
  jq -e 'type == "object" and (.items | type == "array")
    and all(.items[];
      .metadata.labels["recipe-db/traefik-managed"] == "true"
      and (.metadata.name | type == "string" and length > 0)
      and (.metadata.uid | type == "string" and length > 0))' \
    "$existing" > /dev/null || return 1
  while IFS=$'\t' read -r name uid; do
    [[ -n $name && -n $uid ]] || continue
    jq -e --arg name "$name" 'index($name) != null' "$desired" > /dev/null \
      && continue
    restore_delete_with_uid_precondition ingressroute.traefik.io "$namespace" "$name" "$uid" \
      || return 1
  done < <(jq -r '.items[] | [.metadata.name,.metadata.uid] | @tsv' "$existing")
  kube --namespace "$namespace" get ingressroutes.traefik.io \
    -l recipe-db/traefik-managed=true -o json > "$existing" || return 1
  jq -e 'type == "object" and (.items | type == "array")
    and all(.items[];
      .metadata.labels["recipe-db/traefik-managed"] == "true"
      and (.metadata.name | type == "string" and length > 0)
      and (.metadata.uid | type == "string" and length > 0))' \
    "$existing" > /dev/null || return 1
  restore_kubernetes_routes_match "$file" "$existing" || return 1
}

restore_kubernetes_routes_match() {
  local expected=$1 actual=${2:-$work/restore-observed-kubernetes-routes.json}
  local expected_normalized=$work/restore-expected-kubernetes-routes.json
  local actual_normalized=$work/restore-actual-kubernetes-routes.json
  if [[ $# -lt 2 ]]; then
    kube --namespace "$namespace" get ingressroutes.traefik.io \
      -l recipe-db/traefik-managed=true -o json > "$actual" || return 1
  fi
  jq -e --arg ns "$namespace" '
    type == "object" and (.items | type == "array")
    and all(.items[];
      .metadata.namespace == $ns
      and .metadata.labels["recipe-db/traefik-managed"] == "true"
      and (.metadata.name | type == "string" and length > 0)
      and (.spec | type == "object"))
  ' "$actual" > /dev/null || return 1
  if [[ -s $expected ]]; then
    yq -o=json -I=0 '.' "$expected" \
      | jq -s -S --arg ns "$namespace" '
        if length > 0 and all(.[];
          .apiVersion == "traefik.io/v1alpha1" and .kind == "IngressRoute"
          and .metadata.namespace == $ns
          and .metadata.labels["recipe-db/traefik-managed"] == "true"
          and (.metadata.name | type == "string" and length > 0)
          and (.spec | type == "object"))
        then [.[] | {name:.metadata.name,spec:.spec}] | sort_by(.name)
        else error("invalid expected Kubernetes routes") end
      ' > "$expected_normalized" || return 1
  else
    printf '[]\n' > "$expected_normalized" || return 1
  fi
  jq -S '[.items[] | {name:.metadata.name,spec:.spec}] | sort_by(.name)' \
    "$actual" > "$actual_normalized" || return 1
  cmp -s "$expected_normalized" "$actual_normalized"
}

restore_build_public_barrier_routes() {
  cp -- "$1" "$2"
}

restore_validate_public_barrier() {
  local routes=$1
  jq -e '
    (.http.routers | type == "object")
    and (.http.services | type == "object")
    and (.http.routers["restore-public-barrier"] == null)
    and ((.tcp.routers // {}) | length) == 0
    and ((.udp.routers // {}) | length) == 0
  ' "$routes" > /dev/null
}

restore_verify_installed_public_barrier() {
  kube --namespace kube-system get service traefik -o json \
    > "$work/restore-barrier-service.json" \
    || production_fail "cannot inspect the public ingress barrier"
  jq -e '.spec.type == "ClusterIP"
    and ((.spec.externalIPs // []) | length == 0)
    and ((.status.loadBalancer.ingress // []) | length == 0)' \
    "$work/restore-barrier-service.json" > /dev/null \
    || production_fail "public ingress is not isolated behind a ClusterIP Service"
}

restore_verify_closed_ingress_service() {
  kube --namespace kube-system get service traefik -o json \
    > "$work/restore-closed-ingress-service.json" \
    || production_fail "cannot inspect the closed Traefik Service before restore"
  jq -e --slurpfile config "$work/config.json" '
    .metadata.name == "traefik" and .metadata.namespace == "kube-system"
    and .spec.type == "ClusterIP"
    and ((.spec.externalIPs // []) | length == 0)
    and ((.status.loadBalancer.ingress // []) | length == 0)
    and (.metadata.resourceVersion | type == "string" and length > 0)
    and all(.spec.ports[]; .nodePort == null)
    and ([.spec.ports[] | {name,port,targetPort,protocol}] | sort_by(.port)) ==
      (if $config[0].https then
        [{name:"public-http",port:8081,targetPort:"public-http",protocol:"TCP"},
         {name:"websecure",port:8443,targetPort:"websecure",protocol:"TCP"}]
      else [{name:"web",port:80,targetPort:"web",protocol:"TCP"}] end)
  ' "$work/restore-closed-ingress-service.json" > /dev/null \
    || production_fail "closed Traefik Service is not safely isolated or has unexpected ports"
}

restore_remove_image_probes() {
  local pod
  kube get pods -l "recipe-db/recovery-image-probe=$lock_holder" -o json \
    > "$work/recovery-image-probes.json" || return 1
  while IFS= read -r pod; do
    [[ -n $pod ]] || continue
    kube delete pod "$pod" --wait=true --timeout="${timeout}s" > /dev/null || return 1
  done < <(jq -r '.items[].metadata.name' "$work/recovery-image-probes.json")
}

restore_preflight_workload_images() {
  local image index=0 pod deadline pulled
  {
    jq -r '.images[]' "$work/pulled/release.json"
    jq -r '.infrastructure[]' "$work/config.json"
  } | sort -u > "$work/recovery-workload-images.txt" || return 1
  while IFS= read -r image; do
    [[ -n $image ]] || continue
    index=$((index + 1))
    pod="restore-image-probe-$index"
    jq -n --arg name "$pod" --arg ns "$namespace" --arg image "$image" \
      --arg holder "$lock_holder" '
      {apiVersion:"v1",kind:"Pod",
        metadata:{name:$name,namespace:$ns,
          labels:{"app.kubernetes.io/part-of":"recipe-db",
            "recipe-db/recovery-image-probe":$holder}},
        spec:{restartPolicy:"Never",automountServiceAccountToken:false,
          containers:[{name:"pull-probe",image:$image,imagePullPolicy:"Always",
            command:["/dev/null"]}]}}
    ' > "$work/recovery-image-probe.json" || return 1
    # /dev/null cannot execute; kubelet must pull the image before attempting the command.
    kube create -f "$work/recovery-image-probe.json" > /dev/null || return 1
    deadline=$((SECONDS + timeout))
    pulled=false
    while ((SECONDS < deadline)); do
      kube get pod "$pod" -o json > "$work/recovery-image-probe-status.json" || return 1
      if jq -e 'any(.status.containerStatuses[]?; (.imageID // "") != "")' \
        "$work/recovery-image-probe-status.json" > /dev/null; then
        pulled=true
        break
      fi
      if jq -e '
        .status.phase == "Failed"
        or any(.status.containerStatuses[]?;
          .state.waiting.reason == "ErrImagePull"
          or .state.waiting.reason == "ImagePullBackOff"
          or .state.waiting.reason == "InvalidImageName")
      ' "$work/recovery-image-probe-status.json" > /dev/null; then
        return 1
      fi
      sleep 1
    done
    [[ $pulled == true ]] || return 1
    kube delete pod "$pod" --wait=true --timeout="${timeout}s" > /dev/null || return 1
  done < "$work/recovery-workload-images.txt"
  restore_remove_image_probes
}

restore_cleanup() {
  local result=$1 pid retry_safe=true failure_reason preserve_readable=false projection_safe=true
  for pid in "${restore_forward_pid:-}" "${restore_browse_pid:-}"; do
    [[ -n $pid ]] || continue
    kill "$pid" 2> /dev/null || true
    wait "$pid" 2> /dev/null || true
  done
  restore_forward_pid=
  restore_browse_pid=
  restore_graphql_port=
  restore_browse_port=
  [[ (${command:-} == restore || ${command:-} == cutover-restore || ${command:-} == recovery-restore ||
    ${command:-} == restore-recheck || ${command:-} == restore-reopen ||
    ${command:-} == release-migration-recover) &&
    $result != 0 && ${restore_started:-false} == true ]] || return 0
  # Never roll a partial import back by deleting data, or treat it as a resumable merge.
  retain_lock=true
  if [[ ${restore_mode:-standalone} == migration-recovery ]]; then
    failure_reason=${production_failure_reason:-"recovery command exited before recording a failure reason"}
    if [[ -f $work/restore-guard-heartbeat.log ]] \
      && grep -Fq 'Recovery shutdown guard or heartbeat lost' "$work/restore-guard-heartbeat.log"; then
      failure_reason="recovery shutdown guard or heartbeat was lost"
    fi
    failure_reason=${failure_reason:0:512}
    restore_remove_image_probes || {
      printf 'production: previous-release image probe Pods could not all be stopped\n' >&2
      retry_safe=false
    }
    restore_stop_migration_recovery || {
      printf 'production: recovery workers could not all be stopped; verify every storage user is terminated\n' >&2
      retry_safe=false
    }
    if [[ $retry_safe == true ]]; then
      restore_guard_stop || {
        printf 'production: recovery shutdown guard could not be removed; inspect it before another attempt\n' >&2
        retry_safe=false
      }
    fi
    if [[ ${restore_barrier:-false} == true ]]; then
      if ! restore_apply_public_ingress_barrier; then
        printf 'production: could not reassert recovery public barrier; isolate ingress immediately\n' >&2
        retry_safe=false
      fi
      restore_stop_forwards
    fi
    release_recovery_state_write recovery-required migration-recovery-failed \
      "$(jq -cn --arg phase "${restore_current_phase:-interrupted}" --argjson safeToRetry "$retry_safe" \
        --arg failedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg failureReason "$failure_reason" \
        --arg readChecksStatus "${restore_read_check_result:-}" '
        {migrationRecovery:({status:"failed",phase:$phase,failedAt:$failedAt,
          safeToRetry:$safeToRetry,failureReason:$failureReason}
          + (if $readChecksStatus == "unavailable"
             then {readChecks:{status:"unavailable",method:"read-only"}} else {} end))}')" \
      || printf 'production: could not update durable migration-recovery diagnostics\n' >&2
    printf 'production: complete migration recovery FAILED; no success or reopening was recorded; Lease holder %s retained\n' \
      "$lock_holder" >&2
    printf 'production: inspect private release state %s/backup-state.json and the retained operation Lease; do not retry import or reopen access\n' \
      "$snapshot" >&2
    if declare -F release_migration_recovery_next_command > /dev/null; then
      release_migration_recovery_next_command >&2
    fi
    return 0
  fi
  if [[ ${restore_barrier:-false} == true ]]; then
    restore_apply_public_ingress_barrier \
      || printf 'production: could not reassert public restore barrier; isolate ingress immediately\n' >&2
    restore_stop_forwards
    if [[ ${restore_application_installed:-false} == true ]]; then
      if [[ ${command:-} == restore-reopen || ${command:-} == restore-recheck ||
        ${restore_current_phase:-} == verifying-reads ]]; then
        restore_reblock_graphql_maintenance \
          || printf 'production: could not reassert GraphQL maintenance; isolate ingress immediately\n' >&2
      else
        backup_reblock_graphql \
          || printf 'production: could not reblock GraphQL; isolate ingress immediately\n' >&2
      fi
    fi
  fi
  if [[ ${restore_verifier_dependencies_active:-false} == true ]]; then
    restore_verifier_dependencies_stop || {
      printf 'production: temporary verifier dependencies could not be stopped; preserve the barrier and inspect workers\n' >&2
      projection_safe=false
    }
  fi
  if [[ (${command:-} == restore || ${command:-} == cutover-restore || ${command:-} == restore-recheck ||
    ${command:-} == recovery-restore) &&
    $projection_safe == true &&
    ${restore_current_phase:-} == verifying-reads &&
    -f ${restore_state:-}/restore-state.json ]] \
    && jq -e '.import.status == "complete" and (.writesMayHaveOpened // false) == false' \
      "$restore_state/restore-state.json" > /dev/null \
    && restore_reblock_graphql_maintenance \
    && restore_verify_graphql_mode maintenance; then
    preserve_readable=true
    if ! jq -e '.readChecks.status == "unavailable"' \
      "$restore_state/restore-state.json" > /dev/null; then
      restore_record_read_check failed \
        || printf 'production: failed read-check result could not be recorded; inspect state before retrying\n' >&2
    fi
    [[ ${command:-} != recovery-restore ]] || recovery_started=false
  else
    recovery_stop_workers \
      || printf 'production: could not stop every restore worker; isolate application storage\n' >&2
  fi
  restore_guard_stop \
    || printf 'production: could not remove shutdown guard; inspect it before another attempt\n' >&2
  restore_state_write recovery-required "${restore_current_phase:-interrupted}" \
    || printf 'production: could not update durable restore recovery state\n' >&2
  cluster_operation_lock_update recovery-required \
    || printf 'production: could not mark the retained restore Lease as recovery-required\n' >&2
  printf 'production: restore FAILED; no success recorded; Lease holder %s retained\n' "$lock_holder" >&2
  printf 'production: recovery state: %s/restore-state.json (also ConfigMap recipe-db-restore when created)\n' "$restore_state" >&2
  if [[ $preserve_readable == true ]]; then
    printf 'production: import is complete and writes remain blocked; investigate the read failure, then use restore-recheck with RECHECK-RESTORE-%s or preview/reset to select another backup. Do not re-import.\n' \
      "$backup_id" >&2
  else
    printf 'production: inspect lock-status, workloads and helper Pods; keep public ingress blocked. Do not rerun import into these volumes. Preserve partial data for investigation. For planned existing-cluster recovery, run recovery-plan again then recovery-reset with the same state and backup-bound confirmation. Otherwise stop every workload and use restore-abandon with this saved state, exact holder and ABANDON-<holder>-AFTER-ISOLATION; select new empty storage or reflash.\n' >&2
  fi
}

restore_abandon() {
  local state=$1 expected=$2 confirmation=$3 lease
  [[ $confirmation == "ABANDON-$expected-AFTER-ISOLATION" ]] \
    || production_fail "restore abandonment requires exact holder and ABANDON-<holder>-AFTER-ISOLATION confirmation"
  [[ $state == /* && -d $state && ! -L $state && $(realpath -e "$state") == "$state" &&
  -f $state/restore-state.json && ! -L $state/restore-state.json ]] \
    || production_fail "restore abandonment requires the original absolute regular recovery state"
  jq -e --arg holder "$expected" --arg target "$target" --arg cluster "$cluster" \
    --arg context "$context" --arg ns "$namespace" \
    --arg sha "$(sha256sum "$work/config.json" | cut -d ' ' -f 1)" '
    .version == 1 and .holder == $holder
    and (.status == "recovery-required" or .status == "in-progress")
    and .target == $target and .cluster == $cluster and .context == $context
    and .namespace == $ns and .configSha256 == $sha' "$state/restore-state.json" > /dev/null \
    || production_fail "restore abandonment state, target values or holder mismatch"
  connect
  lease=$(cluster_operation_lock_status)
  jq -e --arg holder "$expected" --rawfile state "$state/restore-state.json" '
    .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and .spec.holderIdentity == $holder
    and .metadata.annotations["recipe-db/operation"] == "restore"
    and .metadata.annotations["recipe-db/release"] == ($state | fromjson | .artifact)
    and (.metadata.annotations["recipe-db/phase"] != "acquired"
      or (($state | fromjson | .reset.acquisitionPending) == true
        and .metadata.uid == ($state | fromjson | .reset.leaseUid)))' <<< "$lease" > /dev/null \
    || production_fail "restore abandonment requires this exact retained post-preflight restore Lease"
  kube get deployments,statefulsets,replicasets,replicationcontrollers,daemonsets,jobs,cronjobs,horizontalpodautoscalers,pods -o json > "$work/restore-isolation.json"
  jq -e 'all(.items[];
    if .kind == "Deployment" or .kind == "StatefulSet" or .kind == "ReplicaSet" or .kind == "ReplicationController" then
      (.spec.replicas // 1) == 0 and (.status.replicas // 0) == 0
    elif .kind == "Job" then .spec.suspend == true and (.status.active // 0) == 0
    elif .kind == "CronJob" then .spec.suspend == true and (.status.active // [] | length) == 0
    else false end)' "$work/restore-isolation.json" > /dev/null \
    || production_fail "restore abandonment requires zero running or restartable workloads and no helper/worker Pods; isolate the target first"
  # Read this private Secret only into private staging; never print its contents.
  kube --namespace kube-system get secret recipe-db-routes -o json \
    > "$work/restore-isolation-routes-secret.json" 2> "$work/restore-isolation-routes-error"
  jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and (.data["routes.yml"] | type == "string")' \
    "$work/restore-isolation-routes-secret.json" > /dev/null 2>&1 \
    || production_fail "restore abandonment requires the retained public barrier; isolate ingress first"
  jq -er '.data["routes.yml"] | @base64d' "$work/restore-isolation-routes-secret.json" \
    > "$work/restore-isolation-routes.json" \
    || production_fail "restore abandonment cannot read the retained public barrier"
  restore_validate_public_barrier "$work/restore-isolation-routes.json" \
    || production_fail "restore abandonment requires the retained public barrier; isolate ingress first"
  restore_verify_installed_public_barrier
  restore_state=$state
  restore_cluster_state=true
  restore_state_write recovery-required isolated-new-target-required
  # The captured server UID/resourceVersion prevents deleting a changed holder.
  cluster_operation_lock_delete "$lease"
  restore_state_write abandoned isolated-new-target-required \
    || production_fail "isolation verified and Lease released, but abandonment state update failed; keep this target isolated and investigate"
  printf 'production: restore abandoned after isolation; data and public barrier preserved. Select a new empty target; never reuse this partial import.\n'
}

restore_fresh_target() {
  kube get namespace "$namespace" --ignore-not-found -o json > "$work/restore-namespace.json"
  if [[ -s $work/restore-namespace.json ]]; then
    jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"' \
      "$work/restore-namespace.json" > /dev/null \
      || production_fail "restore refuses an unowned namespace"
    kube get deployments,statefulsets,replicasets,replicationcontrollers,daemonsets,jobs,cronjobs,horizontalpodautoscalers,pods,services,ingresses,configmaps,secrets \
      -o json > "$work/restore-existing.json"
    # Kubernetes creates these namespace defaults without application state.
    jq -e '[.items[] | select(
      (.kind == "ConfigMap" and .metadata.name == "kube-root-ca.crt") | not)] | length == 0' \
      "$work/restore-existing.json" > /dev/null \
      || production_fail "restore requires a fresh deployment; existing workloads or application resources are never replaced"
    kube get pvc -o json > "$work/restore-existing-pvcs.json"
    jq -e --slurpfile config "$work/config.json" --arg ns "$namespace" '
      all(.items[]; .metadata.namespace == $ns
        and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
        and (.metadata.name as $name | $config[0].volumes | has($name))
        and .status.phase == "Bound" and .spec.accessModes == ["ReadWriteOnce"]
        and (.spec.volumeMode // "Filesystem") == "Filesystem"
        and .metadata.deletionTimestamp == null)' \
      "$work/restore-existing-pvcs.json" > /dev/null \
      || production_fail "restore refuses unknown, unowned, terminating or unbound existing PVCs"
  fi
  # Released/retained storage is not evidence of an empty destination.
  kube get pv -o json > "$work/restore-existing-pvs.json"
  jq -e --arg ns "$namespace" '
    all(.items[] | select(.spec.claimRef.namespace == $ns); .status.phase == "Bound")' \
    "$work/restore-existing-pvs.json" > /dev/null \
    || production_fail "restore refuses released or unbound retained volumes; select new empty storage"
}

restore_migration_target() {
  local name pvc inspect_expired_guard=${1:-false} guard_uid=
  printf '{"items":[]}\n' > "$work/restore-validated-guard.json"
  if [[ $inspect_expired_guard == true ]]; then
    restore_guard_validate_expired || return 1
    guard_uid=$restore_expired_guard_uid
  fi
  kube get namespace "$namespace" --ignore-not-found -o json > "$work/restore-namespace.json"
  jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"' \
    "$work/restore-namespace.json" > /dev/null \
    || production_fail "migration recovery requires the existing owned application namespace"
  kube get deployments,statefulsets,replicasets,replicationcontrollers,daemonsets,jobs,cronjobs,horizontalpodautoscalers,pods,services,ingresses,configmaps,secrets \
    -o json > "$work/restore-existing.json"
  jq -e 'all(.items[]; .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    or (.kind == "ConfigMap" and .metadata.name == "kube-root-ca.crt"))' \
    "$work/restore-existing.json" > /dev/null \
    || production_fail "migration recovery refuses unowned application resources"
  restore_backup_graphql_chain
  jq --slurpfile barrier "$work/restore-backup-graphql-chain.json" '
    {items:[.items[] | select(.kind == "Pod") | . as $pod |
      select(any($barrier[0].items[]; . == $pod) | not)]}' \
    "$work/restore-existing.json" > "$work/restore-preflight-pods.json"
  restore_workers_terminated "$work/restore-preflight-pods.json" "$guard_uid" \
    || production_fail "migration recovery requires stopped workloads and terminated workers"
  jq -e \
    --slurpfile barrier "$work/restore-backup-graphql-chain.json" \
    --slurpfile stopped "$work/restore-preflight-pods.json" \
    --slurpfile guard "$work/restore-validated-guard.json" "$production_monitoring_jq"'all(.items[];
    . as $resource |
    if any($guard[0].items[]; . == $resource)
      or any($barrier[0].items[]; . == $resource) then true
    elif monitoring then true
    elif .kind == "Deployment" or .kind == "StatefulSet" or
         .kind == "ReplicaSet" then
      (.spec.replicas // 0) == 0 and (.status.replicas // 0) == 0
    elif .kind == "ReplicationController" then
      (.spec.replicas // 0) == 0 and (.status.replicas // 0) == 0
    elif .kind == "DaemonSet" then
      (.status.desiredNumberScheduled // 0) == 0
      and (.status.numberReady // 0) == 0 and (.status.numberAvailable // 0) == 0
    elif .kind == "Job" then
      (.status.active // 0) == 0
      and (.spec.suspend == true or any(.status.conditions[]?;
        (.type == "Failed" or .type == "Complete") and .status == "True"))
    elif .kind == "CronJob" then
      .spec.suspend == true and ((.status.active // []) | length) == 0
    elif .kind == "HorizontalPodAutoscaler" then
      false
    elif .kind == "Pod" then
      any($barrier[0].items[]; . == $resource)
      or any($stopped[0].items[]; . == $resource)
    else true end)' "$work/restore-existing.json" > /dev/null \
    || production_fail "migration recovery requires stopped workloads and terminated workers"

  kube get pvc -o json > "$work/restore-existing-pvcs.json"
  jq -e --arg ns "$namespace" --arg storage "$storage_class" \
    --argjson volumes "$(jq -c '.volumes | del(.prometheus,.grafana) | keys' "$work/config.json")" '
    [.items[] | select(.metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics")] as $application |
    ([$application[].metadata.name] | sort) == ($volumes | sort)
    and all($application[];
      .metadata.namespace == $ns
      and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
      and .status.phase == "Bound"
      and (.spec.storageClassName == $storage or
        ($storage == "recipe-db-retained" and .spec.storageClassName == "local-path"))
      and .spec.accessModes == ["ReadWriteOnce"]
      and (.spec.volumeMode // "Filesystem") == "Filesystem"
      and .metadata.deletionTimestamp == null
      and (.spec.volumeName | type == "string" and length > 0))' \
    "$work/restore-existing-pvcs.json" > /dev/null \
    || production_fail "migration recovery requires exactly the configured owned, bound application PVCs"
  jq -e --arg ns "$namespace" --slurpfile expected "$work/backup-pvcs.jsonl" '
    ([.items[] | . as $pvc |
      select(any($expected[]; .pvc == $pvc.metadata.name)) | {
      name:.metadata.name,uid:.metadata.uid,volumeName:.spec.volumeName,
      storageClassName:.spec.storageClassName,
      requestedStorage:.spec.resources.requests.storage,
      capacity:.status.capacity.storage,accessModes:.spec.accessModes,
      volumeMode:(.spec.volumeMode // "Filesystem")
    }] | sort_by(.name))
    == ([$expected[] | {
      name:.pvc,uid:.storage.uid,volumeName:.storage.volumeName,
      storageClassName:.storage.storageClassName,
      requestedStorage:.storage.requestedStorage,capacity:.storage.capacity,
      accessModes:.storage.accessModes,volumeMode:.storage.volumeMode
    }] | sort_by(.name))
    and all(.items[]; .metadata.namespace == $ns)
  ' "$work/restore-existing-pvcs.json" > /dev/null \
    || production_fail "migration recovery PVC identities differ from the retained coordinated backup"
  if [[ $target == pi ]]; then
    kube get pv -o json > "$work/persistent-volumes.json" \
      || production_fail "cannot inspect Pi persistent volumes before recovery"
  fi
  while IFS= read -r name; do
    [[ -n $name ]] || continue
    pvc=$(jq -ce --arg name "$name" '.items[] | select(.metadata.name == $name)' \
      "$work/restore-existing-pvcs.json") \
      || production_fail "migration recovery PVC is missing: $name"
    if [[ $target == pi ]]; then
      production_storage_validate_existing_claim "$name" "$pvc" \
        || production_fail "migration recovery cannot verify Pi storage identity for $name"
    fi
  done < <(jq -r '.volumes | keys[] | select(. != "prometheus" and . != "grafana")' "$work/config.json")

  kube get pods -o json > "$work/restore-mounted-pods.json"
  jq -e --argjson volumes "$(jq -c '.volumes | del(.prometheus,.grafana) | keys' "$work/config.json")" '
    all(.items[];
      all(.spec.volumes[]? | .persistentVolumeClaim.claimName // empty;
        . as $claim | ($volumes | index($claim)) == null))
  ' "$work/restore-mounted-pods.json" > /dev/null \
    || production_fail "migration recovery requires every application storage worker to be terminated and unmounted"
}

restore_expected_graphql() {
  yq -o=json -I=0 'select(.kind == "Deployment" and .metadata.name == "graphql")' \
    "$work/rendered.yml" | jq -se --arg release "$artifact" \
    --arg image "$(jq -er '.images.graphql' "$work/pulled/release.json")" '
    if length == 1 and .[0].spec.template.metadata.annotations["recipe-db/release"] == $release
      and .[0].spec.template.spec.containers[0].image == $image
      and ([.[0].spec.template.spec.containers[0].env[]? | select(.name == "MODE")] |
        length == 1 and .[0].value == "production" and .[0].valueFrom == null)
    then .[0] | (.spec.template.spec.containers[0].env[] | select(.name == "MODE").value) = "backup"
    else error("expected the verified release GraphQL template") end
  ' > "$work/restore-expected-graphql.json" \
    || production_fail "cannot verify the expected recovery GraphQL barrier template"
}

restore_backup_graphql_chain() {
  printf '{"items":[]}\n' > "$work/restore-backup-graphql-chain.json"
  [[ -f $work/restore-expected-graphql.json ]] || return 0
  jq --arg ns "$namespace" \
    --slurpfile expected "$work/restore-expected-graphql.json" '
    def identity($kind):
      .kind == $kind and .apiVersion == (if $kind == "Pod" then "v1" else "apps/v1" end)
      and .metadata.namespace == $ns and .metadata.deletionTimestamp == null
      and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
      and .metadata.labels["app.kubernetes.io/name"] == "graphql"
      and (.metadata.uid | type == "string" and length > 0)
      and (.metadata.name | type == "string" and length > 0);
    def controller($kind; $parent):
      [.metadata.ownerReferences[]? | select(.controller == true)] == [{
        apiVersion:"apps/v1",kind:$kind,name:$parent.metadata.name,uid:$parent.metadata.uid,
        controller:true,blockOwnerDeletion:true}];
    def labels: . // {} | del(."pod-template-hash");
    def annotations: . // {} | del(."recipe-db/secrets-checksum");
    def probe:
      if . == null then null else
        .initialDelaySeconds = (.initialDelaySeconds // 0)
        | .timeoutSeconds = (.timeoutSeconds // 1) | .periodSeconds = (.periodSeconds // 10)
        | .successThreshold = (.successThreshold // 1) | .failureThreshold = (.failureThreshold // 3)
        | if .httpGet then .httpGet.scheme = (.httpGet.scheme // "HTTP") else . end
      end;
    def container:
      {
        name,image,command:(.command // []),args:(.args // []),env:(.env // []),
        envFrom:(.envFrom // []),resources:(.resources // {}),
        securityContext:(.securityContext // {}),
        restartPolicy:(.restartPolicy // null),lifecycle:(.lifecycle // {}),
        readinessProbe:(.readinessProbe | probe),livenessProbe:(.livenessProbe | probe),
        startupProbe:(.startupProbe | probe),
        volumeMounts:[.volumeMounts[]? | select(
          (.mountPath == "/var/run/secrets/kubernetes.io/serviceaccount"
            and .readOnly == true and (.name | startswith("kube-api-access-"))) | not)]};
    def spec:
      {containers:[.containers[]? | container],
       initContainers:[.initContainers[]? | container],ephemeralContainers:(.ephemeralContainers // []),
       volumes:[.volumes[]? | select(
         ((.name | startswith("kube-api-access-"))
           and any(.projected.sources[]?; .serviceAccountToken != null)) | not) |
         if .secret then .secret.defaultMode = (.secret.defaultMode // 420)
         elif .configMap then .configMap.defaultMode = (.configMap.defaultMode // 420)
         else . end],
       serviceAccountName:(.serviceAccountName // "default"),
       automountServiceAccountToken:(if has("automountServiceAccountToken")
         then .automountServiceAccountToken else true end),
       securityContext:(.securityContext // {}),hostNetwork:(.hostNetwork // false),
       hostPID:(.hostPID // false),hostIPC:(.hostIPC // false),
       dnsPolicy:(.dnsPolicy // "ClusterFirst"),dnsConfig:(.dnsConfig // {}),hostAliases:(.hostAliases // [])};
    def template($wanted):
      (.metadata.labels | labels) == ($wanted.metadata.labels | labels)
      and (.metadata.annotations | annotations) == ($wanted.metadata.annotations | annotations)
      and (.spec | spec) == ($wanted.spec | spec);
    .items as $resources | $expected[0] as $wanted | ($wanted.spec.replicas // 1) as $replicas |
    [$resources[] | select(identity("Deployment") and .metadata.name == "graphql"
      and .metadata.name == $wanted.metadata.name and .metadata.namespace == $wanted.metadata.namespace
      and .spec.selector == $wanted.spec.selector
      and (.spec.template | template($wanted.spec.template))
      and (.spec.template.spec.containers | length) == 1
      and (.spec.template.spec.containers[0].env | map(select(.name == "MODE"))) ==
        [{name:"MODE",value:"backup"}]
      and (.spec.replicas // 0) == $replicas and $replicas > 0
      and (.status.replicas // 0) == $replicas and (.status.readyReplicas // 0) == $replicas)] as $deployments |
    if ($deployments | length) != 1 then {items:[]} else
      $deployments[0] as $deployment |
      [$resources[] | select(identity("ReplicaSet") and controller("Deployment"; $deployment)
        and (.spec.template | template($deployment.spec.template))
        and (.spec.selector.matchLabels | labels) == $deployment.spec.selector.matchLabels
        and (.spec.selector.matchExpressions // []) == ($deployment.spec.selector.matchExpressions // [])
        and (.spec.replicas // 0) == $replicas
        and (.status.replicas // 0) == $replicas and (.status.readyReplicas // 0) == $replicas)] as $sets |
      if ($sets | length) != 1 then {items:[]} else
        $sets[0] as $set |
        [$resources[] | select(identity("Pod") and controller("ReplicaSet"; $set)
          and (.metadata.name | startswith($set.metadata.name + "-"))
          and .metadata.generateName == ($set.metadata.name + "-")
          and (.metadata.labels | labels) == ($set.spec.template.metadata.labels | labels)
          and (.metadata.annotations | annotations) ==
            ($set.spec.template.metadata.annotations | annotations)
          and (.spec | spec) == ($set.spec.template.spec | spec)
          and all(.spec.volumes[]?; .persistentVolumeClaim == null and .hostPath == null)
          and .status.phase == "Running"
          and (.status.containerStatuses | type == "array" and length == 1
            and .[0].name == "graphql" and .[0].ready == true and .[0].state.running != null))] as $pods |
        if ($pods | length) == $replicas and ([$pods[].metadata.uid] | unique | length) == $replicas
        then {items:([$deployment,$set] + $pods)} else {items:[]} end
      end
    end
  ' "$work/restore-existing.json" > "$work/restore-backup-graphql-chain.json"
}

restore_volume_pod() {
  local name=$1 allow_populated=${2:-false} pod="restore-volume-$1"
  local helper_command="trap 'exit 0' TERM QUIT; while :; do sleep 1; done"
  jq -n --arg name "$pod" --arg ns "$namespace" --arg image "$copy_image" \
    --arg pvc "$name" --arg holder "$lock_holder" --argjson timeout "$timeout" \
    --arg command "$helper_command" \
    --argjson resources "$(jq -c .resources "$work/config.json")" '
    {apiVersion:"v1",kind:"Pod",metadata:{name:$name,namespace:$ns,
      labels:{"app.kubernetes.io/part-of":"recipe-db","app.kubernetes.io/name":"restore-volume",
        "recipe-db/restore-holder":$holder}},
      spec:{restartPolicy:"Never",automountServiceAccountToken:false,
        activeDeadlineSeconds:($timeout * 10),
        securityContext:{runAsUser:0,runAsGroup:0},
        containers:[{name:"restore",image:$image,command:["sh","-ec",$command],
          resources:$resources,volumeMounts:[{name:"data",mountPath:"/data"}]}],
        volumes:[{name:"data",persistentVolumeClaim:{claimName:$pvc}}]}}' \
    > "$work/restore-volume-pod.json" || return 1
  kube create -f "$work/restore-volume-pod.json" > /dev/null || return 1
  kube wait --for=condition=Ready "pod/$pod" --timeout="${timeout}s" > /dev/null || return 1
  kube get pvc "$name" -o json > "$work/restore-pvc.json" || return 1
  jq -e --arg ns "$namespace" --arg name "$name" --arg class "$storage_class" '
    .metadata.namespace == $ns and .metadata.name == $name
    and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and .status.phase == "Bound" and .spec.accessModes == ["ReadWriteOnce"]
    and (.spec.volumeMode // "Filesystem") == "Filesystem"
    and (.spec.storageClassName == $class or ($class == "recipe-db-retained" and .spec.storageClassName == "local-path"))' \
    "$work/restore-pvc.json" > /dev/null || return 1
  if [[ $target == pi ]]; then
    kube get pv -o json > "$work/persistent-volumes.json" || return 1
    production_storage_validate_existing_claim "$name" "$(cat "$work/restore-pvc.json")" || return 1
  fi
  if [[ $allow_populated != true ]]; then
    # Hidden files, initialized databases and apparently disposable caches all count as data.
    kube exec "$pod" -- sh -ec 'test -d /data && test ! -L /data &&
      entries=$(find /data -mindepth 1 -maxdepth 1 -print -quit) || exit 1
      test -z "$entries"' || {
      printf 'production: destination volume %s is populated; NOTHING will be wiped, overwritten or merged\n' "$name" >&2
      return 1
    }
  else
    kube exec "$pod" -- sh -ec 'test -d /data && test ! -L /data' || return 1
  fi
  jq -cn --arg name "$name" --arg uid "$(jq -r .metadata.uid "$work/restore-pvc.json")" \
    '{name:$name,uid:$uid}' >> "$work/restore-pvc-identities.jsonl"
}

restore_validate_retained_runtime_secret() {
  local retained="$snapshot.previous-runtime-secret.json" parent
  parent=$(dirname "$snapshot")
  [[ $(stat -c %u "$parent") == "$EUID" &&
  $((8#$(stat -c %a "$parent") & 022)) == 0 ]] \
    || production_fail "retained credential parent must be owned by the operator and not writable by other users"
  [[ -f $retained && ! -L $retained && $(stat -c %u "$retained") == "$EUID" &&
  $((8#$(stat -c %a "$retained") & 077)) == 0 ]] \
    || production_fail "migration recovery requires securely retained previous-release runtime credentials"
  jq -e --slurpfile state "$snapshot/backup-state.json" '
    (.backupId | type == "string") and .backupId == $state[0].backupId and .source == $state[0].source
    and (.data | type == "object" and length > 0)' \
    "$retained" > /dev/null \
    || production_fail "retained runtime credentials do not belong to this backup and previous release"
}

restore_validate_migration_secrets() {
  local key expected retained="$snapshot.previous-runtime-secret.json"
  restore_validate_retained_runtime_secret
  for key in "${operator_secret_keys[@]}"; do
    expected=$(base64 -w0 "$work/$key") \
      || production_fail "could not validate the retained previous-release credential: $key"
    jq -e --arg key "$key" --arg expected "$expected" '.data[$key] == $expected' \
      "$retained" > /dev/null \
      || production_fail "retained runtime credentials do not match the previous-release configuration"
  done
  for key in graphql-ingress-secret typesense-api-key; do
    jq -jer --arg key "$key" '.data[$key] | @base64d' \
      "$retained" > "$work/$key" \
      || production_fail "retained runtime Secret is missing a required previous-release credential"
  done
  if jq -e '.data | has("grafana-admin-password")' "$retained" > /dev/null; then
    production_read_grafana_password "$retained"
  fi
  jq -eRs 'test("^[A-Za-z0-9_-]{43}\\z")' "$work/graphql-ingress-secret" > /dev/null \
    || production_fail "retained GraphQL ingress credential is invalid"
  jq -eRs 'test("^[0-9a-f]{64}\\n?\\z")' "$work/typesense-api-key" > /dev/null \
    || production_fail "retained Typesense credential is invalid"
  if [[ $command == release-recovery-reopen ]]; then
    kube get secret recipe-db-runtime -o json > "$work/restore-runtime-secret.json" \
      || production_fail "cannot verify restored runtime credentials before reopening"
    jq -e --slurpfile retained "$retained" '
      .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
      and .data == $retained[0].data' "$work/restore-runtime-secret.json" > /dev/null \
      || production_fail "restored runtime credentials differ from the retained previous release"
  fi
}

restore_guard_manifest() {
  local name="recovery-guard-$backup_id" operation_uid=${restore_operation_lease_uid:-}
  if [[ -z $operation_uid && -n ${restore_state:-} && -f $restore_state/restore-state.json ]]; then
    operation_uid=$(jq -r '.reset.leaseUid // empty' "$restore_state/restore-state.json") || return 1
  fi
  local barrier=
  if [[ -f $work/restore-barrier-routes.json ]]; then barrier=$(cat "$work/restore-barrier-routes.json"); fi
  if [[ ! -f $work/recovery-controller-inventory.json ]]; then
    if [[ -n ${restore_state:-} && -f $restore_state/restore-state.json ]]; then
      jq '.restoreGuardInventory // .reset.guardInventory // .reset.pendingRestoreState.reset.guardInventory // {items:[]}' \
        "$restore_state/restore-state.json" \
        > "$work/recovery-controller-inventory.json" || return 1
    else
      printf '{"items":[]}\n' > "$work/recovery-controller-inventory.json"
    fi
  fi
  if [[ -n ${restore_state:-} && -f $restore_state/restore-state.json ]] \
    && jq -e '.reset != null or
      (.status == "in-progress" and .restoreGuardInventory == null)' \
      "$restore_state/restore-state.json" > /dev/null; then
    jq --slurpfile inventory "$work/recovery-controller-inventory.json" \
      '.restoreGuardInventory={items:[$inventory[0].items[] |
        select(.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db") |
        {kind,metadata:{name:.metadata.name,labels:{"app.kubernetes.io/part-of":"recipe-db"}}}]} |
        if .reset != null then .reset.guardInventory=.restoreGuardInventory else . end' \
      "$restore_state/restore-state.json" > "$restore_state/restore-state.next" || return 1
    mv "$restore_state/restore-state.next" "$restore_state/restore-state.json" || return 1
  fi
  cat > "$work/restore-guard.sh" << 'EOF'
set -eu
trap 'exit 0' TERM INT QUIT
ca=/var/run/secrets/kubernetes.io/serviceaccount/ca.crt
api="https://$KUBERNETES_SERVICE_HOST:$KUBERNETES_SERVICE_PORT"
request() {
  token=$(cat /var/run/secrets/kubernetes.io/serviceaccount/token) || return 1
  curl -fsS --connect-timeout 3 --max-time 5 --cacert "$ca" \
    -H "Authorization: Bearer $token" "$@"
}
patch() {
  request -X PATCH -H 'Content-Type: application/merge-patch+json' \
    --data "$2" "$api$1" > /dev/null
}
stop_patch() {
  code=$(request -X PATCH -H "Content-Type: ${3:-application/merge-patch+json}" \
    --data "$2" -o /dev/null -w '%{http_code}' "$api$1") || {
    [ "$code" = 404 ] || return 1
  }
}
pods_gone() {
  workers=$(request "$api/api/v1/namespaces/$NAMESPACE/pods?labelSelector=$1") || return 1
  # PodList metadata has no name; every listed Pod does, including terminating Pods.
  printf '%s\n' "$workers" | grep -q '"kind"[[:space:]]*:[[:space:]]*"PodList"' \
    && ! printf '%s\n' "$workers" | grep -q '"name"[[:space:]]*:'
}
completion_released() {
  [ -n "${OPERATION_UID:-}" ] || return 1
  completion=$(request "$api$heartbeat") || return 1
  printf '%s\n' "$completion" | grep -q '"completionReady"[[:space:]]*:[[:space:]]*"true"' || return 1
  response=$(request -w '\n%{http_code}' \
    "$api/apis/coordination.k8s.io/v1/namespaces/kube-system/leases/recipe-db-deploy") || {
    [ "$(printf '%s\n' "$response" | tail -n 1)" = 404 ] || return 1
  }
  [ "$(printf '%s\n' "$response" | tail -n 1)" != 404 ] || return 0
  printf '%s\n' "$response" | grep -q '"kind"[[:space:]]*:[[:space:]]*"Lease"' || return 1
  printf '%s\n' "$response" | grep -q '"uid"[[:space:]]*:[[:space:]]*"[^"]\+"' || return 1
  ! printf '%s\n' "$response" | grep -F "\"$OPERATION_UID\"" > /dev/null
}
public_barrier_closed() {
  local service
  service=$(request "$api/api/v1/namespaces/kube-system/services/traefik") || return 1
  printf '%s\n' "$service" | grep -q '"type"[[:space:]]*:[[:space:]]*"ClusterIP"' \
    && ! printf '%s\n' "$service" |
      grep -Eq '"externalIPs"[[:space:]]*:[[:space:]]*\[[[:space:]]*"' \
    && ! printf '%s\n' "$service" |
      grep -Eq '"ingress"[[:space:]]*:[[:space:]]*\[[[:space:]]*\{'
}
heartbeat="/api/v1/namespaces/$NAMESPACE/configmaps/$GUARD"
patch "$heartbeat" '{"data":{"ready":"true","observedPulse":"initial"}}'
last=''
stale=0
barrier_restart_count=0
while [ "$stale" -lt 6 ]; do
  if current=$(request "$api$heartbeat"); then
    current=$(printf '%s\n' "$current" | sed -n 's/.*"pulse":[[:space:]]*"\([^"]*\)".*/\1/p')
    [ -n "$current" ] || break
    patch "$heartbeat" "{\"data\":{\"observedPulse\":\"$current\"}}" || break
    if [ "$current" != "$last" ]; then stale=0; else stale=$((stale + 1)); fi
    last=$current
    if [ -n "${BARRIER_ROUTES:-}" ] && [ -n "${OPERATION_UID:-}" ] \
      && ! public_barrier_closed; then
      stop_patch "/api/v1/namespaces/kube-system/services/traefik" \
        '{"spec":{"type":"ClusterIP","externalIPs":null}}' || break
      barrier_restart_count=$((barrier_restart_count + 1))
      restart_id="${OPERATION_UID:-$HOLDER}-$current-$barrier_restart_count"
      stop_patch "/apis/apps/v1/namespaces/kube-system/deployments/traefik" \
        "{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"recipe-db/ingress-barrier-restart\":\"$restart_id\"}}}}}" \
        || break
      public_barrier_closed || break
    fi
  else
    break
  fi
  sleep 5
done
if completion_released; then
  # Durable success and release of this exact Lease make shutdown unnecessary.
  # Keep the Job alive for the command's ordinary, bounded guard removal.
  while :; do sleep 5; done
fi
printf 'Recovery command heartbeat lost; stopping recovery workers. Access barrier and ownership remain.\n' >&2
patch "$heartbeat" '{"data":{"expired":"true"}}' || {
  printf 'Cannot record guard expiry; shutdown remains required.\n' >&2
}
reported=false
while :; do
  failed=false
  if [ -n "${BARRIER_ROUTES:-}" ]; then
    if stop_patch "/api/v1/namespaces/kube-system/services/traefik" \
      '{"spec":{"type":"ClusterIP","externalIPs":null}}'; then
      barrier_restart_count=$((barrier_restart_count + 1))
      restart_id="${OPERATION_UID:-$HOLDER}-$barrier_restart_count"
      stop_patch "/apis/apps/v1/namespaces/kube-system/deployments/traefik" \
        "{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"recipe-db/ingress-barrier-restart\":\"$restart_id\"}}}}}" \
        || failed=true
    else
      failed=true
    fi
    stop_patch "/api/v1/namespaces/kube-system/services/recipe-db-internal" \
      '{"spec":{"ports":[{"port":80,"targetPort":3000}]}}' application/strategic-merge-patch+json || failed=true
    stop_patch "/api/v1/namespaces/kube-system/secrets/recipe-db-routes" \
      "{\"data\":{\"routes.yml\":\"$BARRIER_ROUTES\"}}" || failed=true
  fi
  for name in $WORKLOADS; do
    stop_patch "/apis/apps/v1/namespaces/$NAMESPACE/deployments/$name/scale" \
      '{"spec":{"replicas":0}}' || failed=true
  done
  for name in ${STATEFULSETS:-}; do
    stop_patch "/apis/apps/v1/namespaces/$NAMESPACE/statefulsets/$name/scale" \
      '{"spec":{"replicas":0}}' || failed=true
  done
  for name in ${REPLICASETS:-}; do
    stop_patch "/apis/apps/v1/namespaces/$NAMESPACE/replicasets/$name/scale" \
      '{"spec":{"replicas":0}}' || failed=true
  done
  for name in ${REPLICATIONCONTROLLERS:-}; do
    stop_patch "/api/v1/namespaces/$NAMESPACE/replicationcontrollers/$name/scale" \
      '{"spec":{"replicas":0}}' || failed=true
  done
  for name in ${DAEMONSETS:-}; do
    stop_patch "/apis/apps/v1/namespaces/$NAMESPACE/daemonsets/$name" \
      '{"spec":{"template":{"spec":{"nodeSelector":{"recipe-db/recovery-stopped":"true"}}}}}' || failed=true
  done
  for name in ${JOBS:-}; do
    stop_patch "/apis/batch/v1/namespaces/$NAMESPACE/jobs/$name" \
      '{"spec":{"suspend":true}}' || failed=true
  done
  for name in ${CRONJOBS:-}; do
    stop_patch "/apis/batch/v1/namespaces/$NAMESPACE/cronjobs/$name" \
      '{"spec":{"suspend":true}}' || failed=true
  done
  for name in ${AUTOSCALERS:-}; do
    code=$(request -X DELETE --data '{"kind":"DeleteOptions","apiVersion":"v1"}' \
      -H 'Content-Type: application/json' -o /dev/null -w '%{http_code}' \
      "$api/apis/autoscaling/v2/namespaces/$NAMESPACE/horizontalpodautoscalers/$name") || {
      [ "$code" = 404 ] || failed=true
    }
  done
  # Suspension retains completed Pods. The TTL controller removes this owned Job and its Pods.
  stop_patch "/apis/batch/v1/namespaces/$NAMESPACE/jobs/nats-init" \
    '[{"op":"test","path":"/metadata/labels/app.kubernetes.io~1part-of","value":"recipe-db"},
      {"op":"add","path":"/spec/suspend","value":true},
      {"op":"add","path":"/spec/ttlSecondsAfterFinished","value":0}]' \
    application/json-patch+json || failed=true
  for name in $HELPERS ${WORKER_PODS:-}; do
    # A missing helper is already stopped. Never force-delete a running storage Pod.
    code=$(request -X DELETE --data '{"kind":"DeleteOptions","apiVersion":"v1"}' \
      -H 'Content-Type: application/json' -o /dev/null -w '%{http_code}' \
      "$api/api/v1/namespaces/$NAMESPACE/pods/$name") || {
      [ "$code" = 404 ] || failed=true
    }
  done
  for name in $WORKLOADS; do
    pods_gone "app.kubernetes.io%2Fname%3D$name" || failed=true
  done
  pods_gone 'job-name%3Dnats-init' || failed=true
  pods_gone "recipe-db%2Frestore-holder%3D$HOLDER" || failed=true
  patch "$heartbeat" '{"data":{"expired":"true"}}' || failed=true
  if [ "$failed" = false ]; then
    if [ "$reported" = false ]; then
      printf 'Worker termination verified; shutdown guard remains armed until explicitly stopped.\n' >&2
      reported=true
    fi
  else
    printf 'Recovery worker shutdown incomplete; retrying shutdown only. Inspect terminating workers and the recovery guard.\n' >&2
    reported=false
  fi
  sleep 5
done
EOF
  jq -n --arg ns "$namespace" --arg name "$name" --arg holder "$backup_id" \
    --arg operationUid "$operation_uid" --arg barrier "$barrier" \
    --arg image "$(jq -r '.infrastructure.maintenance' "$work/config.json")" \
    --argjson workloads "$(jq -c '[.[].name]' "$work/prior-workloads.json")" \
    --argjson helpers "$(jq -c '[.volumes | keys[] | "restore-volume-" + .]' "$work/config.json")" \
    --slurpfile inventory "$work/recovery-controller-inventory.json" \
    --rawfile script "$work/restore-guard.sh" "$production_monitoring_jq"'
    def names($kind): [$inventory[0].items[] |
      select(.kind == $kind and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db") |
      select(monitoring | not) |
      .metadata.name | select(type == "string" and test("^[a-z0-9][a-z0-9.-]*$"))] | unique;
    (names("Deployment") + $workloads | unique) as $allWorkloads |
    names("StatefulSet") as $statefulSets | names("ReplicaSet") as $replicaSets |
    names("ReplicationController") as $replicationControllers | names("DaemonSet") as $daemonSets |
    names("Job") as $jobs | names("CronJob") as $cronJobs |
    names("HorizontalPodAutoscaler") as $autoscalers | names("Pod") as $workerPods |
    def meta: {name:$name,namespace:$ns,labels:{"app.kubernetes.io/part-of":"recipe-db",
      "recipe-db/restore-holder":$holder}};
    {apiVersion:"v1",kind:"List",items:[
      {apiVersion:"v1",kind:"ServiceAccount",metadata:meta},
      {apiVersion:"rbac.authorization.k8s.io/v1",kind:"Role",metadata:meta,rules:[
        {apiGroups:[""],resources:["configmaps"],resourceNames:[$name],verbs:["get","patch"]},
        {apiGroups:["apps"],resources:["deployments/scale"],resourceNames:$allWorkloads,verbs:["patch"]},
        {apiGroups:["apps"],resources:["statefulsets/scale"],resourceNames:$statefulSets,verbs:["patch"]},
        {apiGroups:["apps"],resources:["replicasets/scale"],resourceNames:$replicaSets,verbs:["patch"]},
        {apiGroups:[""],resources:["replicationcontrollers/scale"],resourceNames:$replicationControllers,verbs:["patch"]},
        {apiGroups:["apps"],resources:["daemonsets"],resourceNames:$daemonSets,verbs:["patch"]},
        {apiGroups:["batch"],resources:["jobs"],resourceNames:(["nats-init"] + $jobs | unique),verbs:["patch"]},
        {apiGroups:["batch"],resources:["cronjobs"],resourceNames:$cronJobs,verbs:["patch"]},
        {apiGroups:["autoscaling"],resources:["horizontalpodautoscalers"],resourceNames:$autoscalers,verbs:["delete"]},
        {apiGroups:[""],resources:["pods"],resourceNames:($helpers + $workerPods | unique),verbs:["delete"]},
        {apiGroups:[""],resources:["pods"],verbs:["list"]}]},
      {apiVersion:"rbac.authorization.k8s.io/v1",kind:"RoleBinding",metadata:meta,
        roleRef:{apiGroup:"rbac.authorization.k8s.io",kind:"Role",name:$name},
        subjects:[{kind:"ServiceAccount",name:$name,namespace:$ns}]},
      {apiVersion:"v1",kind:"Secret",metadata:meta,type:"Opaque",stringData:{routes:($barrier | @base64)}},
      (if $operationUid != "" then
        {apiVersion:"rbac.authorization.k8s.io/v1",kind:"Role",metadata:(meta | .namespace="kube-system"),rules:[
          {apiGroups:[""],resources:["secrets"],resourceNames:["recipe-db-routes"],verbs:["patch"]},
          {apiGroups:[""],resources:["services"],resourceNames:["recipe-db-internal","traefik"],verbs:["get","patch"]},
          {apiGroups:["apps"],resources:["deployments"],resourceNames:["traefik"],verbs:["patch"]},
          {apiGroups:["coordination.k8s.io"],resources:["leases"],resourceNames:["recipe-db-deploy"],verbs:["get"]}]},
        {apiVersion:"rbac.authorization.k8s.io/v1",kind:"RoleBinding",metadata:(meta | .namespace="kube-system"),
          roleRef:{apiGroup:"rbac.authorization.k8s.io",kind:"Role",name:$name},
          subjects:[{kind:"ServiceAccount",name:$name,namespace:$ns}]}
       else empty end),
      {apiVersion:"v1",kind:"ConfigMap",metadata:meta,data:{ready:"false",expired:"false",pulse:"initial"}},
      {apiVersion:"batch/v1",kind:"Job",metadata:meta,spec:{backoffLimit:0,template:{
        metadata:{labels:{"app.kubernetes.io/part-of":"recipe-db","recipe-db/recovery-guard":$holder}},
        spec:{restartPolicy:"Never",serviceAccountName:$name,
          containers:[{name:"guard",image:$image,command:["sh","-ec",$script],
            env:[{name:"NAMESPACE",value:$ns},{name:"GUARD",value:$name},
              {name:"HOLDER",value:$holder},
              {name:"OPERATION_UID",value:$operationUid},
              {name:"BARRIER_ROUTES",valueFrom:{secretKeyRef:{name:$name,key:"routes"}}},
              {name:"WORKLOADS",value:($allWorkloads | join(" "))},
              {name:"STATEFULSETS",value:($statefulSets | join(" "))},
              {name:"REPLICASETS",value:($replicaSets | join(" "))},
              {name:"REPLICATIONCONTROLLERS",value:($replicationControllers | join(" "))},
              {name:"DAEMONSETS",value:($daemonSets | join(" "))},
              {name:"JOBS",value:($jobs | join(" "))},
              {name:"CRONJOBS",value:($cronJobs | join(" "))},
              {name:"AUTOSCALERS",value:($autoscalers | join(" "))},
              {name:"WORKER_PODS",value:($workerPods | join(" "))},
              {name:"HELPERS",value:($helpers | join(" "))}],
            resources:{requests:{cpu:"10m",memory:"16Mi"},limits:{memory:"64Mi"}}}]}}}}]} |
      .items |= map(if .kind == "Role" then
        .rules |= map(select(.resourceNames == null or (.resourceNames | length) > 0))
        else . end)' \
    > "$work/restore-guard.json" || return 1
}

restore_guard_start() {
  local parent_pid=$BASHPID deadline=$((SECONDS + timeout))
  restore_guard_name="recovery-guard-$backup_id"
  kube get "rolebinding/$restore_guard_name" "role/$restore_guard_name" \
    "serviceaccount/$restore_guard_name" "configmap/$restore_guard_name" "secret/$restore_guard_name" \
    --ignore-not-found -o json > "$work/restore-existing-guard-resources.json" || return 1
  if [[ ! -s $work/restore-existing-guard-resources.json ]]; then
    printf '{"items":[]}\n' > "$work/restore-existing-guard-resources.json"
  fi
  jq -e --arg holder "$backup_id" 'all(.items[];
    .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and .metadata.labels["recipe-db/restore-holder"] == $holder)' \
    "$work/restore-existing-guard-resources.json" > /dev/null \
    || production_fail "recovery guard resources have drifted"
  kube get job "$restore_guard_name" --ignore-not-found -o json > "$work/restore-old-guard.json" || return 1
  if [[ -s $work/restore-old-guard.json ]]; then
    jq -e --arg holder "$backup_id" '
      .metadata.labels["recipe-db/restore-holder"] == $holder
      and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
      and (.status.active // 0) == 0' "$work/restore-old-guard.json" > /dev/null \
      || production_fail "an existing recovery guard is unowned or still active"
    kube delete job "$restore_guard_name" --wait=true --timeout="${timeout}s" > /dev/null || return 1
  fi
  restore_guard_manifest || return 1
  if jq -e '.items[] | select(.kind == "Role" and .metadata.namespace == "kube-system")' \
    "$work/restore-guard.json" > /dev/null; then
    [[ -s $work/restore-barrier-routes.json ]] || production_fail "guard requires staged access-barrier routes"
    kube --namespace kube-system get "rolebinding/$restore_guard_name" "role/$restore_guard_name" \
      --ignore-not-found -o json > "$work/restore-existing-system-guard.json" || return 1
    if [[ -s $work/restore-existing-system-guard.json ]]; then
      jq -e --arg holder "$backup_id" 'all(.items[];
        .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
        and .metadata.labels["recipe-db/restore-holder"] == $holder)' \
        "$work/restore-existing-system-guard.json" > /dev/null \
        || production_fail "refusing to replace foreign cross-namespace recovery guard permissions"
    fi
  fi
  if jq -e 'any(.items[]; .metadata.namespace == "kube-system")' \
    "$work/restore-guard.json" > /dev/null; then
    jq '.items |= map(select(.metadata.namespace == "kube-system"))' \
      "$work/restore-guard.json" > "$work/restore-guard-system.json" || return 1
    kube --namespace kube-system apply -f "$work/restore-guard-system.json" > /dev/null || return 1
  fi
  jq --arg ns "$namespace" '.items |= map(select(.metadata.namespace == $ns and .kind != "Job"))' \
    "$work/restore-guard.json" > "$work/restore-guard-prerequisites.json" || return 1
  kube apply -f "$work/restore-guard-prerequisites.json" > /dev/null || return 1
  jq -e '.items[] | select(.kind == "Job")' \
    "$work/restore-guard.json" > "$work/restore-guard-job.json" || return 1
  kube apply -f "$work/restore-guard-job.json" > /dev/null || return 1
  restore_guard_started=true
  while ((SECONDS < deadline)); do
    kube get configmap "$restore_guard_name" -o json > "$work/restore-guard-status.json" || return 1
    if jq -e '.data.ready == "true" and .data.expired == "false"' \
      "$work/restore-guard-status.json" > /dev/null \
      && kube get job "$restore_guard_name" -o json > "$work/restore-guard-job-status.json" \
      && jq -e '(.status.active // 0) == 1
        and all(.status.conditions[]?; .type != "Failed" and .type != "Complete")' \
        "$work/restore-guard-job-status.json" > /dev/null; then
      restore_guard_uid=$(jq -er '.metadata.uid | select(type == "string" and length > 0)' \
        "$work/restore-guard-job-status.json") || return 1
      (
        trap - EXIT INT TERM
        observed_pulse=initial
        observed_at=$SECONDS
        while kill -0 "$parent_pid" 2> /dev/null; do
          if ! kube get configmap "$restore_guard_name" -o json > "$work/restore-guard-monitor-configmap.json" \
            || ! jq -e '.data.ready == "true" and .data.expired == "false"' \
              "$work/restore-guard-monitor-configmap.json" > /dev/null \
            || ! current_pulse=$(jq -er '.data.observedPulse' "$work/restore-guard-monitor-configmap.json") \
            || ! kube get job "$restore_guard_name" -o json > "$work/restore-guard-monitor-job.json" \
            || ! jq -e '(.status.active // 0) == 1
              and all(.status.conditions[]?; .type != "Failed" and .type != "Complete")' \
              "$work/restore-guard-monitor-job.json" > /dev/null \
            || ! kube patch configmap "$restore_guard_name" --type=merge \
              -p "{\"data\":{\"pulse\":\"$(date -u +%s%N)\"}}" > /dev/null; then
            printf 'Recovery shutdown guard or heartbeat lost; terminating the recovery command.\n' >&2
            kill -TERM "$parent_pid" || exit 1
            exit 1
          fi
          if [[ $current_pulse != "$observed_pulse" ]]; then
            observed_pulse=$current_pulse
            observed_at=$SECONDS
          elif ((SECONDS - observed_at >= 20)); then
            printf 'Recovery shutdown guard or heartbeat lost: guard stopped acknowledging pulses; terminating the recovery command.\n' >&2
            kill -TERM "$parent_pid" || exit 1
            exit 1
          fi
          sleep 5
        done
      ) > "$work/restore-guard-heartbeat.log" 2>&1 &
      restore_guard_heartbeat_pid=$!
      return 0
    fi
    sleep 1
  done
  production_fail "recovery shutdown guard did not become ready; storage has not been cleared"
}

restore_guard_stop() {
  local deadline=$((SECONDS + timeout)) expired_guard=${restore_expired_guard_uid:-}
  local resource_namespace resource_kind resource_name resource_uid
  [[ ${restore_guard_started:-false} == true ]] || return 0
  if [[ -n ${restore_guard_heartbeat_pid:-} ]]; then
    kill "$restore_guard_heartbeat_pid" 2> /dev/null || true
    wait "$restore_guard_heartbeat_pid" 2> /dev/null || true
    restore_guard_heartbeat_pid=
  fi
  if [[ -n $expired_guard ]]; then
    restore_delete_with_uid_precondition job "$namespace" "$restore_guard_name" "$expired_guard" \
      || return 1
  else
    kube delete job "$restore_guard_name" --wait=true --timeout="${timeout}s" > /dev/null || return 1
  fi
  while :; do
    kube get pods -l "recipe-db/recovery-guard=$backup_id" -o json \
      > "$work/restore-remaining-guard-pods.json" || return 1
    if jq -e '.items | length == 0' "$work/restore-remaining-guard-pods.json" > /dev/null; then
      break
    fi
    if ((SECONDS >= deadline)); then
      printf 'production: recovery shutdown guard Pods have not terminated within the bounded wait\n' >&2
      return 1
    fi
    sleep 1
  done
  if [[ -n $expired_guard ]]; then
    while IFS=$'\t' read -r resource_namespace resource_kind resource_name resource_uid; do
      resource_kind=${resource_kind,,}
      restore_delete_with_uid_precondition "$resource_kind" "$resource_namespace" \
        "$resource_name" "$resource_uid" || return 1
    done < <(jq -r '.items[] |
      [.metadata.namespace,.kind,.metadata.name,.metadata.uid] | @tsv' \
      "$work/restore-validated-guard-resources.json")
  else
    kube delete rolebinding,role,serviceaccount,configmap "$restore_guard_name" > /dev/null || return 1
    kube delete secret "$restore_guard_name" --ignore-not-found > /dev/null || return 1
  fi
  if [[ -z $expired_guard && -f $work/restore-guard.json ]] \
    && jq -e '.items[] | select(.kind == "Role" and .metadata.namespace == "kube-system")' \
      "$work/restore-guard.json" > /dev/null; then
    kube --namespace kube-system delete rolebinding,role "$restore_guard_name" --ignore-not-found > /dev/null || return 1
  fi
  restore_guard_started=false
  restore_expired_guard_uid=
}

restore_guard_assert_absent() {
  local name="recovery-guard-$backup_id"
  kube get job "$name" --ignore-not-found -o json > "$work/restore-remaining-guard.json" || return 1
  [[ ! -s $work/restore-remaining-guard.json ]] \
    || {
      printf 'production: reopening requires the recovery shutdown guard to be terminated and removed\n' >&2
      return 1
    }
  kube get pods -l "recipe-db/recovery-guard=$backup_id" -o json \
    > "$work/restore-remaining-guard-pods.json" || return 1
  jq -e '.items | length == 0' "$work/restore-remaining-guard-pods.json" > /dev/null \
    || {
      printf 'production: reopening requires every recovery shutdown guard Pod to be gone\n' >&2
      return 1
    }
}

restore_guard_validate_expired() {
  local name="recovery-guard-$backup_id"
  local reassert_barrier=${1:-false}
  local expected resource_kind resource_name resource_namespace
  # A retry has a new operation Lease UID; the expired guard retains the previous UID.
  local guard_spec_check='
    def guard_containers:
      [.containers[] | {name,image,command,
        env: [.env[] | select(.name != "OPERATION_UID") |
          {name,value:(.value // ""),valueFrom}]}];
    def matches_guard($wanted):
      .serviceAccountName == $wanted.serviceAccountName
      and .restartPolicy == $wanted.restartPolicy
      and (.initContainers // []) == [] and (.ephemeralContainers // []) == []
      and (.hostNetwork // false) == false and (.hostPID // false) == false
      and (.hostIPC // false) == false
      and all(.volumes[]?; .persistentVolumeClaim == null and .hostPath == null)
      and guard_containers == ($wanted | guard_containers)
      and all(.containers[]; (.args // []) == [] and (.envFrom // []) == []
        and (.securityContext // {}) == {});
  '
  restore_expired_guard_uid=
  printf '{"items":[]}\n' > "$work/restore-validated-guard.json"
  kube get job "$name" --ignore-not-found -o json > "$work/restore-expired-guard.json" || return 1
  [[ -s $work/restore-expired-guard.json ]] || return 0
  kube --namespace kube-system get secret recipe-db-routes -o json \
    > "$work/restore-expired-guard-active-routes-secret.json" || return 1
  jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and (.data["routes.yml"] | type == "string")' \
    "$work/restore-expired-guard-active-routes-secret.json" > /dev/null \
    || production_fail "expired recovery guard cannot verify the active public route Secret"
  jq -er '.data["routes.yml"] | @base64d' \
    "$work/restore-expired-guard-active-routes-secret.json" \
    > "$work/restore-expired-guard-active-routes.json" || return 1
  restore_validate_public_barrier "$work/restore-expired-guard-active-routes.json" \
    || production_fail "expired recovery guard cannot verify the active public route barrier"
  if [[ $reassert_barrier == true ]]; then
    # A read-only reopen can happen before the expired guard is retried.
    cp "$work/restore-expired-guard-active-routes.json" \
      "$work/restore-barrier-routes.json" || return 1
    restore_apply_public_ingress_barrier \
      || production_fail "expired recovery guard could not reassert the public ingress barrier"
  fi
  restore_verify_installed_public_barrier
  if [[ $reassert_barrier != true ]]; then
    # Expired guards can outlive the release inputs used to render their barrier.
    cp "$work/restore-expired-guard-active-routes.json" \
      "$work/restore-barrier-routes.json" || return 1
  fi
  restore_guard_manifest || return 1
  kube get configmap "$name" -o json > "$work/restore-expired-guard-configmap.json" || return 1
  jq -e --arg holder "$backup_id" --arg name "$name" --arg ns "$namespace" \
    --slurpfile expected "$work/restore-guard.json" "$guard_spec_check"'
    .apiVersion == "batch/v1" and .kind == "Job"
    and .metadata.name == $name and .metadata.namespace == $ns and .metadata.deletionTimestamp == null
    and (.metadata.uid | type == "string" and length > 0)
    and (.metadata.resourceVersion | type == "string" and length > 0)
    and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and .metadata.labels["recipe-db/restore-holder"] == $holder
    and (.spec.parallelism // 1) == 1 and (.spec.completions // 1) == 1
    and .spec.backoffLimit == 0 and (.spec.suspend // false) == false
    and ((.status.active // 0) | type == "number" and . >= 0 and . <= 1 and . == floor)
    and .spec.template.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and .spec.template.metadata.labels["recipe-db/recovery-guard"] == $holder
    and (.spec.template.spec |
      matches_guard([$expected[0].items[] | select(.kind == "Job")][0].spec.template.spec))
  ' "$work/restore-expired-guard.json" > /dev/null \
    || production_fail "recovery shutdown guard identity or specification has drifted"
  jq -e --arg holder "$backup_id" --arg name "$name" --arg ns "$namespace" '
    .metadata.name == $name and .metadata.namespace == $ns and .metadata.deletionTimestamp == null
    and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and .metadata.labels["recipe-db/restore-holder"] == $holder
    and .data.ready == "true" and .data.expired == "true"
  ' "$work/restore-expired-guard-configmap.json" > /dev/null \
    || production_fail "recovery shutdown guard is not confirmed owned and expired"
  restore_expired_guard_uid=$(jq -er .metadata.uid "$work/restore-expired-guard.json") || return 1
  printf '{"items":[]}\n' > "$work/restore-validated-guard-resources.json"
  while IFS= read -r expected; do
    resource_kind=$(jq -er .kind <<< "$expected") || return 1
    resource_kind=${resource_kind,,}
    resource_name=$(jq -er .metadata.name <<< "$expected") || return 1
    resource_namespace=$(jq -er .metadata.namespace <<< "$expected") || return 1
    kube --namespace "$resource_namespace" get "$resource_kind" "$resource_name" \
      --ignore-not-found -o json > "$work/restore-expired-guard-resource.json" || return 1
    [[ -s $work/restore-expired-guard-resource.json ]] \
      || production_fail "expired recovery guard companion resource is missing"
    jq -e --arg holder "$backup_id" --arg name "$resource_name" \
      --arg ns "$resource_namespace" --argjson expected "$expected" '
      .apiVersion == $expected.apiVersion and .kind == $expected.kind
      and .metadata.name == $name and .metadata.namespace == $ns
      and .metadata.labels == $expected.metadata.labels
      and (.metadata.uid | type == "string" and length > 0)
      and (.metadata.resourceVersion | type == "string" and length > 0)
      and .metadata.deletionTimestamp == null
      and .metadata.labels["recipe-db/restore-holder"] == $holder
      and (if .kind == "ConfigMap" then
        .data.ready == "true" and .data.expired == "true"
      elif .kind == "Secret" then
        .type == $expected.type and (.data | keys == ["routes"])
        and (.data.routes | @base64d) == $expected.stringData.routes
      elif .kind == "ServiceAccount" then
        (.automountServiceAccountToken // null) ==
          ($expected.automountServiceAccountToken // null)
        and (.imagePullSecrets // []) == ($expected.imagePullSecrets // [])
      elif .kind == "Role" then
        .rules == $expected.rules
      elif .kind == "RoleBinding" then
        .roleRef == $expected.roleRef and .subjects == $expected.subjects
      else false end)
    ' "$work/restore-expired-guard-resource.json" > /dev/null \
      || production_fail "expired recovery guard companion resource $resource_kind/$resource_name in $resource_namespace has drifted"
    jq --slurpfile resource "$work/restore-expired-guard-resource.json" \
      '.items += [$resource[0]]' "$work/restore-validated-guard-resources.json" \
      > "$work/restore-validated-guard-resources.next" || return 1
    mv "$work/restore-validated-guard-resources.next" \
      "$work/restore-validated-guard-resources.json" || return 1
  done < <(jq -c '.items[] | select(.kind != "Job")' "$work/restore-guard.json")
  jq -e '.items | length > 0' "$work/restore-validated-guard-resources.json" > /dev/null \
    || production_fail "expired recovery guard has no validated companion resources"
  kube get deployments -o json > "$work/restore-expired-guard-deployments.json" || return 1
  jq -e 'all(.items[];
    .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and (.spec.replicas // 0) == 0 and (.status.replicas // 0) == 0)' \
    "$work/restore-expired-guard-deployments.json" > /dev/null \
    || production_fail "expired recovery guard cannot be removed before all workloads stop"
  kube get pods -o json > "$work/restore-expired-guard-pods.json" || return 1
  restore_workers_terminated "$work/restore-expired-guard-pods.json" "$restore_expired_guard_uid" \
    || production_fail "expired recovery guard cannot be removed before every other worker terminates"
  jq -e --slurpfile guard "$work/restore-expired-guard.json" "$guard_spec_check"'
    all(.items[] | select(any(.metadata.ownerReferences[]?; .uid == $guard[0].metadata.uid));
      .kind == "Pod" and .apiVersion == "v1"
      and (.spec | matches_guard($guard[0].spec.template.spec)))
  ' "$work/restore-expired-guard-pods.json" > /dev/null \
    || production_fail "expired recovery shutdown guard Pods have drifted"
  jq --slurpfile guard "$work/restore-expired-guard.json" '
    {items:([$guard[0]] + [.items[] |
      select(any(.metadata.ownerReferences[]?; .uid == $guard[0].metadata.uid))])}
  ' "$work/restore-expired-guard-pods.json" > "$work/restore-validated-guard.json"
}

restore_guard_remove_expired() {
  restore_guard_validate_expired || return 1
  [[ -n $restore_expired_guard_uid ]] || return 0
  local name="recovery-guard-$backup_id"
  restore_guard_name=$name
  restore_guard_started=true
  restore_guard_stop || production_fail "could not terminate the expired recovery shutdown guard"
}

restore_guard_check() {
  [[ ${restore_guard_started:-false} == true ]] || return 1
  kill -0 "$restore_guard_heartbeat_pid" 2> /dev/null || return 1
  kube get configmap "$restore_guard_name" -o json > "$work/restore-guard-status.json" || return 1
  jq -e '.data.ready == "true" and .data.expired == "false"' \
    "$work/restore-guard-status.json" > /dev/null || return 1
  kube get job "$restore_guard_name" -o json > "$work/restore-guard-job-status.json" || return 1
  jq -e '(.status.active // 0) == 1
    and all(.status.conditions[]?; .type != "Failed" and .type != "Complete")' \
    "$work/restore-guard-job-status.json" > /dev/null
}

restore_clear_migration_target() {
  local name pod
  copy_image=$(jq -r '.infrastructure.maintenance' "$work/config.json")
  : > "$work/restore-pvc-identities.jsonl"
  while IFS= read -r name; do
    [[ -n $name ]] || continue
    restore_volume_pod "$name" true \
      || production_fail "could not validate and mount every recovery destination before clearing storage"
  done < <(jq -r '.volumes | keys[] | select(. != "prometheus" and . != "grafana")' "$work/config.json")
  restore_assert_recovery_mounts
  restore_phase clearing-application-data
  while IFS= read -r name; do
    [[ -n $name ]] || continue
    pod="restore-volume-$name"
    kube exec "$pod" -- sh -ec \
      'test -d /data && test ! -L /data && find /data -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +' \
      || production_fail "could not clear the validated application data root for $name"
    kube exec "$pod" -- sh -ec \
      'test -d /data && test ! -L /data &&
       entries=$(find /data -mindepth 1 -maxdepth 1 -print -quit) || exit 1
       test -z "$entries"' \
      || production_fail "recovery destination $name is not empty after clearing"
  done < <(jq -r '.volumes | keys[] | select(. != "prometheus" and . != "grafana")' "$work/config.json")
  restore_remove_recovery_helpers
  restore_assert_empty_volumes
  : > "$work/restore-pvc-identities.jsonl"
}

restore_assert_recovery_mounts() {
  local name pod
  kube get pods -o json > "$work/restore-mounted-pods.json" \
    || production_fail "cannot verify recovery storage mounts"
  jq -e --arg holder "$lock_holder" --argjson volumes "$(jq -c '.volumes | del(.prometheus,.grafana) | keys' "$work/config.json")" '
    .items as $pods |
    all($volumes[];
      . as $claim |
      [$pods[] | select(any(.spec.volumes[]?;
        .persistentVolumeClaim.claimName == $claim))] as $mounted |
      ($mounted | length) == 1
      and $mounted[0].metadata.name == ("restore-volume-" + $claim)
      and $mounted[0].metadata.labels["recipe-db/restore-holder"] == $holder)
    and all($pods[]; . as $pod |
      all($pod.spec.volumes[]? | .persistentVolumeClaim.claimName // empty;
        . as $claim | ($volumes | index($claim)) == null
          or ($pod.metadata.name == ("restore-volume-" + $claim)
            and $pod.metadata.labels["recipe-db/restore-holder"] == $holder)))
  ' "$work/restore-mounted-pods.json" > /dev/null \
    || production_fail "recovery helpers are not the sole owners of every application storage mount"
  while IFS= read -r name; do
    restore_verify_volume_identity "$name" \
      || production_fail "recovery destination identity changed for $name"
  done < <(jq -r '.volumes | keys[] | select(. != "prometheus" and . != "grafana")' "$work/config.json")
}

restore_assert_empty_volumes() {
  local name pod
  : > "$work/restore-empty-pods.jsonl"
  while IFS= read -r name; do
    [[ -n $name ]] || continue
    restore_volume_pod "$name" false \
      || production_fail "cleared recovery destination $name is not empty"
    pod="restore-volume-$name"
    kube delete pod "$pod" --wait=true --timeout="${timeout}s" > /dev/null \
      || production_fail "could not unmount verified empty recovery destination $name"
    backup_wait_pod_gone "$pod" \
      || production_fail "empty recovery destination $name remains mounted"
  done < <(jq -r '.volumes | keys[] | select(. != "prometheus" and . != "grafana")' "$work/config.json")
}

restore_remove_recovery_helpers() {
  local pod
  kube get pods -l "recipe-db/restore-holder=$lock_holder" -o json \
    > "$work/restore-recovery-helpers.json" \
    || production_fail "cannot inspect recovery helper Pods before unmounting"
  while IFS= read -r pod; do
    [[ -n $pod ]] || continue
    kube delete pod "$pod" --wait=true --timeout="${timeout}s" > /dev/null \
      || production_fail "could not stop recovery storage helper $pod"
    backup_wait_pod_gone "$pod" \
      || production_fail "recovery storage helper $pod may still access storage"
  done < <(jq -r '.items[].metadata.name' "$work/restore-recovery-helpers.json")
}

restore_stop_migration_recovery() {
  local name pod
  [[ ${restore_mode:-standalone} == migration-recovery ]] || return 0
  if kube get deployments -o json > "$work/recovery-stop-deployments.json"; then
    while IFS= read -r name; do
      [[ -n $name ]] || continue
      kube scale "deployment/$name" --replicas=0 > /dev/null || return 1
    done < <(jq -r '.items[].metadata.name | select(. != "prometheus" and . != "grafana")' \
      "$work/recovery-stop-deployments.json")
  else
    return 1
  fi
  if kube get statefulsets -o json > "$work/recovery-stop-statefulsets.json"; then
    while IFS= read -r name; do
      [[ -n $name ]] || continue
      kube scale "statefulset/$name" --replicas=0 > /dev/null || return 1
    done < <(jq -r '.items[].metadata.name' "$work/recovery-stop-statefulsets.json")
  else
    return 1
  fi
  if kube get replicationcontrollers -o json > "$work/recovery-stop-replicationcontrollers.json"; then
    while IFS= read -r name; do
      [[ -n $name ]] || continue
      kube scale "replicationcontroller/$name" --replicas=0 > /dev/null || return 1
    done < <(jq -r '.items[].metadata.name' "$work/recovery-stop-replicationcontrollers.json")
  else
    return 1
  fi
  if kube get cronjobs -o json > "$work/recovery-stop-cronjobs.json"; then
    while IFS= read -r name; do
      [[ -n $name ]] || continue
      kube patch "cronjob/$name" --type=merge -p '{"spec":{"suspend":true}}' > /dev/null || return 1
    done < <(jq -r '.items[] | select(.spec.suspend != true) | .metadata.name' \
      "$work/recovery-stop-cronjobs.json")
  else
    return 1
  fi
  if kube get jobs -o json > "$work/recovery-stop-jobs.json"; then
    while IFS= read -r name; do
      [[ -n $name ]] || continue
      kube patch "job/$name" --type=merge -p '{"spec":{"suspend":true}}' > /dev/null || return 1
    done < <(jq -r --arg guard "recovery-guard-$backup_id" '.items[] |
      select(.metadata.name != $guard and .spec.suspend != true and
      ([.status.conditions[]? | select((.type == "Failed" or .type == "Complete")
        and .status == "True")] | length == 0)) | .metadata.name' \
      "$work/recovery-stop-jobs.json")
  else
    return 1
  fi
  if kube get jobs -o json > "$work/recovery-stop-jobs.json"; then
    while IFS= read -r name; do
      [[ -n $name ]] || continue
      kube get pods -l "job-name=$name" -o json > "$work/recovery-stop-job-pods.json" || return 1
      while IFS= read -r pod; do
        [[ -n $pod ]] || continue
        kube delete pod "$pod" --wait=true --timeout="${timeout}s" > /dev/null || return 1
        backup_wait_pod_gone "$pod" || return 1
      done < <(jq -r '.items[].metadata.name' "$work/recovery-stop-job-pods.json")
    done < <(jq -r --arg guard "recovery-guard-$backup_id" \
      '.items[] | select(.metadata.name != $guard) | .metadata.name' "$work/recovery-stop-jobs.json")
  else
    return 1
  fi
  if kube get pods -l "recipe-db/restore-holder=$lock_holder" -o json \
    > "$work/recovery-stop-helpers.json"; then
    while IFS= read -r pod; do
      [[ -n $pod ]] || continue
      kube delete pod "$pod" --wait=true --timeout="${timeout}s" > /dev/null || return 1
      backup_wait_pod_gone "$pod" || return 1
    done < <(jq -r '.items[].metadata.name' "$work/recovery-stop-helpers.json")
  else
    return 1
  fi
  local deadline=$((SECONDS + timeout))
  while :; do
    kube get pods -o json > "$work/recovery-stop-pods.json" || return 1
    if restore_workers_terminated "$work/recovery-stop-pods.json"; then return 0; fi
    ((SECONDS < deadline)) || return 1
    sleep 1
  done
}

restore_workers_terminated() {
  jq -e --arg holder "$backup_id" --arg ns "$namespace" \
    --arg guardUid "${2-${restore_guard_uid:-}}" "$production_monitoring_jq"'
    def stopped($spec; $statuses):
      ($spec | type) == "array" and ($statuses | type) == "array"
      and ($spec | length) == ($statuses | length)
      and ([$spec[].name] | unique | length) == ($spec | length)
      and all($spec[]; .name as $name |
        ($name | type == "string" and length > 0)
        and ([$statuses[] | select(.name == $name)] as $matches |
          ($matches | length) == 1
          and ($matches[0].state.terminated as $terminated |
            ($terminated | type) == "object"
            and ($terminated.exitCode | type == "number" and . >= 0 and . == floor)
            and ($terminated.finishedAt | type == "string"
              and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]+)?Z$")
              and . != "0001-01-01T00:00:00Z"
              and (sub("[.][0-9]+Z$"; "Z") as $finished |
                (try ($finished | fromdateiso8601 | todateiso8601) catch "") == $finished)))));
    all(.items[];
    monitoring
    or
    ($guardUid != "" and .metadata.namespace == $ns and .metadata.deletionTimestamp == null
      and (.metadata.uid | type == "string" and length > 0)
      and .metadata.labels["recipe-db/recovery-guard"] == $holder
      and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
      and (.spec.containers | type == "array" and length == 1 and .[0].name == "guard")
      and (.spec.initContainers // []) == [] and (.spec.ephemeralContainers // []) == []
      and all(.spec.volumes[]?; .persistentVolumeClaim == null)
      and any(.metadata.ownerReferences[]?;
        .apiVersion == "batch/v1" and .kind == "Job"
        and .name == ("recovery-guard-" + $holder) and .uid == $guardUid and .controller == true))
    or (.metadata.deletionTimestamp == null
      and (.status.phase == "Succeeded" or .status.phase == "Failed")
      and (.spec.containers | type == "array" and length > 0)
      and stopped(.spec.containers; (.status.containerStatuses // []))
      and stopped((.spec.initContainers // []); (.status.initContainerStatuses // []))
      and stopped((.spec.ephemeralContainers // []); (.status.ephemeralContainerStatuses // []))
      and all(.spec.volumes[]?; .persistentVolumeClaim == null)))' "$1" > /dev/null
}

restore_verify_volume_identity() {
  local name=$1
  if [[ ${command:-} == recovery-* ]]; then recovery_assert_identity; fi
  kube get pvc "$name" -o json > "$work/restore-pvc.json" || return 1
  jq -e --arg name "$name" --slurpfile expected "$work/restore-pvc-identities.jsonl" '
    .metadata.deletionTimestamp == null and .status.phase == "Bound"
    and (. as $actual | any($expected[]; .name == $name and .uid == $actual.metadata.uid
      and (.volumeName == null or .volumeName == $actual.spec.volumeName)))' \
    "$work/restore-pvc.json" > /dev/null
}

restore_import() {
  local entry name archive pod root_uid root_gid root_mode root_mode_octal
  while IFS= read -r entry; do
    name=$(jq -r .service <<< "$entry")
    archive=$(jq -r .archive <<< "$entry")
    pod="restore-volume-$name"
    restore_current_phase="import-$name"
    restore_phase "$restore_current_phase" || return 1
    restore_verify_volume_identity "$name" || return 1
    kube get pods -o json > "$work/restore-mounted-pods.json" || return 1
    jq -e --arg claim "$name" --arg pod "$pod" '
      [.items[] | select(any(.spec.volumes[]?; .persistentVolumeClaim.claimName == $claim))] |
      length == 1 and .[0].metadata.name == $pod
      and .[0].metadata.labels["app.kubernetes.io/name"] == "restore-volume"' \
      "$work/restore-mounted-pods.json" > /dev/null || return 1
    # Recheck immediately before extraction; only this helper owns the mount.
    kube exec "$pod" -- sh -ec \
      'entries=$(find /data -mindepth 1 -maxdepth 1 -print -quit) || exit 1; test -z "$entries"' \
      || return 1
    python3 "$root/.scripts/validate-backup-snapshot.py" --include-metadata \
      "$work/validated/$archive" > "$work/source-$name-metadata.json" || return 1
    root_uid=$(jq -r '[.directoryMetadata[] | select(.path == ".")][0].uid // empty' \
      "$work/source-$name-metadata.json") || return 1
    if [[ -n $root_uid ]]; then
      root_gid=$(jq -er '[.directoryMetadata[] | select(.path == ".")][0].gid' \
        "$work/source-$name-metadata.json") || return 1
      root_mode=$(jq -er '[.directoryMetadata[] | select(.path == ".")][0].mode' \
        "$work/source-$name-metadata.json") || return 1
      printf -v root_mode_octal '%o' "$root_mode"
    fi
    # Preserve numeric ownership and permission bits from the exact recorded release.
    kube exec -i "$pod" -- tar -xpkf - --numeric-owner -C /data < "$work/validated/$archive" || return 1
    if [[ -n $root_uid ]]; then
      kube exec "$pod" -- sh -ec 'chown "$1:$2" /data && chmod "$3" /data' \
        sh "$root_uid" "$root_gid" "$root_mode_octal" || return 1
    fi
    kube exec "$pod" -- sync || return 1
    kube exec "$pod" -- tar -C /data -cf - . > "$work/restored-$name.tar" || return 1
    python3 "$root/.scripts/validate-backup-snapshot.py" --include-metadata \
      "$work/restored-$name.tar" \
      > "$work/restored-$name-files.json" || return 1
    jq -e --slurpfile actual "$work/restored-$name-files.json" \
      '(.files | sort_by(.path)) == ($actual[0].files | sort_by(.path))' \
      <<< "$entry" > /dev/null || {
      printf 'production: restored volume verification failed: %s\n' "$name" >&2
      return 1
    }
    jq -e --slurpfile source "$work/source-$name-metadata.json" \
      '. as $actual
        | ($actual.directories | reduce .[] as $path ({}; .[$path] = true)) as $actual_directories
        | ($actual.directoryMetadata
          | reduce .[] as $item ({}; .[$item.path] = $item)) as $actual_directory_metadata
        | ($actual.fileMetadata == $source[0].fileMetadata)
        and (all($source[0].directories[]; $actual_directories[.] == true))
        and (all($source[0].directoryMetadata[] | select(.path != "."); . as $expected |
          $actual_directory_metadata[$expected.path] == $expected))
        and (if any($source[0].directoryMetadata[]; .path == ".")
          then ([$actual.directoryMetadata[] | select(.path == ".")]
            == [$source[0].directoryMetadata[] | select(.path == ".")])
          else true end)' \
      "$work/restored-$name-files.json" > /dev/null || {
      printf 'production: restored volume ownership or permissions differ: %s\n' "$name" >&2
      return 1
    }
  done < <(jq -c '.inventory[]' "$work/restore-manifest.json")
  while IFS= read -r name; do
    restore_verify_volume_identity "$name" || return 1
    kube delete pod "restore-volume-$name" --wait=true --timeout="${timeout}s" > /dev/null || return 1
    backup_wait_pod_gone "restore-volume-$name" || return 1
  done < <(jq -r '.volumes | keys[] | select(. != "prometheus" and . != "grafana")' "$work/config.json")
}

restore_prepare_workloads() {
  local saved=${1:-}
  yq -o=json -I=0 'select(.kind == "Deployment" and
    .metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics")' "$work/rendered.yml" | jq -s \
    '[.[] | .metadata.name as $name | {name:$name,replicas:(.spec.replicas // 1),
      release:.spec.template.metadata.annotations["recipe-db/release"],
      mode:([.spec.template.spec.containers[]? | select(.name == $name) |
        .env[]? | select(.name == "MODE") | .value][0] // "production")}]' \
    > "$work/restore-rendered-workloads.json" || return 1
  if [[ -n $saved ]]; then
    jq -e --slurpfile expected "$work/restore-rendered-workloads.json" --arg artifact "$artifact" '
      .priorWorkloads as $saved |
      ($saved | type == "array") and
      ([$saved[].name] | sort) == ([$expected[0][].name] | sort) and
      ([$saved[].name] | unique | length) == ($saved | length) and
      all($saved[]; .release == $artifact and
        (.replicas | type == "number" and . >= 0 and floor == .) and
        ((.mode // "production") | type == "string" and length > 0)) |
      if . then $saved else error("invalid saved workload inventory") end
    ' "$saved" > "$work/prior-workloads.json" || return 1
  else
    cp "$work/restore-rendered-workloads.json" "$work/prior-workloads.json" || return 1
  fi
}

restore_validate_replica_support() {
  local unsupported
  jq -e 'all(.[]; .replicas | type == "number" and . >= 0 and floor == .)' \
    "$work/prior-workloads.json" > /dev/null || {
    printf 'production: restore workload inventory has invalid replica counts; preserve storage and investigate\n' >&2
    return 1
  }
  unsupported=$(jq -r --slurpfile projects "$work/projects.jsonl" '
    .[] | . as $saved |
    select(.replicas == 0 and
      (any($projects[]; .name == $saved.name and .category == "frontend") | not)) |
    "deployment/\(.name)"' "$work/prior-workloads.json") || return 1
  if [[ -n $unsupported ]]; then
    printf 'production: restore stopped: zero-replica backend or infrastructure dependencies cannot be inferred safely; affected workloads:\n%s\n' \
      "$unsupported" >&2
    printf 'production: do not auto-start workloads or retry import; preserve storage and any existing barrier, Lease and recovery state, and investigate with an operator\n' >&2
    return 1
  fi
}

restore_validate_backup_roles() {
  jq -se 'any(.[]; .category == "api" or .category == "backend") and
    all(.[] | select(.category == "api" or .category == "backend");
    .backupRole as $role |
    ["authoritative-read-only","cleanup-participant","derived-stateless","excluded-external-cache"] |
    index($role) != null) and
    ([.[] | select((.category == "api" or .category == "backend") and
      .backupRole == "authoritative-read-only")] | length) == 1 and
    any(.[]; (.category == "api" or .category == "backend") and .backupRole == "cleanup-participant")' \
    "$work/projects.jsonl" > /dev/null || {
    printf 'production: restore release has missing or invalid backend backup roles\n' >&2
    return 1
  }
}

restore_build_stopped_manifest() {
  local participants
  restore_validate_backup_roles || return 1
  participants=$(jq -sr '[.[] | select(.backupRole == "authoritative-read-only" or
    .backupRole == "cleanup-participant") | .name] | join(",")' "$work/projects.jsonl") || return 1
  RESTORE_BACKENDS="$participants" yq '(select(.kind == "Deployment" and
    .metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics").spec.replicas) = 0 |
    (select(.kind == "Deployment" and
      (.metadata.name as $name | strenv(RESTORE_BACKENDS) | split(",") | contains([$name])) and
      .spec.template.spec.initContainers != null and
      (.spec.template.spec.initContainers | map(select(.name == "storage-version" or .name == "storage-version-gate")) | length > 0)).spec.template.spec.initContainers[] |
      select(.name == "storage-version" or .name == "storage-version-gate").env[] |
      select(.name == "MODE").value) = "backup" |
    (select(.kind == "Deployment" and
      (.metadata.name as $name | strenv(RESTORE_BACKENDS) | split(",") | contains([$name])) and
      (.spec.template.spec.containers | map(select(.name == "storage-version")) | length > 0)).spec.template.spec.containers[] |
      select(.name == "storage-version").env[] | select(.name == "MODE").value) = "backup" |
    (. as $deployment | select(.kind == "Deployment" and
      (.metadata.name as $name | strenv(RESTORE_BACKENDS) | split(",") | contains([$name]))) |
      .spec.template.spec.containers[] | select(.name == $deployment.metadata.name).env[] |
      select(.name == "MODE").value) = "backup" |
    (select(.kind == "Deployment" and .metadata.name == "graphql").spec.template.spec.containers[] |
      select(.name == "graphql").env[] | select(.name == "MODE").value) = "backup" |
    (select(.kind == "Deployment" and (.metadata.name == "browse" or .metadata.name == "mcp")).spec.template.spec.containers[].env[] |
      select(.name == "GRAPHQL_URL").value) = "http://traefik:3000/graphql"' \
    "$work/rendered.yml" > "$work/restore-stopped.yml"
}

restore_validate_stopped_manifest() {
  yq -o=json -I=0 'select(.kind == "Deployment")' "$work/restore-stopped.yml" \
    | jq -s '.' > "$work/restore-preflight-stopped.json" || return 1
  jq -en --slurpfile projects "$work/projects.jsonl" \
    --slurpfile deployments "$work/restore-preflight-stopped.json" '
    def mode: [.env[]? | select(.name == "MODE") | .value];
    def backupcontainer($name):
      [.spec.template.spec.containers[]? | select(.name == $name) | mode] == [["backup"]];
    ($deployments[0] | type == "array" and length > 0) and
    all($deployments[0][] | select(.metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics");
      (.spec.replicas // 1) == 0) and
    ([$deployments[0][] | select(.metadata.name == "graphql")] | length) == 1 and
    all($deployments[0][] | select(.metadata.name == "graphql"); backupcontainer("graphql")) and
    all($projects[] | select(.backupRole == "authoritative-read-only" or .backupRole == "cleanup-participant");
      .name as $name |
      [$deployments[0][] | select(.metadata.name == $name)] as $matches |
      ($matches | length) == 1 and ($matches[0] | backupcontainer($name)) and
      all(($matches[0].spec.template.spec.initContainers[]?,
        $matches[0].spec.template.spec.containers[]?) |
        select(.name == "storage-version" or .name == "storage-version-gate");
        mode == ["backup"]))
  ' > /dev/null || {
    printf 'production: stopped restore manifest lacks required backup modes; storage has not been cleared\n' >&2
    return 1
  }
}

restore_preflight_startup_inventory() {
  yq -o=json -I=0 'select(.kind == "Deployment" and
    .metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics")' "$work/rendered.yml" \
    | jq -s '.' > "$work/reset-startup-rendered.json" || return 1
  jq '{items:.}' "$work/reset-startup-rendered.json" > "$work/reset-startup-prospective.json" || return 1
  lifecycle_inventory "$work/reset-startup-prospective.json" "$work/reset-startup-rendered.json" \
    "$work/prior-workloads.json" "$artifact" || return 1
  jq -e --arg mode "$(cat "$work/startup-mode")" '
    any(.[]; .name == "nats" and .replicas > 0) and
    any(.[]; .name == "graphql" and .replicas > 0) and
    (if $mode == "legacy" then true
     elif $mode == "grouped" then
       any(.[]; .name == "nats" and .group == "foundation") and
       any(.[]; .name == "graphql" and .group == "gateway") and
       any(.[]; .name == "search" and .group == "projection") and
       any(.[]; .name == "browse" and .group == "gateway")
     else false end)' "$work/startup-inventory.json" > /dev/null || return 1
  jq -en --slurpfile projects "$work/projects.jsonl" \
    --slurpfile rendered "$work/reset-startup-rendered.json" '
    all($projects[] | select((.category == "api" or .category == "backend")
      and .name != "graphql"
      and .backupRole != "authoritative-read-only" and .backupRole != "cleanup-participant");
      .name as $name |
      [$rendered[0][] | select(.metadata.name == $name) |
        .spec.template.spec.containers[]? | select(.name == $name) |
        [.env[]? | select(.name == "MODE") | .value]] == [["production"]])
  ' > /dev/null || {
    printf 'production: rendered nonparticipant backend modes are not safely restorable\n' >&2
    return 1
  }
}

restore_load_startup_inventory() {
  restore_validate_backup_roles || return 1
  kube get deployments -o json > "$work/restore-startup-live.json" || return 1
  yq -o=json -I=0 'select(.kind == "Deployment")' "$work/rendered.yml" \
    | jq -s '.' > "$work/restore-startup-rendered.json" || return 1
  backup_validate_workload_images "$work/restore-startup-live.json" || return 1
  lifecycle_inventory "$work/restore-startup-live.json" "$work/restore-startup-rendered.json" \
    "$work/prior-workloads.json" "$artifact" || return 1
  jq -e --arg mode "$(cat "$work/startup-mode")" '
      any(.[]; .name == "nats" and .replicas > 0) and
      any(.[]; .name == "graphql" and .replicas > 0) and
      (if $mode == "legacy" then true
       elif $mode == "grouped" then
         any(.[]; .name == "nats" and .group == "foundation") and
         any(.[]; .name == "graphql" and .group == "gateway") and
         any(.[]; .name == "search" and .group == "projection") and
         any(.[]; .name == "browse" and .group == "gateway")
       else false end)
    ' "$work/startup-inventory.json" > /dev/null || {
    printf 'production: restore startup inventory does not match the immutable release and saved workloads\n' >&2
    return 1
  }
}

restore_validate_startup_inventory() {
  restore_load_startup_inventory || return 1
  yq -o=json -I=0 'select(.kind == "Deployment")' "$work/restore-stopped.yml" \
    | jq -s '.' > "$work/restore-startup-stopped.json" || return 1
  jq -e 'all(.items[] | select(.metadata.name != "prometheus" and .metadata.name != "grafana" and .metadata.name != "kube-state-metrics");
    (.spec.replicas // 1) == 0 and (.status.replicas // 0) == 0)
    and any(.items[]; .metadata.name == "graphql" and
      ([.spec.template.spec.containers[] | select(.name == "graphql") |
        .env[]? | select(.name == "MODE") | .value] == ["backup"]))' \
    "$work/restore-startup-live.json" > /dev/null || {
    printf 'production: restore workloads are not stopped behind the GraphQL backup barrier\n' >&2
    return 1
  }
  jq -en --slurpfile projects "$work/projects.jsonl" \
    --slurpfile expected "$work/restore-startup-stopped.json" \
    --slurpfile live "$work/restore-startup-live.json" '
    def mode: [.env[]? | select(.name == "MODE") | .value];
    def helpers: [(.spec.template.spec.initContainers[]?, .spec.template.spec.containers[]?) |
      select(.name == "storage-version" or .name == "storage-version-gate") |
      {name, mode:mode}] | sort_by(.name);
    all($projects[] | select(.backupRole == "authoritative-read-only" or .backupRole == "cleanup-participant");
      .name as $name |
      [$expected[0][] | select(.metadata.name == $name)] as $wanted |
      [$live[0].items[] | select(.metadata.name == $name)] as $actual |
      ($wanted | length) == 1 and ($actual | length) == 1 and
      ([$wanted[0].spec.template.spec.containers[] | select(.name == $name) | mode] == [["backup"]]) and
      ([$actual[0].spec.template.spec.containers[] | select(.name == $name) | mode] == [["backup"]]) and
      ($wanted[0] | helpers) == ($actual[0] | helpers) and
      all($wanted[0] | helpers[]; .mode == ["backup"]))
  ' > /dev/null || {
    printf 'production: restore backend or storage helper mode differs from the backup barrier\n' >&2
    return 1
  }
}

restore_set_frontend_saved_mode() {
  local name=$1 mode category
  category=$(jq -sr --arg name "$name" '
    map(select(.name == $name)) |
    if length == 0 then "infrastructure"
    elif length == 1 then .[0].category
    else error("duplicate project metadata") end' "$work/projects.jsonl") || return 1
  if [[ $category == frontend ]]; then
    mode=$(jq -er --arg name "$name" '.[] | select(.name == $name) | .mode // "production"' \
      "$work/prior-workloads.json") || return 1
    kube set env "deployment/$name" "MODE=$mode" "--containers=$name" > /dev/null || return 1
  fi
}

restore_scale_group() {
  local group=$1 name replicas entry
  jq -c --arg group "$group" '
    .[] | select(.group == $group and .name != "browse")' \
    "$work/startup-inventory.json" > "$work/restore-scale-group.jsonl" || return 1
  while IFS= read -r entry; do
    name=$(jq -r .name <<< "$entry")
    replicas=$(jq -r .replicas <<< "$entry")
    restore_set_frontend_saved_mode "$name" || return 1
    kube scale "deployment/$name" "--replicas=$replicas" > /dev/null || return 1
  done < "$work/restore-scale-group.jsonl"
}

restore_wait_group() {
  local group=$1 name
  jq -r --arg group "$group" '
    .[] | select(.group == $group and .replicas > 0 and .name != "browse") | .name' \
    "$work/startup-inventory.json" > "$work/restore-wait-group.txt" || return 1
  while IFS= read -r name; do
    kube rollout status "deployment/$name" --timeout="${timeout}s" || return 1
  done < "$work/restore-wait-group.txt"
}

restore_start() {
  local name replicas startup_mode
  local infrastructure=(typesense)
  if [[ $google_enabled == true ]]; then infrastructure+=(redis); fi
  infrastructure+=(browse-maintenance)
  restore_validate_startup_inventory || return 1
  startup_mode=$(cat "$work/startup-mode")
  replicas=$(jq -er '.[] | select(.name == "nats") | .replicas' "$work/prior-workloads.json") || return 1
  if [[ $startup_mode == grouped ]]; then
    restore_scale_group foundation || return 1
  else
    kube scale deployment/nats "--replicas=$replicas" > /dev/null || return 1
  fi
  kube rollout status deployment/nats --timeout="${timeout}s" || return 1
  if [[ ${restore_mode:-standalone} == migration-recovery || ${restore_mode:-standalone} == existing-reset ]]; then
    kube get job nats-init --ignore-not-found -o json > "$work/restore-existing-nats-init.json" || return 1
    if [[ -s $work/restore-existing-nats-init.json ]]; then
      jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
        and (.status.active // 0) == 0' "$work/restore-existing-nats-init.json" > /dev/null \
        || production_fail "recovery refuses an unowned or active NATS initialization Job"
      kube delete job nats-init --wait=true --timeout="${timeout}s" > /dev/null || return 1
      kube get pods -l job-name=nats-init -o json > "$work/restore-nats-init-pods.json" || return 1
      jq -e '.items | length == 0' "$work/restore-nats-init-pods.json" > /dev/null \
        || production_fail "previous NATS initialization workers have not terminated"
    fi
  fi
  kube apply -f "$work/restore-nats-init.yml" > /dev/null || return 1
  kube wait --for=condition=complete job/nats-init --timeout="${timeout}s" || return 1
  if [[ $startup_mode == grouped ]]; then
    restore_wait_group foundation || return 1
    restore_scale_group backend || return 1
    restore_wait_group backend || return 1
    restore_scale_group gateway || return 1
    restore_wait_group gateway || return 1
    backup_projection_route 4001 || return 1
    backup_refresh_projections || return 1
    return 0
  fi
  for name in "${infrastructure[@]}"; do
    replicas=$(jq -er --arg name "$name" '.[] | select(.name == $name) | .replicas' "$work/prior-workloads.json") || return 1
    kube scale "deployment/$name" "--replicas=$replicas" > /dev/null || return 1
    if ((replicas > 0)); then kube rollout status "deployment/$name" --timeout="${timeout}s" || return 1; fi
  done
  replicas=$(jq -er '.[] | select(.name == "graphql") | .replicas' "$work/prior-workloads.json") || return 1
  kube scale deployment/graphql "--replicas=$replicas" > /dev/null || return 1
  kube rollout status deployment/graphql --timeout="${timeout}s" || return 1
  backup_projection_route 4001 || return 1
  jq -r '.[] | select(.name != "graphql" and .name != "search" and .name != "browse"
    and .name != "nats" and .name != "typesense" and .name != "redis" and .name != "browse-maintenance"
    and .name != "prometheus" and .name != "grafana" and .name != "kube-state-metrics") | .name' \
    "$work/prior-workloads.json" > "$work/restore-legacy-workloads" || return 1
  while IFS= read -r name; do
    replicas=$(jq -er --arg name "$name" '.[] | select(.name == $name) | .replicas' "$work/prior-workloads.json") || return 1
    restore_set_frontend_saved_mode "$name" || return 1
    kube scale "deployment/$name" "--replicas=$replicas" > /dev/null || return 1
    if ((replicas > 0)); then kube rollout status "deployment/$name" --timeout="${timeout}s" || return 1; fi
  done < "$work/restore-legacy-workloads"
  backup_refresh_projections || return 1
}

restore_start_production_backends() {
  local name replicas
  kube get deployments -o json > "$work/restore-mode-deployments.json" || return 1
  jq -r --slurpfile projects "$work/projects.jsonl" '.items[] | .metadata.name as $name |
    select($name != "graphql" and any($projects[];
      .name == $name and (.category == "api" or .category == "backend")) and any(.spec.template.spec.containers[];
      .name == $name and any(.env[]?; .name == "MODE" and .value == "backup"))) | $name' \
    "$work/restore-mode-deployments.json" > "$work/restore-mode-workloads" || return 1
  while IFS= read -r name; do
    backup_set_backend_mode "$name" production "$work/restore-mode-deployments.json" || return 1
  done < "$work/restore-mode-workloads"
  while IFS= read -r name; do
    replicas=$(jq -er --arg name "$name" '.[] | select(.name == $name) | .replicas' \
      "$work/prior-workloads.json") || return 1
    ((replicas > 0)) || continue
    kube rollout status "deployment/$name" --timeout="${timeout}s" || return 1
  done < "$work/restore-mode-workloads"
}

restore_verifier_dependencies_start() {
  local name
  restore_validate_replica_support || return 1
  jq -c --slurpfile projects "$work/projects.jsonl" '
    [.[] | select(.replicas == 0) | .name as $name |
      select(any($projects[]; .name == $name and .category == "frontend")) | $name]
  ' "$work/prior-workloads.json" > "$work/restore-temporary-verifier-dependencies.json" || return 1
  jq -r '.[]' "$work/restore-temporary-verifier-dependencies.json" \
    > "$work/restore-temporary-verifier-dependencies" || return 1
  [[ -s $work/restore-temporary-verifier-dependencies ]] || return 0
  restore_verifier_dependencies_active=true
  while IFS= read -r name; do
    kube scale "deployment/$name" --replicas=1 > /dev/null || return 1
  done < "$work/restore-temporary-verifier-dependencies"
  while IFS= read -r name; do
    kube rollout status "deployment/$name" --timeout="${timeout}s" || return 1
  done < "$work/restore-temporary-verifier-dependencies"
}

restore_verifier_dependencies_verify() {
  local names
  names=$(jq -c --slurpfile temporary "$work/restore-temporary-verifier-dependencies.json" '
    [.[] | select(.name as $name | $temporary[0] | index($name) | not) | .name]' \
    "$work/prior-workloads.json") || return 1
  backup_verify_recovered_workloads "$names" maintenance || return 1
  names=$(jq -c . "$work/restore-temporary-verifier-dependencies.json") || return 1
  [[ $names != '[]' ]] || return 0
  kube get deployments -o json > "$work/restore-temporary-deployments.json" || return 1
  backup_validate_workload_images "$work/restore-temporary-deployments.json" "$names" || return 1
  jq -e --argjson names "$names" --slurpfile prior "$work/prior-workloads.json" '
    . as $live | all($names[]; . as $name |
      [$prior[0][] | select(.name == $name)] as $saved |
      [$live.items[] | select(.metadata.name == $name)] as $found |
      ($saved | length) == 1 and ($found | length) == 1 and
      $saved[0].replicas == 0 and
      ($found[0].spec.replicas // 1) == 1 and
      ($found[0].status.readyReplicas // 0) == 1 and
      $found[0].spec.template.metadata.annotations["recipe-db/release"] == $saved[0].release and
      ([$found[0].spec.template.spec.containers[] | select(.name == $name) |
        .env[]? | select(.name == "MODE") | .value] as $m |
        ($saved[0].mode // "production") as $mode |
        $m == [$mode] or ($name == "browse" and $mode == "production" and $m == [])))
  ' "$work/restore-temporary-deployments.json" > /dev/null
}

restore_verifier_dependencies_stop() {
  [[ ${restore_verifier_dependencies_active:-false} == true ]] || return 0
  backup_stop "$(jq -c . "$work/restore-temporary-verifier-dependencies.json")" || return 1
  restore_verifier_dependencies_active=false
}

restore_set_graphql_mode() {
  local mode=$1
  kube set env deployment/graphql "MODE=$mode" --containers=graphql > /dev/null || return 1
  kube rollout status deployment/graphql --timeout="${timeout}s" || return 1
  restore_verify_graphql_mode "$mode"
}

restore_verify_graphql_mode() {
  local mode=$1
  kube get deployments -o json > "$work/restore-graphql-mode.json" || return 1
  jq -e --arg mode "$mode" '
    any(.items[]; .metadata.name == "graphql"
      and (.status.readyReplicas // 0) == (.spec.replicas // 1)
      and any(.spec.template.spec.containers[];
        .name == "graphql" and any(.env[]?; .name == "MODE" and .value == $mode)))
  ' "$work/restore-graphql-mode.json" > /dev/null
}

restore_reblock_graphql_maintenance() {
  if restore_set_graphql_mode maintenance; then return 0; fi
  printf 'production: GraphQL maintenance rollout failed; applying the full backup barrier\n' >&2
  if backup_reblock_graphql; then return 0; fi
  kube scale deployment/graphql --replicas=0 > /dev/null \
    && backup_wait_pods_gone graphql
}

restore_stop_forwards() {
  local pid
  for pid in "${restore_forward_pid:-}" "${restore_browse_pid:-}"; do
    [[ -n $pid ]] || continue
    kill "$pid" 2> /dev/null || true
    wait "$pid" 2> /dev/null || true
  done
  restore_forward_pid=
  restore_browse_pid=
  restore_graphql_port=
  restore_browse_port=
}

restore_forward() {
  local resource=$1 port=$2 file=$3 pid forward_namespace=$namespace deadline=$((SECONDS + timeout)) forwarded_port
  [[ $resource != deployment/traefik ]] || forward_namespace=kube-system
  : > "$file" || return 1
  # Launch the executable, not the kube shell function, so the saved PID owns the tunnel.
  command kubectl --kubeconfig "$work/kubeconfig" --context "$context" --namespace "$forward_namespace" \
    --request-timeout="${timeout}s" port-forward --address=127.0.0.1 "$resource" ":$port" \
    > "$file" 2>&1 &
  pid=$!
  if [[ $resource == service/browse ]]; then restore_browse_pid=$pid; else restore_forward_pid=$pid; fi
  while ((SECONDS < deadline)); do
    if grep -q '^Forwarding from 127.0.0.1:' "$file"; then
      forwarded_port=$(sed -n 's/^Forwarding from 127.0.0.1:\([0-9]*\) -> .*/\1/p' "$file")
      [[ -n $forwarded_port ]] || return 1
      if [[ $resource == service/browse ]]; then
        restore_browse_port=$forwarded_port
      else
        restore_graphql_port=$forwarded_port
      fi
      printf '%s\n' "$forwarded_port"
      return 0
    fi
    kill -0 "$pid" 2> /dev/null || return 1
    sleep 1
  done
  return 1
}

restore_graphql() {
  local query=$1 variables=${2:-'{}'} status result=0 max_time=$timeout
  local read_retry_options=()
  # Only this fixed, read-only probe may tolerate ingress convergence after rollout.
  if [[ $query == 'query { maintenance }' ]]; then
    read_retry_options=(--retry 5 --retry-delay 2 --retry-max-time 30 --retry-connrefused)
    if ((max_time > 30)); then max_time=30; fi
  fi
  jq -n --arg query "$query" --argjson variables "$variables" \
    '{query:$query,variables:$variables}' > "$work/restore-request.json" || return 1
  : > "$work/restore-response.json" || return 1
  status=$(curl --silent --show-error --connect-timeout 5 --max-time "$max_time" \
    "${read_retry_options[@]}" \
    --header 'Content-Type: application/json' \
    --data-binary "@$work/restore-request.json" \
    --output "$work/restore-response.json" --write-out '%{http_code}' \
    "http://127.0.0.1:$restore_graphql_port/graphql" \
    2> "$work/restore-request-error") || result=$?
  if [[ $result == 0 && $status == 200 ]] \
    && jq -e '(.errors // [] | length) == 0 and (.data | type == "object")' \
      "$work/restore-response.json" > /dev/null; then
    return 0
  fi
  printf 'production: GraphQL probe failed (curl exit %s, HTTP %s); response:\n' \
    "$result" "${status:-unavailable}" >&2
  cat "$work/restore-response.json" "$work/restore-request-error" >&2
  return 1
}

restore_verify_reads() {
  local smoke_verifier_web_ingress=false https_configured
  smoke_verifier_timeout=${smoke_verifier_timeout:-$timeout}
  smoke_verifier_retain_success=true
  smoke_verifier_resources_file=${smoke_verifier_resources_file:-"$work/restore-readonly-verifier-resources"}
  if [[ -z ${smoke_verifier_run_id:-} ]]; then
    smoke_verifier_run_id=$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')
  fi
  [[ -f $smoke_verifier_resources_file ]] || : > "$smoke_verifier_resources_file" || return 1
  smoke_verifier_private_ingress=${restore_barrier:-false}
  if [[ $smoke_verifier_private_ingress == true ]]; then
    https_configured=$(jq -r '.https != null' "$work/config.json") || {
      printf 'production: cannot inspect HTTPS configuration for restore verification\n' >&2
      return 1
    }
    if [[ $https_configured == false ]]; then smoke_verifier_web_ingress=true; fi
  fi
  smoke_verifier_run "$work/pulled/release.json" read-only "${restore_fixture_manifest:-}"
}

restore_wait_reads() {
  local deadline=$((SECONDS + timeout)) result=failed rc
  restore_read_check_result=
  while :; do
    if restore_verify_reads; then
      result=passed
      break
    else
      rc=$?
    fi
    if ((rc == 2)); then
      result=unavailable
      printf 'production: release has no read-only verifier; application reads were not verified\n' >&2
      break
    fi
    if ((SECONDS >= deadline)); then
      printf 'production: restored data did not pass release read-only verification\n' >&2
      break
    fi
    sleep 2
  done
  restore_read_check_result=$result
  if [[ ${restore_mode:-standalone} != migration-recovery &&
    -f ${restore_state:-}/restore-state.json ]]; then
    restore_record_read_check "$result" || return 1
  fi
  [[ $result == passed ]]
}

restore_wait_public_routes() {
  local expected=${1:-$work/restore-final-routes.json}
  local deadline=$((SECONDS + timeout))
  restore_verify_configured_routes "$expected" \
    "$work/restore-public-routes-secret.json" "$work/restore-public-routes.json" || return 1
  while :; do
    if curl --silent --show-error --fail --connect-timeout 5 --max-time "$timeout" \
      "http://127.0.0.1:$restore_graphql_port/api/http/routers" > "$work/restore-observed-routers.json" \
      2> "$work/restore-request-error" \
      && restore_public_routers_match "$expected" \
        "$work/restore-observed-routers.json"; then return 0; fi
    ((SECONDS < deadline)) || return 1
    sleep 2
  done
}

restore_reload_public_routes() {
  local expected=$1
  restore_stop_forwards
  kube --namespace kube-system rollout restart deployment/traefik > /dev/null || return 1
  kube --namespace kube-system rollout status deployment/traefik --timeout="${timeout}s" > /dev/null || return 1
  if ! restore_forward deployment/traefik 3000 "$work/restore-reload-forward.log" \
    > "$work/restore-reload-port"; then
    restore_stop_forwards
    return 1
  fi
  restore_graphql_port=$(cat "$work/restore-reload-port")
  if ! restore_wait_public_routes "$expected"; then
    restore_stop_forwards
    return 1
  fi
}

restore_verify_configured_routes() {
  local expected=$1 secret=$2 actual=$3
  kube --namespace kube-system get secret recipe-db-routes -o json > "$secret" \
    || {
      printf 'production: cannot inspect the configured public route Secret\n' >&2
      return 1
    }
  jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and (.data["routes.yml"] | type == "string")' "$secret" > /dev/null \
    || {
      printf 'production: configured public route Secret is missing or malformed\n' >&2
      return 1
    }
  jq -er '.data["routes.yml"] | @base64d' "$secret" > "$actual" \
    || {
      printf 'production: configured public route Secret cannot be decoded\n' >&2
      return 1
    }
  if ! restore_routes_canonical "$expected" > "$expected.canonical"; then
    printf 'production: expected public routes are malformed\n' >&2
    return 1
  fi
  if ! restore_routes_canonical "$actual" > "$actual.canonical"; then
    printf 'production: configured public routes are malformed\n' >&2
    return 1
  fi
  cmp -s "$expected.canonical" "$actual.canonical" || {
    printf 'production: configured public routes differ from the expected restore barrier\n' >&2
    return 1
  }
}

restore_routes_canonical() {
  jq -S '
    if (.http.middlewares["graphql-ingress"].headers.customRequestHeaders
      | type == "object" and has("X-Internal-Ingress-Token")) then
      .http.middlewares["graphql-ingress"].headers.customRequestHeaders[
        "X-Internal-Ingress-Token"] = "<deployment-token>"
    else . end
  ' "$1"
}

restore_routes_sha256() {
  restore_routes_canonical "$1" | sha256sum | cut -d ' ' -f 1
}

# Traefik's CRD service aliases are route-scoped; verify their active targets
# against the ready Kubernetes endpoints for each rendered backend.
restore_public_routers_match() {
  local expected=$1 observed=$2 kubernetes_routes=${3:-$work/kubernetes-routes.yml}
  local expected_crd=$work/restore-expected-public-crd-routers.json
  local actual_crd=$work/restore-actual-public-crd-routers.json
  local observed_services=$work/restore-observed-http-services.json
  local backend_resources=$work/restore-observed-backends.json
  restore_kubernetes_routes_match "$kubernetes_routes" || return 1
  jq -S '[.http.routers | to_entries[] |
    (.value.entrypoints // ["web"]) as $entrypoints |
    select(any($entrypoints[]; . == "web" or . == "websecure")) |
    {name:(.key + "@file"),status:"enabled",rule:.value.rule,
      service:.value.service,entryPoints:($entrypoints | sort),
      priority:(.value.priority // (.value.rule | utf8bytelength)),
      middlewares:(["identity-strip@file"] +
        [(.value.middlewares // [])[] | if contains("@") then . else . + "@file" end])}] | sort_by(.name)' \
    "$expected" > "$work/restore-expected-public-routers.json" || return 1
  jq -S 'if type != "array" then error("router response is not an array") else
    [.[] | select((.name | endswith("@file")) and
      any(.entryPoints[]?; . == "web" or . == "websecure")) |
      {name,status,rule,service,entryPoints:(.entryPoints // [] | sort),
        priority,middlewares:(.middlewares // [])}] |
      sort_by(.name) end' \
    "$observed" > "$work/restore-actual-public-routers.json" || return 1
  cmp -s "$work/restore-expected-public-routers.json" \
    "$work/restore-actual-public-routers.json" || return 1
  if [[ -s $kubernetes_routes ]]; then
    yq -o=json -I=0 '.' "$kubernetes_routes" \
      | jq -s -S --arg ns "$namespace" '
        [
          .[] | select(.metadata.namespace == $ns and .kind == "IngressRoute") as $route
          | $route.spec as $spec
          | select(any($spec.entryPoints[]?; . == "web" or . == "websecure"))
          | if ($spec.routes | length) == 1
            and ($spec.routes[0].services | length) == 1 then
              $spec.routes[0] as $routeSpec
              | $routeSpec.services[0] as $backend
              | {
                  routeName:$route.metadata.name,
                  namePrefix:($ns + "-" + $route.metadata.name + "-"),
                  rule:$routeSpec.match,
                  priority:($routeSpec.priority // ($routeSpec.match | utf8bytelength)),
                  entryPoints:($spec.entryPoints | sort),
                  middlewares:(["identity-strip@file"] +
                    [($routeSpec.middlewares // [])[] |
                      if (.name | contains("@")) then .name else .name + "@file" end]),
                  backend:{name:$backend.name,port:$backend.port,scheme:($backend.scheme // "http")}
                }
            else error("expected one route and backend per Kubernetes IngressRoute") end
        ] | sort_by(.routeName)
      ' > "$expected_crd" || return 1
  else
    printf '[]\n' > "$expected_crd" || return 1
  fi
  jq -S '[.[] | select((.name | endswith("@kubernetescrd")) and
    ((.entryPoints // []) | length == 0 or
      any(.[]; . == "web" or . == "websecure"))) |
    {name,status,rule,service,entryPoints:(.entryPoints // [] | sort),
      priority,middlewares:(.middlewares // [])}] | sort_by(.name)' \
    "$observed" > "$actual_crd" || return 1
  curl --silent --show-error --fail --connect-timeout 5 --max-time "$timeout" \
    "http://127.0.0.1:$restore_graphql_port/api/http/services" \
    > "$observed_services" 2> "$work/restore-service-request-error" || return 1
  kube --namespace "$namespace" get services,endpointslices.discovery.k8s.io -o json \
    > "$backend_resources" || return 1
  jq -e --slurpfile expected "$expected_crd" --slurpfile actual "$actual_crd" '
    ($expected[0]) as $expectedRoutes |
    ($actual[0]) as $actualRoutes |
    ($expectedRoutes | length) == ($actualRoutes | length)
    and (($expectedRoutes | map(.namePrefix) | unique | length) == ($expectedRoutes | length))
    and all($expectedRoutes[]; . as $wanted |
      [$actualRoutes[] | select(. as $route |
        ($route.name | startswith($wanted.namePrefix)) and
        ([$expectedRoutes[] | .namePrefix |
          select(length > ($wanted.namePrefix | length)) | . as $prefix |
          select($route.name | startswith($prefix))] | length == 0))] as $matches |
      ($matches | length) == 1
      and $matches[0].status == "enabled"
      and $matches[0].rule == $wanted.rule
      and $matches[0].priority == $wanted.priority
      and $matches[0].entryPoints == $wanted.entryPoints
      and $matches[0].middlewares == $wanted.middlewares
      and $matches[0].service == ($matches[0].name | sub("@kubernetescrd$"; ""))
      and ($matches[0].service | startswith($wanted.namePrefix)))
  ' "$actual_crd" > /dev/null || return 1
  jq -e --slurpfile expected "$expected_crd" --slurpfile actual "$actual_crd" \
    --slurpfile services "$observed_services" --slurpfile resources "$backend_resources" '
    def target_url($scheme; $address; $port):
      $scheme + "://" +
      (if ($address | contains(":")) then "[" + $address + "]" else $address end)
      + ":" + ($port | tostring);
    def expected_targets($backend):
      [$resources[0].items[] |
        select(.kind == "Service" and .metadata.name == $backend.name)] as $serviceResources |
      if ($serviceResources | length) != 1 then error("backend Service is missing or ambiguous")
      else
        [$serviceResources[0].spec.ports[]? | select(.port == $backend.port)] as $servicePorts |
        if ($servicePorts | length) != 1 then error("backend Service port is missing or ambiguous")
        else
          $servicePorts[0] as $servicePort |
          [$resources[0].items[] |
            select(.kind == "EndpointSlice"
              and .metadata.labels["kubernetes.io/service-name"] == $backend.name)] as $slices |
          [
            $slices[] as $slice |
            $slice.ports[]? |
            select(
              if ($servicePort.name // "") != "" then .name == $servicePort.name
              elif ($servicePort.targetPort | type) == "string" then
                .name == $servicePort.targetPort
              else .port == ($servicePort.targetPort // $servicePort.port) end
            ) as $endpointPort |
            $slice.endpoints[]? | select(.conditions.ready != false) |
            .addresses[]? as $address |
            target_url($backend.scheme; $address; $endpointPort.port)
          ] | sort
        end
      end;
    ($expected[0]) as $expectedRoutes |
    ($actual[0]) as $actualRoutes |
    ($services[0]) as $activeServices |
    ($resources[0]) as $backendResources |
    ($activeServices | type == "array") and
    ($backendResources | type == "object" and (.items | type == "array"))
    and all($expectedRoutes[]; . as $wanted |
      [$actualRoutes[] | select(. as $route |
        ($route.name | startswith($wanted.namePrefix)) and
        ([$expectedRoutes[] | .namePrefix |
          select(length > ($wanted.namePrefix | length)) | . as $prefix |
          select($route.name | startswith($prefix))] | length == 0))] as $routers |
      if ($routers | length) != 1 then false else
        [$activeServices[] |
          select(.name == ($routers[0].service + "@kubernetescrd"))] as $matches |
        if ($matches | length) != 1 then false else
          $matches[0].provider == "kubernetescrd"
          and $matches[0].status == "enabled"
          and $matches[0].type == "loadbalancer"
          and (($matches[0].loadBalancer.servers // []) | map(.url) | sort)
            == expected_targets($wanted.backend)
        end
      end)
  ' "$actual_crd" > /dev/null
}

restore_expose_readonly_routes() {
  kube --namespace kube-system patch service recipe-db-internal --type=strategic \
    -p '{"spec":{"ports":[{"port":80,"targetPort":8000}]}}' > /dev/null || return 1
  restore_routes_apply "$work/restore-final-routes.json" || return 1
  restore_reload_public_routes "$work/restore-final-routes.json" || return 1
  restore_state_update '.publicRoutesMayBeOpen=true' || return 1
  restore_open_public_ingress
}

restore_load_saved_operation() {
  local state=$1 current lease_uid
  recovery_private_state "$state"
  restore_state=$state
  restore_cluster_state=true
  jq -e --arg target "$target" --arg cluster "$cluster" --arg context "$context" \
    --arg ns "$namespace" --arg configSha256 "$(sha256sum "$work/config.json" | cut -d ' ' -f 1)" \
    --arg backupConfigSha256 "$(production_backup_config_sha256 "$work/config.json")" '
    .version == 1 and .target == $target and .cluster == $cluster
    and .context == $context and .namespace == $ns
    and (.configSha256 == $configSha256
      or .backupConfigSha256 == $backupConfigSha256)
    and (.backupId | type == "string" and test("^backup-[0-9]{14}-[0-9]+$"))
    and (.holder | type == "string" and length > 0)
    and (.artifact | type == "string" and
      test("^ghcr[.]io/dhhyi/recipe-db-releases@sha256:[0-9a-f]{64}$"))
    and (.revision | type == "string" and test("^[0-9a-f]{40}$"))
    and ((.restoreMode == "standalone" or .restoreMode == "existing-reset")
      and ((.leaseUid // .reset.leaseUid) | type == "string" and length > 0))
  ' "$restore_state/restore-state.json" > /dev/null \
    || production_fail "saved restore state or target does not match; preserve its state and Lease and inspect it before any action"
  jq -e '(.probeRecipeId // null) == null' "$restore_state/restore-state.json" > /dev/null \
    || production_fail "retained write-probe identity requires operator investigation; preserve the state and Lease"
  kube get configmap recipe-db-restore -o json > "$work/restore-saved-configmap.json" \
    || production_fail "cannot inspect durable restore state; preserve the state and Lease"
  jq -e --arg ns "$namespace" '.metadata.namespace == $ns
    and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and (.data["restore-state.json"] | type == "string")' \
    "$work/restore-saved-configmap.json" > /dev/null \
    || production_fail "durable restore state is missing or not application-owned; preserve the state and Lease"
  jq -er '.data["restore-state.json"] | fromjson' \
    "$work/restore-saved-configmap.json" \
    > "$work/restore-saved-cluster-state.json" \
    || production_fail "durable restore state is malformed; preserve the state and Lease"
  jq -e --slurpfile cluster "$work/restore-saved-cluster-state.json" '. == $cluster[0]' \
    "$restore_state/restore-state.json" > /dev/null \
    || production_fail "local and durable restore state differ; inspect status and Lease before any action"
  backup_id=$(jq -er .backupId "$restore_state/restore-state.json")
  lock_holder=$(jq -er .holder "$restore_state/restore-state.json")
  cluster_operation_lock_holder=$lock_holder
  artifact=$(jq -er .artifact "$restore_state/restore-state.json")
  restore_mode=$(jq -er .restoreMode "$restore_state/restore-state.json")
  lease_uid=$(jq -er '.leaseUid // .reset.leaseUid' "$restore_state/restore-state.json")
  connect
  current=$(cluster_operation_lock_status) || production_fail "cannot inspect the retained restore Lease"
  jq -e --arg holder "$lock_holder" --arg uid "$lease_uid" --arg artifact "$artifact" '
    .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and .metadata.uid == $uid and .spec.holderIdentity == $holder
    and .metadata.annotations["recipe-db/operation"] == "restore"
    and .metadata.annotations["recipe-db/release"] == $artifact
    and .metadata.annotations["recipe-db/phase"] != "acquired"
  ' <<< "$current" > /dev/null \
    || production_fail "saved restore does not own the exact recorded Lease; inspect status and do not reopen"
  recovery_identity || production_fail "cannot verify the saved restore target identity"
  production_restore_identity_matches "$restore_state/restore-state.json" \
    "$work/reset-identity.json" "$work/config.json" \
    || production_fail "restore target PVC/PV or cluster identity changed; preserve access barriers and investigate"
  jq -e '(.migrationRecovery.probeRecipeId // null) == null' \
    "$restore_state/restore-state.json" > /dev/null \
    || production_fail "retained write-probe identity requires operator investigation; preserve the state and Lease"
}

restore_prepare_saved_release() {
  local saved_revision
  saved_revision=$(jq -er .revision "$restore_state/restore-state.json")
  pull_release "$artifact"
  [[ $revision == "$saved_revision" ]] \
    || production_fail "saved restore release revision differs from its immutable artifact"
  production_secrets
  kube get secret recipe-db-runtime -o json > "$work/restore-runtime-secret.json" \
    || production_fail "cannot inspect the retained runtime Secret for saved restore operations"
  jq -e --arg ns "$namespace" '.metadata.namespace == $ns
    and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"' \
    "$work/restore-runtime-secret.json" > /dev/null \
    || production_fail "retained runtime Secret is not owned by this application namespace"
  jq -er '.data["graphql-ingress-secret"] | @base64d |
    select(test("^[A-Za-z0-9_-]{43}$"))' "$work/restore-runtime-secret.json" \
    > "$work/graphql-ingress-secret" \
    || production_fail "retained GraphQL ingress credential is invalid; preserve the barrier and investigate"
  jq -er '.data["typesense-api-key"] | @base64d |
    select(test("^[0-9a-f]{64}$"))' "$work/restore-runtime-secret.json" \
    > "$work/typesense-api-key" \
    || production_fail "retained Typesense credential is invalid; preserve the barrier and investigate"
  if jq -e '.data | has("grafana-admin-password")' "$work/restore-runtime-secret.json" > /dev/null; then
    production_read_grafana_password "$work/restore-runtime-secret.json"
  fi
  render
  application_project_metadata_to_jsonl "$release_root" "$work/projects.jsonl"
  if jq -e 'has("priorWorkloads")' "$restore_state/restore-state.json" > /dev/null; then
    restore_prepare_workloads "$restore_state/restore-state.json" \
      || production_fail "saved restore workloads differ from the immutable release"
  else
    restore_prepare_workloads || production_fail "cannot reconstruct legacy restore workloads"
  fi
  restore_validate_replica_support \
    || production_fail "saved restore workload configuration requires operator investigation"
  restore_load_startup_inventory \
    || production_fail "saved restore workload inventory differs from the immutable release"
  jq -sc '[.[] | select(.category == "api" or .category == "backend" or .category == "frontend") |
    .name | select(. != "graphql")]' "$work/projects.jsonl" \
    > "$work/maintenance-workloads.json"
  routes
  cp "$work/routes.yml" "$work/restore-final-routes.json"
  image_port=$(jq -er 'select(.name == "images") | .devcontainer.ports[0]' "$work/projects.jsonl")
  restore_build_public_barrier_routes "$work/routes.yml" \
    "$work/restore-barrier-routes.json" "$image_port" \
    || production_fail "could not rebuild the saved restore access barrier"
  restore_validate_public_barrier "$work/restore-barrier-routes.json" \
    || production_fail "rebuilt restore public routes are not a complete barrier"
  annotate_credentials
}

restore_assert_saved_public_routes() {
  local expected_routes_sha256
  wait_ingress_service_convergence true \
    || production_fail "public ingress is not a safe LoadBalancer before approved reopening"
  restore_verify_configured_routes "$work/restore-final-routes.json" \
    "$work/restore-saved-routes-secret.json" "$work/restore-saved-routes.json" \
    || production_fail "configured public routes differ from the saved restore release"
  expected_routes_sha256=$(restore_routes_sha256 "$work/restore-final-routes.json")
  jq -e --arg hash "$expected_routes_sha256" '.routesSha256 == $hash' \
    "$restore_state/restore-state.json" > /dev/null \
    || production_fail "saved public routes differ from the verified restore operation"
  curl --silent --show-error --fail --connect-timeout 5 --max-time "$timeout" \
    "http://127.0.0.1:$restore_graphql_port/api/http/routers" \
    > "$work/restore-observed-routers.json" 2> "$work/restore-request-error" \
    || production_fail "cannot observe public routes through the configured ingress"
  restore_public_routers_match "$work/restore-final-routes.json" \
    "$work/restore-observed-routers.json" \
    || production_fail "active public routers do not match the saved restore routes"
}

restore_status() {
  local state=$1 graphql_mode=unknown maintenance_query=null route_config=null routers=null
  local lease=null observed_deployments target_matches=false current ingress_type=unknown
  local routes_match_saved=false active_routes_match=null routes_expected=false
  local barrier_routes_validated=false routes_verified=false route_sha256
  recovery_private_state "$state"
  [[ -f $state/restore-state.json ]] \
    || production_fail "restore status requires the retained restore-state.json"
  restore_state=$state
  restore_cluster_state=true
  jq -e '.version == 1 and (.holder | type == "string" and length > 0)' \
    "$state/restore-state.json" > /dev/null \
    || production_fail "saved restore state is malformed; preserve it and inspect the target"
  connect
  current=$(cluster_operation_lock_status) \
    || production_fail "could not inspect the current restore Lease"
  if [[ -n $current ]]; then lease=$current; fi
  if (
    status_artifact=$(jq -er '.artifact | select(test("^ghcr[.]io/dhhyi/recipe-db-releases@sha256:[0-9a-f]{64}$"))' \
      "$state/restore-state.json") || exit 1
    saved_revision=$(jq -er '.revision | select(test("^[0-9a-f]{40}$"))' \
      "$state/restore-state.json") || exit 1
    pull_release "$status_artifact" || exit 1
    [[ $revision == "$saved_revision" ]] || exit 1
    render || exit 1
    : > "$work/graphql-ingress-secret" || exit 1
    routes || exit 1
  ) > /dev/null 2>&1; then
    routes_expected=true
  else
    printf 'production: saved public routes could not be reconstructed; route status is unknown and reopening is blocked\n' >&2
  fi
  if kube get deployments -o json > "$work/restore-status-deployments.json" 2> /dev/null; then
    observed_deployments=$work/restore-status-deployments.json
    graphql_mode=$(jq -r '[.items[] | select(.metadata.name == "graphql") |
      .spec.template.spec.containers[] | select(.name == "graphql") |
      .env[]? | select(.name == "MODE") | .value][0] // "unknown"' "$observed_deployments")
  else
    observed_deployments=/dev/null
  fi
  if kube --namespace kube-system get service traefik -o json \
    > "$work/restore-status-ingress-service.json" 2> /dev/null; then
    ingress_type=$(jq -r '.spec.type // "unknown"' "$work/restore-status-ingress-service.json")
  fi
  kube --namespace kube-system get secret recipe-db-routes --ignore-not-found -o json \
    > "$work/restore-status-routes-secret.json" 2> /dev/null || true
  if jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and (.data["routes.yml"] | type == "string")' \
    "$work/restore-status-routes-secret.json" > /dev/null 2>&1; then
    jq -er '.data["routes.yml"] | @base64d' "$work/restore-status-routes-secret.json" \
      > "$work/restore-status-routes.json"
    route_sha256=$(restore_routes_sha256 "$work/restore-status-routes.json")
    if jq -e --arg hash "$route_sha256" '.routesSha256 == $hash' \
      "$state/restore-state.json" > /dev/null; then
      routes_match_saved=true
    fi
    route_config=$(jq -c '[.http.routers | to_entries[] |
      select(any(.value.entrypoints[]?; . == "web" or . == "websecure")) | .key]' \
      "$work/restore-status-routes.json")
    if restore_validate_public_barrier "$work/restore-status-routes.json"; then
      barrier_routes_validated=true
    fi
  fi
  if restore_forward deployment/traefik 3000 "$work/restore-status-forward.log" \
    > "$work/restore-status-port" 2> /dev/null; then
    restore_graphql_port=$(cat "$work/restore-status-port")
    if curl --silent --show-error --fail --connect-timeout 5 --max-time "$timeout" \
      "http://127.0.0.1:$restore_graphql_port/api/http/routers" \
      > "$work/restore-status-observed-routers.json" 2> /dev/null; then
      routers=$(jq -c '[.[] | select((.name | endswith("@file")) or
        (.name | endswith("@kubernetescrd"))) |
        {name,status,rule,service,entryPoints,priority,middlewares}]' "$work/restore-status-observed-routers.json")
      if [[ $routes_expected == true && -f $work/restore-status-routes.json ]] \
        && restore_public_routers_match "$work/restore-status-routes.json" \
          "$work/restore-status-observed-routers.json" "$work/kubernetes-routes.yml"; then
        active_routes_match=true
      fi
    fi
    if restore_graphql 'query { maintenance }'; then
      maintenance_query=$(jq -c '.data.maintenance' "$work/restore-response.json")
    fi
  fi
  if [[ $routes_expected == true && ($routes_match_saved == true ||
    $barrier_routes_validated == true && $active_routes_match == true) ]]; then
    routes_verified=true
  fi
  if [[ $graphql_mode == maintenance && $maintenance_query == true ]]; then target_matches=true; fi
  kube get configmap recipe-db-restore --ignore-not-found -o json \
    > "$work/restore-status-configmap.json" 2> /dev/null || true
  printf 'null\n' > "$work/restore-status-configmap-state.json" || return 1
  if jq -e '.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
    and (.data["restore-state.json"] | type == "string")' \
    "$work/restore-status-configmap.json" > /dev/null 2>&1; then
    jq -er '.data["restore-state.json"] | fromjson' \
      "$work/restore-status-configmap.json" \
      > "$work/restore-status-configmap-state.json" || return 1
  fi
  jq -n --slurpfile state "$state/restore-state.json" \
    --argjson lease "${lease:-null}" --slurpfile configmap "$work/restore-status-configmap-state.json" \
    --arg graphqlMode "$graphql_mode" --argjson maintenanceQuery "$maintenance_query" \
    --arg ingressType "$ingress_type" \
    --argjson routes "$route_config" --argjson routers "$routers" \
    --argjson maintenanceVerified "$target_matches" \
    --argjson routesExpected "$routes_expected" \
    --argjson routesMatchSaved "$routes_match_saved" \
    --argjson barrierRoutesValidated "$barrier_routes_validated" \
    --argjson routesVerified "$routes_verified" \
    --argjson activeRoutesMatch "$active_routes_match" '
    ($state[0]) as $saved |
    ($lease // null) as $currentLease |
    ($configmap[0] // null) as $configmapState |
    ($currentLease != null
      and $currentLease.metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
      and $currentLease.spec.holderIdentity == $saved.holder
      and $currentLease.metadata.uid == ($saved.leaseUid // $saved.reset.leaseUid)
      and $currentLease.metadata.annotations["recipe-db/operation"] == "restore"
      and $currentLease.metadata.annotations["recipe-db/release"] == $saved.artifact) as $leaseOwnedByRestore |
    {
      savedProgress:{backupId:$saved.backupId,status:$saved.status,phase:$saved.phase,
        import:($saved.import // null),readChecks:($saved.readChecks // null),
        publicRoutesMayBeOpen:($saved.publicRoutesMayBeOpen // null),
        writesMayHaveOpened:($saved | if has("writesMayHaveOpened")
          then .writesMayHaveOpened else null end)},
      lease:{present:($currentLease != null),
        holder:($currentLease.spec.holderIdentity // null),
        phase:($currentLease.metadata.annotations["recipe-db/phase"] // null),
        ownedByRestore:$leaseOwnedByRestore},
      observed:{graphql:{mode:(if $graphqlMode == "unknown" then null else $graphqlMode end),
          maintenanceQuery:$maintenanceQuery,maintenanceVerified:$maintenanceVerified},
        publicIngress:{serviceType:(if $ingressType == "unknown" then null else $ingressType end),
          closed:($ingressType == "ClusterIP"),open:($ingressType == "LoadBalancer")},
        publicRoutes:{configured:$routes,active:$routers,
          routeConfigurationAvailable:$routesExpected,
          barrierConfigured:($routes != null and ($routes | index("restore-public-barrier") != null)),
          barrierValidated:$barrierRoutesValidated,
          configuredRoutesMatchSaved:$routesMatchSaved,
          activeRoutesMatchConfiguration:$activeRoutesMatch,
          normalRoutesObserved:($routesMatchSaved and $activeRoutesMatch == true
            and $routes != null and ($routes | index("restore-public-barrier") == null)
            and $routers != null
            and any($routers[];
              (.name | endswith("@kubernetescrd"))
              and .status == "enabled"
              and any(.entryPoints[]?; . == "web" or . == "websecure")))}},
      writesMayHaveOpened:(($saved.writesMayHaveOpened // false)
        or ($configmapState.writesMayHaveOpened // false)
        or $graphqlMode != "maintenance" or $maintenanceQuery != true
        or ($ingressType != "ClusterIP" and $ingressType != "LoadBalancer")
        or ($routesVerified | not) or ($activeRoutesMatch != true)
        or $configmapState != $saved),
      savedStateMatchesCluster:($configmapState != null and $configmapState == $saved),
      nextAction:(if ($saved.writesMayHaveOpened // false)
        or ($configmapState.writesMayHaveOpened // false)
        or $graphqlMode != "maintenance" or $maintenanceQuery != true
        or ($ingressType != "ClusterIP" and $ingressType != "LoadBalancer")
        or ($routesVerified | not) or ($activeRoutesMatch != true)
        or $configmapState == null or $configmapState != $saved
        then "Inspect this status and recent application writes; explicitly close access or reconcile the transition. Do not retry restore or assume no writes occurred."
        elif $saved.status == "awaiting-signoff" and $maintenanceVerified
          and $saved.phase == "pending-signoff" and $leaseOwnedByRestore
          and $currentLease.metadata.annotations["recipe-db/phase"] == "awaiting-signoff"
          then "Operator may approve reopening separately with restore-reopen."
        elif $saved.import.status == "complete" and $saved.readChecks.status == "failed"
          and $graphqlMode == "maintenance"
          then "Investigate the read failure; request restore-recheck or use the separately approved recovery-plan/reset path."
        else "Inspect saved progress, actual access mode/routes, and Lease; choose the next action explicitly." end),
      savedClusterState:($configmapState | if . == null then null else
        {status:.status,phase:.phase,updatedAt:.updatedAt} end)
    }'
}

restore_recheck() {
  local state=$1 confirmation=$2
  recovery_private_state "$state"
  connect
  recovery_command_acquire
  restore_load_saved_operation "$state"
  [[ $confirmation == "RECHECK-RESTORE-$backup_id" ]] \
    || production_fail "read-only recheck requires RECHECK-RESTORE-<backup-id> confirmation"
  jq -e '.status == "recovery-required" and .phase == "verifying-reads"
    and .import.status == "complete"
    and (.readChecks.status == "failed" or .readChecks.status == "unavailable")
    and (.writesMayHaveOpened // false) == false' \
    "$restore_state/restore-state.json" > /dev/null \
    || production_fail "read-only recheck requires a confirmed complete import with failed or unavailable reads and no recorded reopen attempt"
  jq -e '.metadata.annotations["recipe-db/phase"] == "recovery-required"' \
    <<< "$(cluster_operation_lock_status)" > /dev/null \
    || production_fail "read-only recheck requires the exact recovery-required Lease phase"
  restore_prepare_saved_release
  restore_apply_public_ingress_barrier \
    || production_fail "public recovery ingress could not be closed before recheck"
  restore_verify_installed_public_barrier
  restore_stop_forwards
  restore_verify_graphql_mode maintenance \
    || production_fail "GraphQL is not ready in maintenance mode; preserve the barrier and investigate"
  backup_verify_recovered_workloads "$(jq -c '[.[].name]' "$work/prior-workloads.json")" maintenance \
    || production_fail "restored workloads are not ready for a read-only recheck"
  locked=true
  retain_lock=true
  restore_started=true
  restore_application_installed=true
  restore_barrier=true
  restore_current_phase=verifying-reads
  restore_verifier_dependencies_start \
    || production_fail "temporary verifier dependencies could not be started; restore remains blocked"
  restore_verifier_dependencies_verify \
    || production_fail "temporary verifier dependencies or restored workloads are not ready"
  restore_forward deployment/traefik 3000 "$work/restore-forward.log" > "$work/restore-port"
  restore_graphql_port=$(cat "$work/restore-port")
  restore_mode=$(jq -er .restoreMode "$restore_state/restore-state.json")
  restore_current_phase=verifying-reads
  restore_wait_reads || production_fail "read-only recheck failed; restore remains blocked and requires operator investigation"
  restore_verifier_dependencies_stop \
    || production_fail "temporary verifier dependencies could not be stopped after recheck"
  backup_verify_recovered_workloads "$(jq -c '[.[].name]' "$work/prior-workloads.json")" maintenance \
    || production_fail "saved workload counts could not be verified after recheck"
  restore_mark_pending_signoff \
    || production_fail "passed read-only recheck could not be durably recorded"
  restore_expose_readonly_routes \
    || production_fail "read-only routes could not be exposed; restore remains pending sign-off"
  if ! restore_graphql 'query { maintenance }' \
    || ! jq -e '.data.maintenance == true' "$work/restore-response.json" > /dev/null; then
    production_fail "GraphQL maintenance could not be reverified after read-only recheck"
  fi
  restore_started=false
  printf 'production: read-only recheck passed; restore awaits operator sign-off; Lease holder %s retained\n' "$lock_holder"
}

restore_reopen() {
  local state=$1 confirmation=$2 exposure_at
  recovery_private_state "$state"
  connect
  recovery_command_acquire
  restore_load_saved_operation "$state"
  jq -e '.status == "awaiting-signoff" and .phase == "pending-signoff"
    and .import.status == "complete"
    and .readChecks.status == "passed"
    and (.writesMayHaveOpened // false) == false' \
    "$restore_state/restore-state.json" > /dev/null \
    || production_fail "reopening requires a pending restore with completed import and passed read-only checks; inspect restore-status"
  [[ $confirmation == "OPEN-RESTORE-$backup_id-$lock_holder" ]] \
    || production_fail "reopening requires OPEN-RESTORE-<backup-id>-<holder> confirmation"
  restore_guard_assert_absent \
    || production_fail "reopening requires the recovery shutdown guard to be terminated and removed"
  jq -e '.metadata.annotations["recipe-db/phase"] == "awaiting-signoff"' \
    <<< "$(cluster_operation_lock_status)" > /dev/null \
    || production_fail "reopening requires the exact pending-sign-off Lease phase"
  restore_prepare_saved_release
  restore_barrier=true
  restore_verify_graphql_mode maintenance \
    || production_fail "reopening requires GraphQL already observed in maintenance mode"
  restore_forward deployment/traefik 3000 "$work/restore-forward.log" > "$work/restore-port"
  restore_graphql_port=$(cat "$work/restore-port")
  restore_assert_saved_public_routes \
    || production_fail "active public routers do not match the saved restore routes"
  if ! restore_graphql 'query { maintenance }' \
    || ! jq -e '.data.maintenance == true' "$work/restore-response.json" > /dev/null; then
    production_fail "GraphQL is not observed in maintenance mode before reopening"
  fi
  kube get deployments -o json > "$work/restore-reopen-deployments.json" \
    || production_fail "cannot inspect restored workloads before reopening"
  lifecycle_inventory "$work/restore-reopen-deployments.json" "$work/restore-startup-rendered.json" \
    "$work/prior-workloads.json" "$artifact" \
    || production_fail "restore workload membership or startup groups changed before reopening"
  backup_verify_recovered_workloads "$(jq -c '[.[].name]' "$work/prior-workloads.json")" maintenance \
    "$work/restore-reopen-deployments.json" \
    || production_fail "restored workloads changed or are not ready in read-only maintenance"
  locked=true
  retain_lock=true
  restore_started=true
  restore_application_installed=true
  restore_barrier=true
  restore_current_phase=reopening
  exposure_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  restore_state_update --arg at "$exposure_at" '
    .status="reopening" | .phase="reopening"
    | .writesMayHaveOpened=true | .reopeningStartedAt=$at
  ' || production_fail "possible write exposure could not be durably recorded; refusing to change GraphQL mode"
  cluster_operation_lock_update reopening \
    || production_fail "reopening Lease phase could not be recorded; refusing to change GraphQL mode"
  restore_set_graphql_mode production \
    || production_fail "GraphQL reopening failed; access will be reblocked and ownership retained"
  if ! restore_graphql 'query { maintenance }' \
    || ! jq -e '.data.maintenance == false' "$work/restore-response.json" > /dev/null; then
    production_fail "GraphQL production mode could not be observed after reopening"
  fi
  restore_assert_saved_public_routes \
    || production_fail "active public routers changed during reopening; inspect status and retain ownership"
  restore_state_update --arg at "$exposure_at" '
    .status="succeeded" | .phase="operator-reopened"
    | .operatorApprovedAt=$at | .accessOpenedAt=$at
  ' || production_fail "reopening succeeded but completion could not be durably recorded; inspect status and retain the Lease"
  cluster_operation_lock_update operator-reopened \
    || production_fail "reopening succeeded but Lease closeout could not be recorded; inspect status and retain ownership"
  cluster_operation_lock_release "$lock_holder" \
    || production_fail "reopening succeeded but the exact Lease could not be released; inspect status and reconcile explicitly"
  locked=false
  retain_lock=false
  restore_started=false
  printf 'production: GraphQL writes may now be open by explicit operator approval; restore state retained at %s/restore-state.json\n' "$state"
  printf 'Read checks do not prove write propagation. Perform any desired write checks separately under operator direction.\n'
}

restore_run() {
  local manifest=$1 archive=$2 expected=$3 state=$4 confirmation=$5
  local mode=${6:-standalone} recovery_candidate=${7:-} cutover_snapshot=${8:-}
  local max_staging_bytes=${9:-8589934592}
  local parent key name image_port artifact source_artifact source_revision current source_flag=
  local cutover_revision='' source_validation_dir="$work/source-validated"
  local routes_sha256
  local recovery_state_phase='' recovery_attempt='' recovery_attempts=''
  local recovery_inventory_release='' approved_inventory_release=''
  restore_mode=$mode
  backup_id=$expected
  restore_validate_staging_limit "$max_staging_bytes" \
    || production_fail "restore staging limit must match a configured backup limit between 256 MiB and 100 GiB"
  max_staging_bytes=$((10#$max_staging_bytes))
  restore_migration_candidate=$recovery_candidate
  [[ $expected =~ ^backup-[0-9]{14}-[0-9]+$ ]] \
    || production_fail "restore requires an exact backup identity"
  for name in "$manifest" "$archive"; do
    [[ $name == /* && -f $name && ! -L $name && $(realpath -e "$name") == "$name" ]] \
      || production_fail "restore inputs must be absolute regular files without symlink traversal"
  done
  case "$mode" in
    existing-reset)
      [[ $confirmation == "RESTORE-$expected" ]] || production_fail "restore requires RESTORE-<backup-id>"
      recovery_private_state "$state"
      [[ -f $state/restore-state.json ]] || production_fail "restore requires reset state"
      jq -e '(.probeRecipeId // null) == null
        and (.migrationRecovery.probeRecipeId // null) == null' \
        "$state/restore-state.json" > /dev/null \
        || production_fail "retained write-probe identity requires operator investigation; preserve the state and Lease, and use the existing isolated reset/abandon recovery path"
      ;;
    standalone)
      [[ $confirmation == "RESTORE-$expected" ]] \
        || production_fail "restore requires the exact expected backup identity and RESTORE-<backup-id> confirmation"
      [[ $state == /* && ! -e $state && ! -L $state ]] \
        || production_fail "restore state must be a new absolute directory"
      ;;
    cutover)
      [[ $target == local ]] \
        || production_fail "cutover preparation is available only on an isolated local target"
      RECIPE_DB_BACKUP_MAX_SNAPSHOT_BYTES=$((max_staging_bytes / 2))
      export RECIPE_DB_BACKUP_MAX_SNAPSHOT_BYTES
      [[ $confirmation == "CUTOVER-RESTORE-$expected" ]] \
        || production_fail "cutover restore requires CUTOVER-RESTORE-<backup-id>"
      [[ $state == /* && ! -e $state && ! -L $state ]] \
        || production_fail "cutover restore state must be a new absolute directory"
      [[ $cutover_snapshot == /* && ! -e $cutover_snapshot && ! -L $cutover_snapshot ]] \
        || production_fail "cutover snapshot must be a new absolute directory"
      [[ $recovery_candidate =~ ^ghcr[.]io/dhhyi/recipe-db-releases@sha256:[0-9a-f]{64}$ ]] \
        || production_fail "cutover release must be an immutable recipe-db release artifact"
      ;;
    migration-recovery)
      [[ $state == /* && -d $state && ! -L $state && $(realpath -e "$state") == "$state" &&
      -f $state/backup-state.json && ! -L $state/backup-state.json ]] \
        || production_fail "migration recovery requires the original absolute release state directory"
      candidate_revision=$(jq -er --arg candidate "$recovery_candidate" '
        .candidate.revision | select(type == "string" and test("^[0-9a-f]{40}$"))
      ' "$state/backup-state.json") \
        || production_fail "migration recovery has no exact candidate revision"
      recovery_state_phase=$(jq -er .phase "$state/backup-state.json")
      recovery_attempt=$(release_migration_recovery_next_attempt "$state/backup-state.json") \
        || production_fail "migration recovery attempt history is invalid"
      recovery_attempts=$(jq -c '.migrationRecovery.attempts // []' "$state/backup-state.json")
      [[ $confirmation == "CLEAR-AND-RESTORE-$expected-$candidate_revision-ATTEMPT-$recovery_attempt" ]] \
        || production_fail "migration recovery requires fresh CLEAR-AND-RESTORE-<backup-id>-<candidate-revision>-ATTEMPT-<number> confirmation"
      jq -e --arg id "$expected" --arg candidate "$recovery_candidate" '
        .backupVerification.backupId == $id
        and (.backupVerification.status == "verified-upload"
          or .backupVerification.status == "verified-unchanged")
        and .candidate.artifact == $candidate
        and (.status == "recovery-required"
          or (.status == "recovered" and .phase == "migration-recovered"))
        and (.phase == "migration-failed" or .phase == "migration-uncertain"
          or (.phase | startswith("migration-recovery-")) or .phase == "migration-recovered")
        and (.migrationExecution.status == "failed" or .migrationExecution.status == "uncertain")
        and .migrationResult == null and .postCheckDisposition == null
        and ((.phase == "migration-recovery-failed"
          and .migrationRecovery.status == "failed" and (.migrationRecovery.safeToRetry | type) == "boolean")
          or ((.phase | startswith("migration-recovery-"))
            and .phase != "migration-recovery-failed"
            and (.migrationRecovery.status == "approved"
              or .migrationRecovery.status == "in-progress"))
          or .phase == "migration-failed" or .phase == "migration-uncertain"
          or (.phase == "migration-recovered" and .migrationRecovery.status == "verified"))
      ' "$state/backup-state.json" > /dev/null \
        || production_fail "migration recovery requires the same failed step-6 operation before reopening"
      jq -e '(.probeRecipeId // null) == null
        and (.migrationRecovery.probeRecipeId // null) == null' \
        "$state/backup-state.json" > /dev/null \
        || production_fail "retained write-probe identity requires operator investigation; preserve the release state and Lease, and use the existing migration-recovery procedure"
      [[ -f $state/manifest.json && ! -L $state/manifest.json &&
        $(stat -c %u "$state/manifest.json") == "$EUID" &&
        $((8#$(stat -c %a "$state/manifest.json") & 077)) == 0 ]] \
        || production_fail "migration recovery requires the retained private pre-migration snapshot manifest"
      ;;
    *) production_fail "unsupported restore mode" ;;
  esac
  parent=$(dirname "$state")
  [[ -d $parent && $(realpath -e "$parent") == "$parent" ]] \
    || production_fail "restore state parent must exist without symlink traversal"
  if [[ $mode == standalone || $mode == cutover ]]; then
    [[ $(basename "$state") =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$ ]] \
      || production_fail "restore state directory name must be a safe token"
  fi
  case "$state/" in
    "$root/.secrets/"* | /var/lib/rancher/*) production_fail "restore state cannot be inside credentials or runtime storage" ;;
  esac
  if [[ $target == pi ]]; then
    case "$state/" in "$storage_data_root/"*) production_fail "restore state cannot be inside production data storage" ;; esac
  fi
  source_artifact=$(jq -er '.source.artifact |
    select(test("^ghcr[.]io/dhhyi/recipe-db-releases@sha256:[0-9a-f]{64}$"))' "$manifest") \
    || production_fail "backup package has no valid immutable previous release"
  if [[ $mode == migration-recovery ]]; then
    [[ $source_artifact == "$(jq -er .source.artifact "$state/backup-state.json")" ]] \
      || production_fail "recovery backup does not match the retained previous release"
  fi
  if [[ $mode == migration-recovery ]]; then
    artifact=$recovery_candidate
    render
    application_project_metadata_to_jsonl "$release_root" "$work/recovery-candidate-projects.jsonl" \
      || production_fail "cannot inspect candidate project inventory"
    yq -o=json -I=0 'select(.kind == "Deployment")' "$work/rendered.yml" \
      | jq -s '.' > "$work/recovery-candidate-deployments.json" \
      || production_fail "cannot render candidate workload inventory"
    if [[ $recovery_state_phase == migration-failed || $recovery_state_phase == migration-uncertain ]]; then
      restore_expected_graphql
    fi
  fi
  pull_release "$source_artifact"
  source_revision=$revision
  application_project_metadata_to_jsonl "$release_root" "$work/source-projects.jsonl"
  if [[ $mode == cutover ]]; then
    python3 "$root/.scripts/validate-backup-package.py" "$manifest" "$archive" \
      "$source_validation_dir" "$work/source-projects.jsonl" "$expected" "$max_staging_bytes" \
      > "$work/source-restore-manifest.json"
    jq -e --arg revision "$source_revision" '.source.revision == $revision' \
      "$work/source-restore-manifest.json" > /dev/null \
      || production_fail "backup source revision differs from the immutable release artifact"
    [[ $source_artifact != "$recovery_candidate" ]] \
      || production_fail "cutover release must differ from the original backup release"
    pull_release "$recovery_candidate"
    cutover_revision=$revision
    application_project_metadata_to_jsonl "$release_root" "$work/projects.jsonl"
    python3 "$root/.scripts/validate-backup-package.py" "$manifest" "$archive" \
      "$work/validated" "$work/projects.jsonl" "$expected" "$max_staging_bytes" \
      > "$work/restore-manifest.json"
    jq -e --slurpfile source "$work/source-restore-manifest.json" '
      . == $source[0]
    ' "$work/restore-manifest.json" > /dev/null \
      || production_fail "cutover validation changed the original backup identity or content"
    artifact=$recovery_candidate
  else
    application_project_metadata_to_jsonl "$release_root" "$work/projects.jsonl"
    python3 "$root/.scripts/validate-backup-package.py" "$manifest" "$archive" \
      "$work/validated" "$work/projects.jsonl" "$expected" "$max_staging_bytes" \
      > "$work/restore-manifest.json"
    artifact=$(jq -er .source.artifact "$work/restore-manifest.json")
    jq -e --arg revision "$source_revision" '.source.revision == $revision' \
      "$work/restore-manifest.json" > /dev/null \
      || production_fail "backup source revision differs from the immutable release artifact"
  fi
  if [[ $mode == migration-recovery ]]; then
    jq -e --arg id "$expected" --arg target "$target" --arg cluster "$cluster" \
      --arg context "$context" --arg namespace "$namespace" --arg artifact "$artifact" \
      --arg revision "$source_revision" --slurpfile state "$state/backup-state.json" \
      --slurpfile original "$state/manifest.json" '
      .backupId == $id
      and .source.target == $target and .source.cluster == $cluster
      and .source.context == $context and .source.namespace == $namespace
      and .source.artifact == $artifact and .source.revision == $revision
      and .source == $state[0].source
      and . == $original[0]
    ' "$work/restore-manifest.json" > /dev/null \
      || production_fail "complete backup does not match the retained coordinated pre-migration snapshot and previous release"
  fi
  production_secrets
  if [[ $mode == migration-recovery ]]; then
    restore_validate_migration_secrets
  fi
  render
  restore_validate_backup_roles \
    || production_fail "restore release has invalid backend backup classification"
  if [[ $mode == migration-recovery &&
    $recovery_state_phase != migration-failed && $recovery_state_phase != migration-uncertain ]]; then
    restore_expected_graphql
  fi
  if [[ $mode == migration-recovery ]]; then
    restore_prepare_workloads "$state/backup-state.json" \
      || production_fail "saved previous-release workloads differ from the immutable release"
    backup_validate_saved_frontend_modes \
      || production_fail "saved frontend modes cannot be safely established; preserve recovery state and investigate before clearing storage"
  elif [[ $mode == existing-reset ]] && jq -e 'has("priorWorkloads")' "$state/restore-state.json" > /dev/null; then
    restore_prepare_workloads "$state/restore-state.json" \
      || production_fail "saved restore workloads differ from the immutable release"
  else
    restore_prepare_workloads || production_fail "cannot construct restore workload inventory"
  fi
  restore_validate_replica_support \
    || production_fail "restore cannot safely start the saved workload configuration"
  jq -e --argjson googleEnabled "$google_enabled" '
    any(.[]; .name == "graphql") and any(.[]; .name == "search")
    and any(.[]; .name == "browse") and any(.[]; .name == "nats")
    and any(.[]; .name == "typesense")
    and (if $googleEnabled then
      any(.[]; .name == "redis") and any(.[]; .name == "oauth2-proxy")
      else true end)' \
    "$work/prior-workloads.json" > /dev/null || production_fail "release lacks required restore workloads"
  jq -sc '[.[] | select(.category == "api" or .category == "backend" or .category == "frontend") |
    .name | select(. != "graphql")]' "$work/projects.jsonl" > "$work/maintenance-workloads.json"
  if [[ $mode == standalone || $mode == cutover ]]; then
    # shellcheck disable=SC2015
    restore_build_stopped_manifest && restore_validate_stopped_manifest \
      || production_fail "restore stopped manifest cannot be validated before ownership or import"
    restore_preflight_startup_inventory \
      || production_fail "restore startup inventory or modes cannot be validated before ownership or import"
  fi
  if [[ $mode == existing-reset ]]; then
    connect
    backup_id=$expected
    restore_state=$state
    recovery_assert_identity
    recovery_assert_lease
    recovery_command_acquire
    [[ $(jq -er .artifact "$state/restore-state.json") == "$artifact" ]] \
      || production_fail "reset handoff release differs from validated backup release"
    locked=true
    retain_lock=true
    ensure_namespace
  elif [[ $mode == standalone || $mode == cutover ]]; then
    connect
    lock_holder="restore-$expected-$$"
    cluster_operation_lock_acquire "$lock_holder" restore "$artifact"
    locked=true
    restore_operation_lease_uid=$(cluster_operation_lock_status | jq -er .metadata.uid)
  else
    snapshot=$state
    backup_load_state "$snapshot"
    [[ $backup_id == "$expected" ]] || production_fail "recovery backup identity changed"
    lock_holder=$backup_id
    cluster_operation_lock_holder=$lock_holder
    current=$(cluster_operation_lock_status) || production_fail "cannot inspect release Lease before recovery"
    jq -e --arg holder "$lock_holder" --arg release "$artifact" \
      --arg expectedPhase "$recovery_state_phase" \
      --slurpfile state "$state/backup-state.json" '
      .spec.holderIdentity == $holder
      and .metadata.labels["app.kubernetes.io/part-of"] == "recipe-db"
      and .metadata.annotations["recipe-db/operation"] == "backup"
      and .metadata.annotations["recipe-db/release"] == $release
      and (.metadata.annotations["recipe-db/phase"] == $expectedPhase
        or ($state[0].migrationRecovery.leaseTransition.to == $expectedPhase
          and .metadata.annotations["recipe-db/phase"] == $state[0].migrationRecovery.leaseTransition.from))
    ' <<< "$current" > /dev/null \
      || production_fail "recovery Lease does not match the failed migration operation"
    restore_operation_lease_uid=$(jq -er '.metadata.uid | select(type == "string" and length > 0)' \
      <<< "$current") || production_fail "recovery Lease has no stable UID"
    locked=true
    retain_lock=true
  fi
  guard_helm_config
  if [[ $mode == existing-reset ]]; then
    copy_image=$(jq -r '.infrastructure.maintenance' "$work/config.json")
    restore_guard_remove_expired
    recovery_started=true
    recovery_stop_workers || production_fail "reset handoff workloads are not stopped"
    recovery_assert_identity
    production_ephemeral_secrets
  elif [[ $mode == standalone || $mode == cutover ]]; then
    restore_fresh_target
    production_ephemeral_secrets
  else
    release_assert_pre_reopen_recovery
    cp "$state/backup-state.json" "$work/recovery-original-state.json" \
      || production_fail "cannot retain recovery phase evidence"
    release_migration_validate_live_inventory "$work/recovery-original-state.json" \
      "$work/recovery-candidate-deployments.json" "$work/recovery-candidate-projects.jsonl" \
      || production_fail "live recovery workload inventory cannot be validated before storage clearing"
    approved_inventory_release=$recovery_inventory_release
    restore_guard_remove_expired
    restore_migration_target
  fi
  routes
  cp "$work/routes.yml" "$work/restore-final-routes.json"
  routes_sha256=$(restore_routes_sha256 "$work/restore-final-routes.json")
  image_port=$(jq -er 'select(.name == "images") | .devcontainer.ports[0]' "$work/projects.jsonl")
  restore_build_public_barrier_routes "$work/routes.yml" \
    "$work/restore-barrier-routes.json" "$image_port" \
    || production_fail "could not build the recovery public barrier"
  restore_validate_public_barrier "$work/restore-barrier-routes.json" \
    || production_fail "recovery public routes are not fully blocked"
  cp "$work/restore-barrier-routes.json" "$work/routes.yml"
  annotate_credentials
  if [[ $mode == existing-reset ]]; then
    restore_state=$state
  elif [[ $mode == standalone || $mode == cutover ]]; then
    mkdir -m 700 "$state"
    restore_state=$state
    jq -n --arg backupId "$expected" --arg holder "$lock_holder" --arg target "$target" \
      --arg cluster "$cluster" --arg context "$context" --arg ns "$namespace" --arg artifact "$artifact" \
      --arg revision "$revision" --arg configSha256 "$(sha256sum "$work/config.json" | cut -d ' ' -f 1)" \
      --arg backupConfigSha256 "$(production_backup_config_sha256 "$work/config.json")" \
      --arg leaseUid "$restore_operation_lease_uid" --arg routesSha256 "$routes_sha256" \
      --slurpfile workloads "$work/prior-workloads.json" \
      '{version:1,backupId:$backupId,holder:$holder,target:$target,cluster:$cluster,context:$context,
        namespace:$ns,artifact:$artifact,revision:$revision,configSha256:$configSha256,
        backupConfigSha256:$backupConfigSha256,
        priorWorkloads:$workloads[0],
        restoreMode:"standalone",leaseUid:$leaseUid,routesSha256:$routesSha256,
        writesMayHaveOpened:false,
        publicRoutesMayBeOpen:false,
        status:"in-progress",phase:"prepared",recovery:"Keep ingress isolated and workers stopped; never merge or overwrite a partial import. Investigate then select a new empty target."}
        + (if $cutover then {cutover:{sourceRelease:$sourceArtifact,sourceRevision:$sourceRevision}} else {} end)' \
      --arg sourceArtifact "$source_artifact" --arg sourceRevision "$source_revision" \
      --argjson cutover "$([[ $mode == cutover ]] && echo true || echo false)" \
      > "$state/restore-state.json"
  fi
  if [[ $mode == existing-reset ]]; then
    restore_state_update --arg routesSha256 "$routes_sha256" \
      --arg backupConfigSha256 "$(production_backup_config_sha256 "$work/config.json")" \
      --argjson workloads "$(cat "$work/prior-workloads.json")" \
      '. as $previous |
        .restoreMode="existing-reset" | .leaseUid=.reset.leaseUid | .routesSha256=$routesSha256
        | .backupConfigSha256=$backupConfigSha256
        | .priorWorkloads=$workloads
        | .reset.exposureHistory=((.reset.exposureHistory // []) + [{
            backupId:$previous.backupId,status:$previous.status,phase:$previous.phase,
            writesMayHaveOpened:($previous.writesMayHaveOpened // false),
            publicRoutesMayBeOpen:($previous.publicRoutesMayBeOpen // false)}])
        | .writesMayHaveOpened=false | .publicRoutesMayBeOpen=false
        | del(.reopeningStartedAt)'
  fi
  retain_lock=true
  if [[ $mode == standalone || $mode == existing-reset || $mode == cutover ]]; then
    restore_started=true
    restore_phase preparing-target
    if [[ $mode == standalone || $mode == cutover ]]; then ensure_namespace; fi
    restore_cluster_state=true
  else
    release_recovery_state_write recovery-required migration-recovery-preflight \
      "$(jq -cn --arg backupId "$expected" --arg artifact "$artifact" \
        --arg revision "$source_revision" --arg candidate "$recovery_candidate" \
        --arg inventoryRelease "$approved_inventory_release" \
        --arg approvedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg confirmation "$confirmation" \
        --argjson attempt "$recovery_attempt" --argjson attempts "$recovery_attempts" \
        --arg manifest "$manifest" --arg archive "$archive" '
        {migrationRecovery:{status:"approved",phase:"preflight",
          backupId:$backupId,previousRelease:$artifact,previousRevision:$revision,
          abortedCandidate:$candidate,confirmation:$confirmation,approvedAt:$approvedAt,
          inventoryRelease:$inventoryRelease,
          attemptNumber:$attempt,attempts:($attempts + [{number:$attempt,approvedAt:$approvedAt,
            confirmation:$confirmation}]),manifest:$manifest,archive:$archive}}')" \
      || production_fail "could not persist approved migration-recovery identity"
    restore_started=true
  fi
  restore_barrier=true
  restore_apply_public_ingress_barrier \
    || production_fail "restore public barrier did not become active; isolate ingress immediately"
  restore_verify_installed_public_barrier
  restore_current_phase=installing-barrier
  if [[ $mode != migration-recovery ]]; then restore_phase "$restore_current_phase"; fi
  # Hold public traffic before even inspecting a data mount. If an emptiness/storage
  # check fails, the Traefik Service remains private without any application writer.
  yq 'select(.metadata.namespace == "kube-system") |
    if .kind == "HelmChartConfig" and .metadata.name == "traefik" then
      (.spec.valuesContent) |=
        (from_yaml | .service.spec.type = "ClusterIP" |
          del(.service.spec.allocateLoadBalancerNodePorts) | to_yaml)
    elif .kind == "Service" and .metadata.name == "recipe-db-internal" then
      (.spec.ports[] | select(.name == "web").targetPort) = 3000
    else . end' "$work/rendered.yml" > "$work/infrastructure.yml"
  if [[ $target == pi ]]; then
    if [[ $mode != migration-recovery ]]; then restore_phase storage-preflight; fi
    production_storage_preflight
    production_storage_prepare_claims "$work/rendered.yml"
  fi
  restore_barrier=true
  apply_acme_contact
  restore_routes_apply "$work/restore-barrier-routes.json"
  kube --namespace kube-system apply -f "$work/infrastructure.yml" > /dev/null
  restore_set_public_ingress_type ClusterIP \
    || production_fail "public Traefik ingress could not be closed before restore preparation"
  restore_wait_public_ingress_type ClusterIP \
    || production_fail "public Traefik ingress reopened during restore preparation"
  restore_restart_traefik \
    || production_fail "Traefik could not restart immediately after closing public ingress"
  wait_traefik
  restore_verify_configured_routes "$work/restore-barrier-routes.json" \
    "$work/restore-public-routes-secret.json" "$work/restore-public-routes.json" \
    || production_fail "restore routes could not be verified; public ingress remains blocked"
  restore_verify_installed_public_barrier
  if [[ $target == pi ]]; then restore_verify_closed_ingress_service; fi
  if [[ $mode != migration-recovery ]]; then restore_phase installing-barrier; fi
  restore_stop_forwards
  if [[ $mode != migration-recovery ]]; then
    restore_guard_start || production_fail "cannot arm recovery shutdown guard before import"
  fi
  if [[ $mode == migration-recovery ]]; then
    restore_current_phase=preflighting-previous-release-images
    restore_phase "$restore_current_phase"
    # shellcheck disable=SC2015
    restore_build_stopped_manifest && restore_validate_stopped_manifest \
      || production_fail "previous release stopped manifest cannot be validated before storage clearing"
    restore_preflight_startup_inventory \
      || production_fail "previous release startup inventory or modes cannot be validated before storage clearing"
    restore_preflight_workload_images \
      || production_fail "a previous-release workload image could not be pulled before storage clearing"
    restore_guard_start \
      || production_fail "recovery shutdown guard could not be installed before storage clearing"
    release_recovery_remove_candidate_only_deployments validate-only \
      || production_fail "candidate-only workloads are not safely stopped before storage clearing"
    release_migration_validate_live_inventory "$work/recovery-original-state.json" \
      "$work/recovery-candidate-deployments.json" "$work/recovery-candidate-projects.jsonl" \
      || production_fail "live recovery workload inventory changed before storage clearing"
    [[ $recovery_inventory_release == "$approved_inventory_release" ]] \
      || production_fail "recovery workload provenance changed before storage clearing"
    restore_clear_migration_target
  else
    restore_phase checking-empty-volumes
  fi
  copy_image=$(jq -r '.infrastructure.maintenance' "$work/config.json")
  yq 'select(.kind == "PersistentVolumeClaim")' "$work/rendered.yml" > "$work/restore-claims.yml"
  if [[ $mode == standalone || $mode == existing-reset || $mode == cutover ]]; then
    # Create missing claims only; never replace or resize an operator's existing claim.
    while IFS= read -r name; do
      kube get pvc "$name" --ignore-not-found -o json > "$work/restore-claim.json"
      if [[ ! -s $work/restore-claim.json ]]; then
        CLAIM="$name" yq 'select(.metadata.name == strenv(CLAIM))' \
          "$work/restore-claims.yml" > "$work/restore-new-claim.yml"
        kube create -f "$work/restore-new-claim.yml" > /dev/null
      fi
    done < <(jq -r '.volumes | keys[]' "$work/config.json")
    : > "$work/restore-pvc-identities.jsonl"
    while IFS= read -r name; do restore_volume_pod "$name"; done \
      < <(jq -r '.volumes | keys[] | select(. != "prometheus" and . != "grafana")' "$work/config.json")
  fi
  # Standalone restore checks empty volumes; recovery has verified every cleared destination.
  restore_current_phase=installing-stopped-workloads
  restore_phase "$restore_current_phase"
  restore_build_stopped_manifest \
    || production_fail "cannot prepare stopped backup-mode workloads from release metadata"
  yq 'select(.metadata.namespace == "kube-system")' "$work/restore-stopped.yml" > "$work/infrastructure.yml"
  yq 'select(.metadata.namespace != "kube-system" and .kind != "PersistentVolumeClaim"
    and .kind != "StorageClass" and
    (.kind != "Job" or (.metadata.name != "nats-init" and .metadata.name != "grafana-public-share")))' \
    "$work/restore-stopped.yml" > "$work/application.yml"
  yq 'select(.kind == "Job" and .metadata.name == "nats-init")' "$work/rendered.yml" > "$work/restore-nats-init.yml"
  local secret_args=()
  for key in "${secret_keys[@]}"; do secret_args+=("--from-file=$key=$work/$key"); done
  {
    kube create secret generic recipe-db-runtime "${secret_args[@]}" --dry-run=client -o json \
      | jq '.metadata.labels["app.kubernetes.io/part-of"]="recipe-db"' \
      | kube apply -f - > /dev/null
  } 2> "$work/restore-secret-error"
  restore_application_installed=true
  kube apply -f "$work/application.yml" > /dev/null
  barrier_established=true
  if [[ $mode == migration-recovery ]]; then
    release_recovery_remove_candidate_only_deployments \
      || production_fail "candidate-only workloads could not be safely removed before restore"
    while IFS= read -r name; do
      restore_volume_pod "$name" \
        || production_fail "could not prepare cleared recovery destination $name for the complete import"
    done < <(jq -r '.volumes | keys[] | select(. != "prometheus" and . != "grafana")' "$work/config.json")
  fi
  restore_import || production_fail "complete backup import failed; partial data must be cleared before retry"
  restore_record_import_complete \
    || production_fail "complete import could not be durably recorded; preserve the target and use the approved reset path"
  restore_current_phase=rebuilding
  restore_phase "$restore_current_phase"
  restore_start
  if ! provision_monitoring_share false; then
    printf 'production: warning: monitoring public sharing is unavailable; application recovery continues\n' >&2
  fi
  restore_start_production_backends \
    || production_fail "restored backends could not be switched to production; public ingress remains blocked"
  restore_set_graphql_mode maintenance \
    || production_fail "GraphQL could not be verified in read-only maintenance; public ingress remains blocked"
  backup_projection_route 4000
  restore_verifier_dependencies_start \
    || production_fail "temporary verifier dependencies could not be started; public ingress remains blocked"
  restore_verifier_dependencies_verify \
    || production_fail "restored workloads are not ready in read-only maintenance"
  restore_current_phase=verifying-reads
  restore_phase "$restore_current_phase"
  # Store PIDs in this shell rather than a command-substitution subshell.
  restore_forward deployment/traefik 3000 "$work/restore-forward.log" > "$work/restore-port"
  restore_graphql_port=$(cat "$work/restore-port")
  restore_wait_reads || production_fail "restored data did not pass release read-only verification"
  restore_verifier_dependencies_stop \
    || production_fail "temporary verifier dependencies could not be stopped after verification"
  backup_verify_recovered_workloads "$(jq -c '[.[].name]' "$work/prior-workloads.json")" maintenance \
    || production_fail "saved workload counts could not be verified after read checks"
  if [[ $mode == migration-recovery ]]; then
    restore_set_graphql_mode backup \
      || production_fail "restored previous release could not reassert the GraphQL access barrier"
    kube get deployments -o json > "$work/recovered-workloads.json" \
      || production_fail "cannot verify restored previous-release readiness"
    backup_validate_workload_images "$work/recovered-workloads.json" \
      || production_fail "restored workloads do not match the previous immutable release"
    jq -e --slurpfile workloads "$work/prior-workloads.json" '
      . as $actual |
      all($workloads[0][] | select(.name != "prometheus" and .name != "grafana" and .name != "kube-state-metrics"); . as $expected |
        any($actual.items[]; .metadata.name == $expected.name
          and .spec.template.metadata.annotations["recipe-db/release"] == $expected.release
          and (.status.readyReplicas // 0) == (.spec.replicas // 1)))
      and any(.items[]; .metadata.name == "graphql"
        and any(.spec.template.spec.containers[]; .name == "graphql"
          and any(.env[]?; .name == "MODE" and .value == "backup")))
    ' "$work/recovered-workloads.json" > /dev/null \
      || production_fail "previous-release readiness or GraphQL access barrier could not be verified"
    restore_guard_check \
      || production_fail "recovery shutdown guard or heartbeat was lost; previous-release readiness is uncertain"
    release_recovery_state_write recovered migration-recovered \
      "$(jq -cn --arg completedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --arg readChecksStatus "${restore_read_check_result:-passed}" '
        {migrationRecovery:{status:"verified",phase:"complete",candidateAborted:true,
          readChecks:{status:$readChecksStatus,method:"read-only"},
          completedAt:$completedAt}}')" \
      || production_fail "restore verified but migration-recovery completion could not be recorded"
    restore_guard_stop \
      || production_fail "restore verified but the recovery shutdown guard could not be removed"
    restore_started=false
    recovery_started=false
    $release_sources_from_git && source_flag="--release-sources-from-git "
    printf 'production: complete recovery verified; previous release %s is ready behind the access barrier; candidate %s is aborted\n' \
      "$artifact" "$restore_migration_candidate"
    printf 'Public reopening is separate and requires operator approval:\n'
    printf '  mise run production-k3d %srelease-recovery-reopen %s %s %s %s\n' \
      "$source_flag" \
      "$(release_migration_shell_quote "$values")" \
      "$(release_migration_shell_quote "$snapshot")" \
      "$(release_migration_shell_quote "$artifact")" \
      "$(release_migration_shell_quote "OPEN-RECOVERY-$backup_id-$source_revision")"
    return 0
  fi
  restore_guard_check || production_fail "recovery shutdown guard was lost during restore"
  restore_mark_pending_signoff \
    || production_fail "verified read-only restore could not be durably marked pending sign-off"
  if ! restore_graphql 'query { maintenance }' \
    || ! jq -e '.data.maintenance == true' "$work/restore-response.json" > /dev/null; then
    production_fail "GraphQL maintenance could not be verified before public read-only exposure"
  fi
  restore_guard_check || production_fail "recovery shutdown guard was lost while exposing read-only routes"
  kube patch configmap "$restore_guard_name" --type=merge \
    -p '{"data":{"completionReady":"true"}}' > /dev/null \
    || production_fail "cannot durably authorize completed restore guard shutdown"
  restore_guard_check || production_fail "recovery shutdown guard was lost before handoff"
  restore_guard_stop || production_fail "restore is pending sign-off but the recovery guard could not be stopped"
  if [[ $restore_read_check_result == passed ]]; then
    restore_expose_readonly_routes \
      || production_fail "read-only public routes could not be safely exposed; restore remains pending sign-off"
  fi
  if [[ $mode == cutover ]]; then
    restore_current_phase=cutover-backup-capture
    snapshot=$cutover_snapshot
    cutover_capture_snapshot "$state" "$cutover_snapshot" "$artifact" "$cutover_revision"
  fi
  restore_started=false
  recovery_started=false
  $release_sources_from_git && source_flag="--release-sources-from-git "
  if [[ $restore_read_check_result == passed ]]; then
    printf 'production: restore %s verified with read-only checks; awaiting operator sign-off; GraphQL remains in maintenance and public reads are available; writes have not been opened by this operation; state %s/restore-state.json; Lease holder %s retained\n' \
      "$expected" "$state" "$lock_holder"
  else
    printf 'production: restore %s has no read-only verifier; public ingress remains blocked and cannot be reopened; inspect state %s/restore-state.json and resolve the missing verifier; Lease holder %s retained\n' \
      "$expected" "$state" "$lock_holder"
  fi
  printf '  mise run production-k3d %srestore-status %s %s\n' \
    "$source_flag" "$(release_migration_shell_quote "$values")" \
    "$(release_migration_shell_quote "$state")"
  if [[ $restore_read_check_result == passed ]]; then
    printf 'Inspect status, then explicitly approve reopening:\n'
    printf '  mise run production-k3d %srestore-reopen %s %s %s\n' \
      "$source_flag" \
      "$(release_migration_shell_quote "$values")" \
      "$(release_migration_shell_quote "$state")" \
      "$(release_migration_shell_quote "OPEN-RESTORE-$expected-$lock_holder")"
  fi
}
