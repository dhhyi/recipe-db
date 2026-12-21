---
publish: true
eleventyNavigation:
  key: Message bus
  parent: "Guides: Architecture & APIs"
  order: 3
---

# Message bus

Recipe DB uses [NATS JetStream](https://docs.nats.io/nats-concepts/jetstream) notifications to refresh derived data without coupling consumers to each other. This guide owns the event contract, delivery guarantees and reconciliation boundaries.

## Contents

- [Ownership and boundaries](#ownership-and-boundaries)
- [Version 1 events](#version-1-events)
- [Delivery and retention](#delivery-and-retention)
- [Consumer responsibilities](#consumer-responsibilities)
- [Publication failures and visibility](#publication-failures-and-visibility)
- [Reconciliation and recovery](#reconciliation-and-recovery)
- [Related documents](#related-documents)

## Ownership and boundaries

GraphQL is the only application publisher. Search refreshes its recipe index from GraphQL after notifications; Browse independently invalidates its disposable HTML cache. Events notify consumers of changes, not the complete authoritative state.

The broker and monitoring endpoints remain private. Each service uses its own durable consumer for independent delivery; this convention is not enforced by permissions. No separate notification HTTP service is included.

## Version 1 events

The stream is `RECIPE_EVENTS` and the subject is `recipes.events.v1`. Payloads are UTF-8 JSON, limited to 4096 bytes:

```json
{
  "version": 1,
  "eventId": "53cf7722-2b64-4e9f-a267-8b4d1f878302",
  "occurredAt": "2026-10-08T13:00:00Z",
  "recipeId": "42",
  "kind": "recipe.changed"
}
```

`eventId` is a UUID, also sent as `Nats-Msg-Id` on every publication retry. `occurredAt` is a UTC RFC 3339 timestamp, not an ordering or source-version guarantee. `recipeId` is the existing GraphQL recipe ID. Incompatible contracts require a new subject and version; consumers ignore additive fields for compatible evolution.

| Kind | Emitted after |
| --- | --- |
| `recipe.changed` | Confirmed recipe creation or update |
| `recipe.deleted` | Confirmed recipe deletion; not a deletion returning `false` |
| `rating.changed` | Confirmed rating submission or deletion; only the affected recipe ID is included |
| `image.changed` | Confirmed image upload/replacement, deletion or reordering |
| `inspirations.changed` | Confirmed inspirations replacement or deletion |
| `tags.changed` | Confirmed tag assignment or removal; only the affected recipe ID is included |

Reads, rejected writes and direct REST mutations emit none. Per-service testing resets are private REST routes, not exposed through GraphQL or MCP. Clearing already-absent inspirations performs no write and emits no notification. Repeated successful writes may emit multiple notifications even if the effective data is unchanged.

Events contain no recipe bodies, image bytes, login names or individual rating values. Each confirmed write in a multi-backend mutation publishes independently: a later backend failure does not suppress notification of an earlier committed write. No event claims that the multi-backend operation was atomic.

## Delivery and retention

The single file-backed stream uses limits retention, a seven-day maximum age, a 128 MiB maximum size, one replica and a two-minute deduplication window. One consumer's acknowledgement does not remove another consumer's copy. At capacity, new publications are rejected rather than evicting existing events to fit them; time-based expiration still applies.

Consumers use explicit acknowledgements, at most 16 outstanding acknowledgements and 16 waiting pull requests, unlimited redelivery, and timeout backoff of 30 seconds, 60 seconds, then 300 seconds. A consumer may negatively acknowledge with a shorter delay for a transient failure. Processing beyond the acknowledgement deadline requires progress acknowledgements.

Duplicate delivery remains possible. Server deduplication does not provide exactly-once processing, and notifications do not establish a total ordering of authoritative data.

## Consumer responsibilities

Consumers validate the envelope, version, kind and required recipe ID. Acknowledge only after a durable projection update or successful local invalidation, and handle duplicate notifications idempotently.

Coordinate concurrent processing per recipe so an older reload or render cannot overwrite a newer result. Do not use event timestamps as data versions. Each consumer owns its projection; a rebuild treats confirmed absence as authoritative, but an upstream outage is not evidence of deletion. Optional fields must not be silently discarded when their source is unavailable.

Monitor pending messages, outstanding acknowledgements and redelivery counts. Maintain a stream-sequence checkpoint where appropriate. A fresh durable consumer does not replace a baseline rebuild when retained history no longer covers the checkpoint.

Malformed or unsupported messages require visible logging and alerting, not silent acknowledgement or endless invisible retries. Recovery must resolve or durably quarantine the message and reconcile affected data before terminating delivery.

## Publication failures and visibility

GraphQL awaits the publish acknowledgement, with three attempts bounded to one second each and 100 ms between attempts. All attempts reuse the same event ID. There is no unbounded offline application queue. NATS reconnects an established client; after an initial connection failure, a subsequent mutation attempts connection again.

After exhausted attempts, the confirmed backend result is preserved. GraphQL logs `MESSAGE BUS NOTIFICATION UNCONFIRMED` with the event ID, recipe ID and kind, and increments its failure counter. An acknowledgement timeout does not prove an event was lost: it may have been stored or arrive after reconnection. Returning a misleading mutation failure would encourage retrying an already-committed write.

The internal GraphQL endpoint `GET /health/events` reports `connected`, `published` and `failed`. Counters reset on process restart; publication counters count acknowledged notifications, not backend writes or consumer completions. Monitor increasing failures and disconnected state. Ordinary GraphQL `/health` behavior is unchanged and does not advertise bus outages as total GraphQL failure.

NATS's internal `http://nats:8222/healthz?js-enabled-only=true` checks broker health. Its monitoring endpoints are unauthenticated and must remain private.

## Reconciliation and recovery

A process crash between a REST write and publication, missed notifications during outages or capacity exhaustion, and direct REST mutations remain reconciliation gaps. Scheduled and manual search rebuilds and Browse's fixed cache TTL remain necessary.

A local GraphQL queue written after a REST call would not close this atomicity gap. A stronger guarantee requires a separately designed transactional outbox at the authoritative write boundary or durable reconciliation protocol.

Monitor approaching stream capacity and alert before it is exhausted; alert separately on publication rejections. After lost retained history, rebuild the affected projection or clear the relevant cache; merely creating a consumer is insufficient. Use the [search recovery cookbook](../cookbooks/search-recovery.md) for Search and the [Browse caching guide](browse-caching.md) for cache behavior.

## Related documents

- [`message-bus` project](../../message-bus/README.md)
- [`graphql` project](../../graphql/README.md)
- [`search` project](../../search/README.md)
- [`browse` project](../../browse/README.md)
- [Search and indexing guide](search.md)
- [Search recovery cookbook](../cookbooks/search-recovery.md)
- [Project overview](../projects.md)
