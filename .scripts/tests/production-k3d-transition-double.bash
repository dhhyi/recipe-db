# Kubernetes Deployment defaults and controller ownership used by backup fixtures.
transition_deployments() {
  local deployments_file="$MOCK_LOG.deployments"
  if [[ ${MOCK_RESTORE:-false} == true && -f $MOCK_LOG.restore-deployments ]]; then
    deployments_file="$MOCK_LOG.restore-deployments"
  fi
  jq '.items |= map(
    .kind = "Deployment" |
    .metadata.uid //= ("deployment-" + .metadata.name) |
    .metadata.generation //= (.generation // 1) |
    .metadata.resourceVersion //= (.metadata.generation | tostring) |
    .spec.replicas //= 1 |
    .spec.template.metadata //= {} |
    .spec.template.metadata.labels //= {"app.kubernetes.io/name":.metadata.name} |
    .status.observedGeneration //= .metadata.generation |
    .status.replicas //= .spec.replicas |
    .status.updatedReplicas //= .spec.replicas |
    .status.availableReplicas //= .status.readyReplicas |
    .status.readyReplicas //= .spec.replicas
  )' "$deployments_file"
}

transition_pods() {
  local rv=${MOCK_TRANSITION_RV-}
  if [[ ! ${MOCK_TRANSITION_RV+x} ]]; then
    # The mock resource version is the watch-log byte offset plus 41.
    rv=41
    if [[ -f $MOCK_LOG.events ]]; then
      rv=$((41 + $(wc -c < "$MOCK_LOG.events")))
    fi
  fi
  transition_deployments | jq --arg args "$*" --arg rv "$rv" \
    --arg stalled "$([[ -e $MOCK_LOG.resume-stalled ]] && echo true || echo false)" '
    {kind:"PodList",apiVersion:"v1",metadata:{resourceVersion:$rv},
     items:[.items[] as $d |
       select(($args | contains("recipe-db/backup-id=")) | not) |
       select(($args | contains("app.kubernetes.io/name=") | not) or
         ($args | contains("app.kubernetes.io/name=" + $d.metadata.name))) |
       range($d.spec.replicas) as $i |
       {kind:"Pod",metadata:{
         name:($d.metadata.name+"-"+($d.metadata.generation|tostring)+"-"+($i|tostring)),
         uid:($d.metadata.uid+"-"+($d.metadata.generation|tostring)+"-"+($i|tostring)),
         labels:($d.spec.template.metadata.labels // {}) +
           {"app.kubernetes.io/name":$d.metadata.name,
             "pod-template-hash":($d.metadata.generation|tostring)},
         annotations:($d.spec.template.metadata.annotations // {}),
         ownerReferences:[{kind:"ReplicaSet",controller:true,
           name:($d.metadata.name+"-"+($d.metadata.generation|tostring)),
           uid:("rs-"+$d.metadata.uid+"-"+($d.metadata.generation|tostring)),
           apiVersion:"apps/v1"}]},
        spec:$d.spec.template.spec,
        status:{phase:"Running",conditions:[{type:"Ready",
            status:(if $stalled == "true" and $d.metadata.name == "recipes" then "False" else "True" end)}],
          containerStatuses:[$d.spec.template.spec.containers[] |
            {name:.name,ready:($stalled != "true" or $d.metadata.name != "recipes"),state:{running:{}}}],
          initContainerStatuses:[$d.spec.template.spec.initContainers[]? |
            select(.restartPolicy == "Always") |
            {name:.name,ready:true,state:{running:{}}}]}} |
       if env.MOCK_TRANSITION_FAULT == "late-sidecar" and $d.metadata.generation == 1 then
         .status.initContainerStatuses=[]
       elif env.MOCK_TRANSITION_FAULT == "old-ephemeral" and $d.metadata.generation == 1 then
         .spec.ephemeralContainers=[{name:"debug",image:"debug"}] |
         .status.ephemeralContainerStatuses=[{name:"debug",state:{running:{}}}]
       else . end]}'
}

transition_replicasets() {
  transition_deployments | jq '{items:[.items[] | . as $d | {
    kind:"ReplicaSet",metadata:{
      name:(.metadata.name+"-"+(.metadata.generation|tostring)),
      uid:("rs-"+.metadata.uid+"-"+(.metadata.generation|tostring)),
      labels:{"pod-template-hash":(.metadata.generation|tostring)},
      ownerReferences:[{kind:"Deployment",controller:true,
        name:.metadata.name,uid:.metadata.uid,apiVersion:"apps/v1"}]},
    spec:{replicas:.spec.replicas,template:(.spec.template |
      .metadata.labels["pod-template-hash"] = ($d.metadata.generation | tostring))},
    status:{replicas:.spec.replicas,readyReplicas:.spec.replicas}}]}'
}

transition_patch() {
  local service="" patch="" argument expect=false original_fault="" deployments_file="$MOCK_LOG.deployments"
  if [[ ${MOCK_RESTORE:-false} == true && -f $MOCK_LOG.restore-deployments ]]; then
    deployments_file="$MOCK_LOG.restore-deployments"
  fi
  for argument in "$@"; do
    if $expect; then
      patch=$argument
      expect=false
    elif [[ $argument == -p || $argument == --patch ]]; then
      expect=true
    elif [[ $argument == deployment/* ]]; then
      service=${argument#deployment/}
    fi
  done
  [[ -n $service && -n $patch ]] || return 98
  if [[ ${MOCK_TRANSITION_FAULT:-} == cas ]]; then
    transition_deployments | jq '.items[0].metadata.resourceVersion="concurrent-update"' \
      > "$deployments_file.next"
    mv "$deployments_file.next" "$deployments_file"
  fi
  if ! transition_deployments | jq -e --arg service "$service" --argjson patch "$patch" '
    .items[] | select(.metadata.name == $service) |
    ($patch.metadata.uid == null or $patch.metadata.uid == .metadata.uid) and
    ($patch.metadata.resourceVersion == null or
      $patch.metadata.resourceVersion == .metadata.resourceVersion)' > /dev/null; then
    printf 'Error from server (Conflict): concurrent Deployment update\n' >&2
    return 1
  fi
  printf '%s\t%s\n' "$service" "$patch" >> "$MOCK_LOG.transition-patches"
  if [[ ${MOCK_RESUME_PATCH_FAIL:-} == "$service" && $patch == *'"value":"production"'* ]]; then
    touch "$MOCK_LOG.resume-patch-failed"
    return 1
  fi
  if [[ ${MOCK_RESUME_WATCH_FAIL:-false} == true && $service == recipes &&
    $patch == *'"value":"production"'* ]]; then
    touch "$MOCK_LOG.resume-watch-fail"
    sleep 1
  fi
  if [[ -n ${MOCK_RESUME_STALL:-} && $service == recipes && $patch == *'"value":"production"'* ]]; then
    touch "$MOCK_LOG.resume-stalled"
  fi
  if [[ ${MOCK_TRANSITION_PATCH_FAIL:-} == "$service" &&
    ! -e $MOCK_LOG.transition-patch-failed ]]; then
    touch "$MOCK_LOG.transition-patch-failed"
    return 1
  fi
  if [[ ${MOCK_CAPTURE_PATCH_FAIL:-} == "$service" && -e $MOCK_LOG.cleaned &&
    $(jq -r '.spec.replicas' <<< "$patch") == 0 && ! -e $MOCK_LOG.capture-patch-failed ]]; then
    touch "$MOCK_LOG.capture-patch-failed"
    return 1
  fi
  if [[ ${MOCK_CAPTURE_MISSING_EVIDENCE:-false} == true && $service == recipes &&
    -e $MOCK_LOG.cleaned && $(jq -r '.spec.replicas' <<< "$patch") == 0 &&
    ! -e $MOCK_LOG.capture-evidence-missing ]]; then
    original_fault=missing
    touch "$MOCK_LOG.capture-evidence-missing"
  fi
  if [[ $service == recipes && $patch == *'"value":"backup"'* &&
    -n ${MOCK_TRANSITION_ORIGINAL_FAULT:-} && ! -e $MOCK_LOG.original-fault ]]; then
    original_fault=$MOCK_TRANSITION_ORIGINAL_FAULT
    touch "$MOCK_LOG.original-fault"
  fi
  if [[ $service == recipes && -n ${MOCK_CONVERGENCE_FAULT:-} ]]; then
    if [[ $patch == *'"value":"backup"'* ]]; then
      touch "$MOCK_LOG.convergence-active"
    elif [[ $(jq -r '.spec.replicas' <<< "$patch") == 0 ]]; then
      rm -f "$MOCK_LOG.convergence-active"
    fi
  fi
  transition_pods "" | jq -c --arg service "$service" \
    --arg original_fault "$original_fault" \
    --arg forced "${MOCK_FORCED_TERMINATION:-false}" \
    --arg cleaned "$([[ -e $MOCK_LOG.cleaned ]] && echo true || echo false)" '
    .items[] | select(.metadata.labels["app.kubernetes.io/name"] == $service) |
    select($original_fault != "missing") |
    .status.phase="Succeeded" |
    .status.containerStatuses |= map(.ready=false | .state={terminated:{
      exitCode:(if $original_fault == "unclean" or $forced == "true" or ($forced == "capture" and $cleaned == "true")
        then 137 else 0 end),finishedAt:"2026-12-05T22:00:00Z"}}) |
    .status.initContainerStatuses |= map(.ready=false | .state={terminated:{
      exitCode:0,finishedAt:"2026-12-05T22:00:00Z"}}) |
    {type:"DELETED",object:.}' >> "$MOCK_LOG.events"
  transition_deployments | jq --arg service "$service" --argjson patch "$patch" '
    def merge($a;$b):
      if ($a|type) == "object" and ($b|type) == "object" then
        reduce ($b|keys_unsorted[]) as $k ($a; .[$k]=merge(.[$k];$b[$k]))
      elif ($a|type) == "array" and ($b|type) == "array" and
        all($b[]; type == "object" and has("name")) then
        reduce $b[] as $v ($a;
          if any(.[]; .name == $v.name) then
            map(if .name == $v.name then merge(.;$v) else . end)
          else . + [$v] end)
      else $b end;
    (.items[] | select(.metadata.name == $service)) |=
      (merge(.;$patch) |
       .metadata.generation += 1 | .generation = .metadata.generation |
       .metadata.resourceVersion = (.metadata.generation | tostring) |
       .status={observedGeneration:.metadata.generation,replicas:.spec.replicas,
         updatedReplicas:.spec.replicas,readyReplicas:.spec.replicas,
         availableReplicas:.spec.replicas})' > "$deployments_file.next"
  mv "$deployments_file.next" "$deployments_file"
  if [[ -n ${MOCK_RESUME_STALL:-} && $service == mcp && $patch == *'"value":"production"'* ]]; then
    [[ -e $MOCK_LOG.resume-stalled ]] || return 1
    transition_deployments | jq -e '
      any(.items[]; .metadata.name == "mcp" and .status.readyReplicas == .spec.replicas and .spec.replicas > 0) and
      any(.items[]; .metadata.name == "graphql" and
        any(.spec.template.spec.containers[].env[]?; .name == "MODE" and .value == "backup"))' > /dev/null || return 1
    touch "$MOCK_LOG.resume-gateway-observed"
  fi
  if [[ $(jq -r '.spec.replicas' <<< "$patch") == 0 ]]; then
    touch "$MOCK_LOG.$service.stopped"
  else rm -f "$MOCK_LOG.$service.stopped"; fi
  transition_deployments | jq --arg service "$service" '.items[] | select(.metadata.name == $service)'
}
