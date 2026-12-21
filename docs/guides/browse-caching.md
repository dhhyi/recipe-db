---
publish: true
eleventyNavigation:
  key: Browse caching
  parent: "Guides: Frontend"
  order: 4
---

# Browse caching

Browse serves fast, server-rendered pages by reusing shared recipe HTML and a derived search index. These two layers reduce repeated work and avoid fetching every recipe's data from multiple services for every request. Normal application data access still goes through GraphQL.

## Contents

- [Recipe detail pages](#recipe-detail-pages)
- [Search-backed overview pages](#search-backed-overview-pages)
- [Freshness and invalidation](#freshness-and-invalidation)
- [Availability and cache boundaries](#availability-and-cache-boundaries)
- [Related documents](#related-documents)

## Recipe detail pages

On the first request for an uncached recipe, Browse fetches its shared data through GraphQL and renders the detail page. Subsequent requests reuse that HTML instead of repeating recipe, image and aggregate-rating lookups. Concurrent requests for the same uncached recipe share the fetch and render.

```mermaid
flowchart LR
    request["Recipe detail request"] --> browse["Browse"]
    browse --> cache{"Shared HTML cached?"}
    cache -->|Hit| html["Shared recipe HTML"]
    cache -->|Miss| graphql["GraphQL"]
    graphql --> services["Backend services"]
    services --> render["Render and cache"]
    render --> html
    browse --> personal["Personal details per request"]
    browse -.-> optional["Optional content loaded later"]
```

The cached page contains shared recipe content, ingredients, tags, image URLs, structured metadata and aggregate ratings. It does not contain a reader's identity, permissions, edit controls or personal rating. Authentication remains ahead of Browse; sharing rendered content does not bypass access controls.

Identity, edit controls and personal ratings are fetched separately for the current request. Inspirations and similar recipes use lazy placeholders rather than becoming dependencies of the initial page render. This keeps optional content and personalized interactions out of the shared cache.

## Search-backed overview pages

Overview pages use search-index hits directly for recipe cards: names, thumbnail URLs and aggregate ratings come from the derived index rather than separate recipe, image and rating lookups for each card. The search index acts as a second read-optimized layer, supporting filtering, sorting and pagination without repeatedly assembling every recipe from its authoritative services.

```mermaid
flowchart LR
    request["Overview request"] --> browse["Browse"]
    browse --> query["GraphQL search query"]
    query --> search["Search"]
    search --> index["Derived search index"]
    index --> hits["Search results"]
    hits --> response["GraphQL search response"]
    response --> cards["Browse renders recipe cards"]
    browse -.-> tags["Tag inventory and availability checks"]
    tags -.-> gateway["GraphQL"]
```

Tag labels and categories are enriched through GraphQL's reusable tag inventory. Loading that inventory and checking service availability can still require backend calls; the overview is not entirely independent of other services.

When search is unavailable, an unfiltered overview can fall back to reading recipes through GraphQL. Filtered requests do not silently fall back to an unfiltered list. See [Search and indexing](search.md) for index ownership, eventual consistency and recovery.

## Freshness and invalidation

Recipe detail entries expire one week after the start of the successful fetch that produced them. Cache hits do not extend that expiry. Capacity eviction and a Browse restart can discard entries earlier; the cache is disposable, not authoritative storage.

Run only one Browse replica: invalidation is not broadcast to every instance.

Recipe-change notifications from the message bus invalidate the affected detail page. Browse consumes these notifications independently of Search. The next request renders the recipe again, and a render overtaken by invalidation cannot repopulate the cache with its older result. Successful rating submissions and tag assignments or removals also invalidate the local detail entry.

Missed notifications, direct backend changes and broker outages can leave cached content stale until expiry, potentially for one week. The longer expiry reduces repeated backend work, but makes reliable invalidation more important. See the [message-bus guide](message-bus.md) for delivery guarantees and reconciliation limits.

## Availability and cache boundaries

A valid detail-cache hit can serve shared HTML while its source services are unavailable. Missing, expired or invalidated entries require a fresh render. Failed fetches, incomplete renders and storage failures do not become cached partial pages or stale-cache fallbacks. Optional fragments can still fail independently.

This is a server-side cache: detail responses use `Cache-Control: private, no-store`, and overview and personalized responses are also not HTTP-cacheable. Browser image caching is separate; see [Image handling](image-handling.md).

HTMX Back/Forward history snapshots are another, separate reuse mechanism. Restoring a snapshot does not automatically rerun searches or refresh personalized fragments, so displayed data or permissions can be stale, including after an account change. Server-side authorization still applies to requests; refreshing the page fetches current state.

## Related documents

- [`browse` project](../../browse/README.md)
- [Search and indexing](search.md)
- [Message bus](message-bus.md)
- [Image handling](image-handling.md)
- [Authentication and authorization](authentication-and-authorization.md)
- [Project overview](../projects.md)
