# Backend search

Typesense provides recipe and tag-editor search; GraphQL remains the source of precise recipe and canonical tag data. Recipe indexed fields and facets are defined in [schema.json](src/schema.json); the separate tag collection indexes normalized names for the complete tag inventory, including unassigned tags.

## Startup

Development setup creates an ignored, private key in `.secrets/typesense-api-key` and preserves it across runs:

```sh
mise run sync
mise run generate-docker-compose
docker compose up -d --build --wait
```

`mise run setup` and `mise run dev-up` also create the development key. `TYPESENSE_API_KEY_FILE` overrides its location; production requires this variable to point to an externally managed key. Keep the key backed up; restart search and Typesense after rotation. Typesense requires a key, but search callers do not supply it. The API uses the internal REST entrypoint (`http://localhost:3000` below); restrict its network access. Run only one search instance.

## GraphQL operations

Named queries live in [operations.graphql](src/operations.graphql). Each recipe reload uses one query for core data, ratings, the default image thumbnail, inspirations, and assigned tag IDs and names, without service-health queries; the independent tag rebuild reads the complete tag inventory. GraphQL errors under a known optional field preserve that source's previous indexed values while successful sources update; core, unrecognized, and unscoped errors fail the reload. Null ratings, inspirations, or tags also preserve previous values, while an error-free null image confirms absence. A recoverable image outage preserves the previous projection and marks the document for individual reconciliation. The worker revisits pending recipes between event fetches, advancing past failures and pausing for 30 seconds between rounds; pending markers survive restarts. The projection records successful image reads, including confirmed absence, in `image_projection_complete`. A legacy document with `has_image=true` but no thumbnail, or `has_image=false` without this marker, cannot establish a current thumbnail projection and must wait for the image source. Tags become unique `tag_ids` and corresponding `tag_names`; a successful empty list clears both. An unavailable tags source requires both previous arrays, including known empty arrays: a legacy document without both fields is not recoverable tag data. Only an error-free null recipe authorizes deletion. [generate_operations.py](generate_operations.py) uses the pinned Python `graphql-core` dependency to validate every operation against the synchronized schema and generate independent Zig constants, including any required fragments. It does not generate response types or validate runtime variable values.

`IndexRecipe` also reads required `createdAt` and `updatedAt`. Dates are strictly parsed from RFC 3339 and stored as `created_at`/`updated_at` int64 Unix microseconds, never indexing time or a default. Malformed/missing dates fail the reload with the recipe ID and source field in diagnostics. Fractional precision beyond microseconds is truncated. Leap seconds are rejected because Unix time cannot represent them distinctly. Rebuilds and optional-source events reuse source dates unchanged. Search derives `name_sort` from the name by trimming Unicode whitespace, normalizing to NFC, lowercasing, and mapping ä, ö, ü and ß to a, o, u and ss; `recipe_id_sort` copies the stable ID. Both strings enable Typesense sorting explicitly. Confirmed unrated values index as zero average/count; source outages still preserve previous ratings or fail for new documents.

After changing operations or the GraphQL schema, synchronize and regenerate:

```sh
mise run sync
mise run --raw in-devcontainer search generate
mise run --raw in-devcontainer search check
```

The devcontainer installs Python and `graphql-core` and generates constants on initialization. Both `zig build` and `zig build test` reject invalid operations or stale constants; the project generation pipeline and Docker build regenerate them. Python validation tests run as part of the project test goal. Neither Python nor `graphql-core` is included in the production runtime image.

## API and recovery

`POST /search` accepts a flat object of Typesense options; the separate `POST /search/tags` accepts a string `query`, an optional `excludedTagIds` array of strings, and an optional `mode` (`automatic`, `prefix`, or `infix`), returning ranked tag IDs for GraphQL to resolve to canonical details using the same name normalization as `name_sort`. An empty tag query uses a Typesense wildcard; automatic non-empty queries try typo-tolerant prefix matching first and fall back to infix matching only when no unassigned prefix results remain. Explicit prefix and infix modes run only the selected pass and echo `mode` in the response. Defaults for recipe search are `query_by=name,tag_names,method,ingredients` and `num_typos=2`; tag search retains Typesense's default typo thresholds. With the default fields, three-value `num_typos`, `prefix`, `infix`, and `query_by_weights` lists keep their original name/method/ingredients positions; the inserted tag setting uses the Typesense default, or the method weight for `query_by_weights`. Explicit `query_by` and four-value lists are forwarded unchanged. Recipe search returns a fixed indexed hit projection; field selection and highlighting options cannot override it.

### Backup mode

Search accepts the shared `MODE=production|testing|backup` contract, defaulting an absent `MODE` to production and rejecting empty or unknown values. In backup mode it does not start the recipe or tag rebuild workers, so it cannot autonomously write derived index state. Application search and rebuild requests return 503 Problem Details with code `maintenance-mode`; `GET /health` remains available and reports `ready: true` for the backup-mode service. Search is derived data, not backup authority; the #43 lifecycle is responsible for refreshing it before restoring client access.

```sh
curl --fail-with-body http://localhost:3000/search \
  -H 'Content-Type: application/json' \
  --data '{"q":"Kartofelsuppe","facet_by":"ingredients","page":1,"per_page":10}'
```

The response contains ordered `hits`, `facetCounts`, `found`, `outOf`, `page`, `perPage`, and boolean `searchCutoff`. Each hit contains `id`, `name`, `ratingAverage`, `ratingCount`, `tagIds`, and nullable `thumbnailUrl`. These indexed values are eventually consistent; fetch authoritative recipe details through GraphQL. The cutoff forwards Typesense's `search_cutoff` explicitly; missing or non-boolean cutoff metadata fails with 503 rather than silently treating incomplete results as complete. Grouped hits are flattened in group/hit order. Errors use RFC 9457 Problem Details: invalid options return 400, unavailable dependencies or an incomplete index return 503.

Offset pagination is not a snapshot during writes. Browse deduplicates IDs client-side, but concurrent index updates can still cause skipped hits across pages; snapshot consistency is not guaranteed.

Each collection rebuilds independently on startup and every 24 hours after its successful rebuild; failures retry after 30 seconds.

The recipe collection is **`recipes`**, defined directly by `schema.json`; the separate **`tags`** collection stores tag IDs and normalized names for tag-editor search. Startup creates each collection if absent. For an existing populated recipe collection, each rebuild first adds missing optional `tag_ids`, `tag_names`, `thumbnail_url`, `image_projection_complete`, and `image_reconcile_pending` fields and verifies them before reloading documents; `tag_ids` remains faceted. An incompatible existing field fails explicitly rather than dropping the collection or its recoverable data. Recipe search becomes ready only after its entire rebuild succeeds, including tag and thumbnail backfill; failed migrations or unrecoverable image or tag data leave recipe search not-ready and retry normally. Restart repeats schema verification and the full rebuilds. Other recipe schema changes still require an explicit migration.

To trigger and inspect a rebuild:

```sh
curl --fail-with-body -X POST http://localhost:3000/search/reindex
curl --fail-with-body http://localhost:3000/search/reindex/2 # Use the returned jobId.
curl --fail-with-body http://localhost:3000/search/reindex
```

Recipe job lookup returns 202 while pending/running, 200 on success and 500 on failure. The latest sixteen recipe results are retained; expired jobs return 410. IDs reset on restart. Recipe search is unavailable during its rebuild and after a failed rebuild until recovery; tag search has independent readiness and a tag rebuild failure does not make recipe search unavailable. `GET /health` reports liveness, not readiness; inspect `ready` in its body for recipe readiness, not tag readiness.

Recipe events queue during recipe rebuilds. Active rebuild requests queue another pass; pending requests coalesce, independently for each collection. Daily reconciliation recovers missed events, tag update notifications, and direct backend writes.

Tag assignment mutations publish the existing per-recipe `tags.changed` event through GraphQL; search reloads the affected recipe, while successful tag creation and deletion request a separate tag rebuild on a best-effort basis. The private testing-only `DELETE /tags` reset is a direct backend operation and publishes no event or tag rebuild notification. The established #58/message-bus contract explicitly does not define `tags.reset` or a GraphQL reset mutation; if a tag rebuild notification cannot be confirmed, the authoritative change remains committed and scheduled reconciliation recovers the tag index. After a private test reset, request `POST /search/reindex` and wait for its successful completion before relying on recipe tag projections, and request `POST /search/tags/reindex` to rebuild the separate tag collection (or restart search for both startup rebuilds); the tag rebuild endpoint accepts requests but does not expose job lookup. Successful empty tag reads then clear prior assignments across the full recipe projection.

Source outages never authorize recipe deletion. Optional recipe fields retain their previous indexed values; without a previous document, an optional-source outage blocks indexing. Restore the dependency and retry/rebuild; tag-search failures are explicit and retryable. Malformed recipe events remain unfinished and require recovery under the [message-bus contract](../message-bus/README.md). Inspect recipe status and service logs, including tag rebuild errors. For a corrupt/unreadable recipe checkpoint, repair permissions or remove the checkpoint from the search data volume and restart for a full baseline; never advance it manually.

## Sort contract

Typesense 29.0 accepts at most three sort fields. Browse's readable sort choices use these native `sort_by` expressions and forward them unchanged. A manually supplied expression is also passed through for Typesense to validate:

| Label | `sort_by` |
| --- | --- |
| Relevanz | `_text_match:desc,created_at:desc,recipe_id_sort:asc` |
| Beste Bewertung | `rating_average:desc,rating_count:desc,recipe_id_sort:asc` |
| Meiste Bewertungen | `rating_count:desc,rating_average:desc,recipe_id_sort:asc` |
| Name A-Z | `name_sort:asc,recipe_id_sort:asc` |
| Name Z-A | `name_sort:desc,recipe_id_sort:asc` |
| Neueste zuerst | `created_at:desc,recipe_id_sort:asc` |
| Zuletzt bearbeitet | `updated_at:desc,recipe_id_sort:asc` |

When the URL has no `sort_by` (the dropdown's `Automatisch` choice), browse omits it from the search request so Typesense applies its default: text-match score followed by the collection's default sorting field. The schema has no `default_sorting_field`, so equal text-match scores retain insertion-order tie-breaking; automatic wildcard and tag-only results are not guaranteed to be newest. `Neueste zuerst` is an explicit choice. Zero-valued unrated recipes follow positive ratings without missing-value directives. Preset expressions include `recipe_id_sort` to break equal keys deterministically.

`search-test` verifies the sort expressions, equal keys, German keys, unrated values, source metadata, event reloads, and rebuild preservation on the deployed stack.

## Shared-tag similarity

GraphQL constructs similarity searches privately: query text is the source's assigned tag IDs, `query_by=tag_ids`, exact OR-membership in `filter_by` plus source-ID exclusion, and `sort_by=_text_match:desc,recipe_id_sort:asc`. Identifier queries disable typo, prefix, and split/join expansion. Typesense 29 does not reliably round-trip backtick/backslash escapes in ID-exclusion literals, so those characters and control characters fail explicitly before searching; generated recipe UUIDs and categorized tag slugs are supported. Exact eligibility is independent of native relevance: Typesense may omit some theoretically overlapping recipes under its normal query matching. Do not force exhaustive token dropping or merge wildcard results. GraphQL captures every hit returned by that query across pages of 100; it rejects cutoffs and missing/malformed cutoff metadata rather than returning a successful partial list. Untagged sources return empty without searching.

Search unit tests cover legacy tag-schema migration; GraphQL tests cover similarity query construction and pagination. The deployed-stack tests verify tag projection and exact eligibility.
