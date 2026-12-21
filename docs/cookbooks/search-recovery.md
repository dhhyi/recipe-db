---
publish: true
eleventyNavigation:
  key: Search recovery
  parent: "Cookbooks: Operations"
  order: 8
---

# Search recovery cookbook

Use this cookbook to inspect or rebuild the derived recipe and tag search indexes. It does not replace the [production backup and restore lifecycle](../guides/production-kubernetes.md).

## Contents

1. [Prepare private access](#prepare-private-access)
2. [Inspect recipe status](#inspect-recipe-status)
3. [Rebuild the recipe index](#rebuild-the-recipe-index)
4. [Rebuild and check the tag index](#rebuild-and-check-the-tag-index)
5. [Investigate failures](#investigate-failures)
   1. [Recover a local checkpoint](#recover-a-local-checkpoint)
6. [Related documents](#related-documents)

## Prepare private access

Confirm the target environment and that its search service, GraphQL, message bus, Typesense and source services are available. Rebuilding can temporarily interrupt search. Do not start a manual rebuild during production backup or restore; follow the production lifecycle instead.

The search API is private. Never expose it through public ingress or GraphQL. Run the following commands on the workstation in fish. For the local Compose stack, select its internal ingress:

```fish
set search_url http://127.0.0.1:3000
```

Compose publishes port 3000 on the host's network interfaces. Using a loopback URL does not restrict access by other hosts; use the local stack only on a trusted network.

For production, use the intended Kubernetes context to open a loopback-only tunnel to the private ingress listener. Run this in a separate workstation fish terminal:

```fish
set -l KUBE_CONTEXT '<verified-Pi-context>'
kubectl --context "$KUBE_CONTEXT" --namespace kube-system \
  port-forward --address 127.0.0.1 deployment/traefik 3002:3000
```

Keep the tunnel running, then select it in another workstation terminal:

```fish
set search_url http://127.0.0.1:3002
```

Keep the tunnel private and close it when finished. Do not copy development credentials into production; see [production credential ownership](../guides/production-configuration.md#input-ownership-and-recovery).

## Inspect recipe status

```fish
curl --fail-with-body "$search_url/search/reindex"
```

Check `ready`, `connected`, `lastError`, `eventError` and `retentionGap`. `ready` describes recipe readiness, not tag readiness. A service can be live without its recipe index being ready.

## Rebuild the recipe index

Request a rebuild and note the returned `jobId`:

```fish
curl --fail-with-body -X POST "$search_url/search/reindex"
```

Replace `JOB_ID` with that number and inspect it until it succeeds:

```fish
set job_id JOB_ID
curl --fail-with-body "$search_url/search/reindex/$job_id"
```

HTTP 202 means pending or running; HTTP 200 with `status: succeeded` confirms success. HTTP 500 means failure: inspect the error and logs, restore the dependency, and retry. HTTP 410 means the result has expired, so its outcome is unknown; job IDs also reset on restart. Check recipe status again before relying on search.

## Rebuild and check the tag index

Request the separate tag rebuild:

```fish
curl --fail-with-body -X POST "$search_url/search/tags/reindex"
```

The accepted response does not provide a job-status lookup. Check the search service logs for errors and query tag search:

```fish
curl --fail-with-body "$search_url/search/tags" \
  -H 'Content-Type: application/json' \
  --data '{"query":""}'
```

An empty result can be valid. During a rebuild, tag search may return 503; wait and retry. A successful response alone does not prove that the requested rebuild has completed; verify the expected tag changes before relying on them. When tag data has been cleared or changed directly in the backend, rebuild both indexes before relying on their tag data.

## Investigate failures

Inspect search logs and restore unavailable dependencies before retrying. Do not delete an index to bypass a schema incompatibility or treat an upstream outage as a deletion. Malformed events require the operator recovery described in the [message-bus guide](../guides/message-bus.md#consumer-responsibilities).

For an unreadable checkpoint, verify the target deployment and search data volume, stop search, and repair access for the search service. For a corrupt local Compose checkpoint, use the steps below. For production, coordinate recovery under the [production operations guide](../guides/production-operations.md); do not use the local Compose steps. Never advance the checkpoint manually or delete the volume.

### Recover a local checkpoint

On the workstation in fish, from the intended local Compose project, identify the search container, its image and the volume mounted at `/data`:

```fish
set search_container (docker compose ps -aq search)
docker inspect --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$search_container"
set search_volume (docker inspect --format '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Name}}{{end}}{{end}}' "$search_container")
set search_image (docker inspect --format '{{.Image}}' "$search_container")
echo "Search volume: $search_volume"
```

Confirm that the container and volume belong to the intended local project and that both variables are nonempty. Stop if they do not. Stop search, then remove only its corrupt checkpoint using an isolated container:

```fish
if docker compose stop search
  set current_container (docker compose ps -aq search)
  set running (docker inspect --format '{{.State.Running}}' "$search_container")
  if test "$current_container" = "$search_container"; and test "$running" = false; and test -n "$search_volume"; and test -n "$search_image"
    docker run --rm --network none --mount "type=volume,source=$search_volume,target=/data" --entrypoint /bin/sh "$search_image" -c 'test -f /data/checkpoint && rm /data/checkpoint'
  else
    echo "Search is not confirmed stopped or its volume is unknown; stop." >&2
  end
else
  echo "Could not stop search; checkpoint unchanged." >&2
end
```

If removal fails, investigate before retrying. Restart search and use [recipe status](#inspect-recipe-status) to confirm its baseline rebuild succeeds:

```fish
docker compose start search
```

## Related documents

- [Search and indexing guide](../guides/search.md)
- [`search` project](../../search/README.md)
- [Production Kubernetes operations](../guides/production-kubernetes.md)
