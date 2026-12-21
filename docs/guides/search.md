---
publish: true
eleventyNavigation:
  key: Search and indexing
  parent: "Guides: Architecture & APIs"
  order: 4
---

# Search and indexing

Recipe DB uses a derived search index for recipe discovery and tag selection. This guide explains its relationship to authoritative data and the behavior clients can expect.

## Contents

- [Data ownership and updates](#data-ownership-and-updates)
- [Searching and sorting](#searching-and-sorting)
- [Search request and result contracts](#search-request-and-result-contracts)
  - [Recipe search](#recipe-search)
  - [Tag search](#tag-search)
- [Availability and recovery](#availability-and-recovery)
- [Related documents](#related-documents)

## Data ownership and updates

The [`search` project](../../search/README.md) maintains separate recipe and tag indexes in [Typesense](https://typesense.org/). Recipe and tag data remain authoritative in their respective services and are accessed by clients through GraphQL. Indexed hits and facets are eventually consistent; fetch current recipe and tag details through GraphQL.

Recipe changes are refreshed from GraphQL after notifications. Tag creation and deletion request a separate tag-index rebuild on a best-effort basis. Both indexes also rebuild at startup and every 24 hours after a successful rebuild; a failed rebuild retries after 30 seconds. This reconciliation also repairs missed notifications and direct backend changes. See the [message-bus guide](message-bus.md) for notification guarantees.

An upstream outage is not evidence that a recipe was deleted. When optional data such as ratings, images, inspirations or tags is unavailable, previously indexed values are retained where possible; without recoverable previous data, indexing fails rather than silently discarding it. A confirmed missing recipe is removed from the index.

Run only one search instance per deployment.

## Searching and sorting

Recipe search considers names, tags, methods and ingredients by default. Tag selection searches the complete tag inventory, including unassigned tags. Automatic tag search first tries typo-tolerant prefix matches and falls back to infix matches if no eligible prefix results remain; explicit prefix and infix modes do not fall back.

Browse offers relevance, rating, name and date sorting. Explicit relevance breaks equal scores by creation date; best rating uses average rating then rating count, while most ratings uses count then average. Explicit built-in sort choices use a stable recipe ID as the final tie-breaker; custom sort expressions need their own tie-breaker for deterministic ordering. Name sorting is case-insensitive, ignores surrounding whitespace and treats German umlauts and `ß` like their simplified equivalents. Automatic sorting uses Typesense's default relevance behavior; equal scores have no guaranteed stable tie-breaker and are not guaranteed to be newest first.

Search pagination is not a snapshot: concurrent changes can cause results to move or be skipped between pages. Similar recipes share at least one assigned tag; the source recipe is excluded. Search relevance may omit some otherwise eligible recipes, and an untagged recipe has no similar results. Incomplete similarity results are reported as errors rather than returned as a successful partial list.

## Search request and result contracts

These contracts describe the search service's internal requests and results. Normal clients access search through GraphQL.

### Recipe search

Recipe search accepts a flat object of Typesense options. It returns `hits`, `facetCounts`, `found`, `outOf`, `page`, `perPage` and boolean `searchCutoff`; each hit has `id`, `name`, `ratingAverage`, `ratingCount`, `tagIds` and nullable `thumbnailUrl`. The hit projection is fixed. Missing or invalid cutoff metadata fails the request rather than hiding incomplete results.

The defaults are `query_by=name,tag_names,method,ingredients` and `num_typos=2`. With the default search fields, three-value `num_typos`, `prefix`, `infix` and `query_by_weights` options retain their name/method/ingredients positions. The tag value inserted into those lists is `2` for `num_typos`, `true` for `prefix`, `off` for `infix`, and the method weight for `query_by_weights`. Explicit `query_by` and four-value lists pass through unchanged.

### Tag search

Tag search accepts a string `query`, optional `excludedTagIds`, and an optional `mode` (`automatic`, `prefix`, or `infix`). Its response contains ranked IDs in a `tagIds` array. Explicit `prefix` and `infix` modes also return a `mode` field; `automatic` omits that field. The mode behavior is described under [Searching and sorting](#searching-and-sorting).

## Availability and recovery

Recipe and tag indexes have independent readiness. A recipe rebuild makes recipe search unavailable until it succeeds; a tag rebuild failure does not make recipe search unavailable. In backup mode, normal search and rebuild requests are unavailable while the health endpoint remains available. Use the [production operations guide](production-operations.md) to choose the applicable backup or restore workflow.

Use the [search recovery cookbook](../cookbooks/search-recovery.md) to inspect and rebuild the indexes. Production Typesense credentials are ephemeral; their lifecycle is defined in [production configuration and recovery](../production-configuration.md#input-ownership-and-recovery). Local development credentials are separate fixtures.

## Related documents

- [`search` project](../../search/README.md)
- [`graphql` project](../../graphql/README.md)
- [Search recovery cookbook](../cookbooks/search-recovery.md)
- [API errors](api-errors.md)
- [Project overview](../projects.md)
