# Backend search

Typesense provides search; GraphQL remains the source of precise recipe data. Indexed fields and facets are defined in [schema.json](src/schema.json).

## Startup

Development setup creates an ignored, private key in `.secrets/typesense-api-key` and preserves it across runs:

```sh
mise run sync
mise run generate-docker-compose
docker compose up -d --build --wait
```

`mise run setup` and `mise run dev-up` also create the development key. `TYPESENSE_API_KEY_FILE` overrides its location; production requires this variable to point to an externally managed key. Keep the key backed up; restart search and Typesense after rotation. Typesense requires a key, but search callers do not supply it. The API uses the internal REST entrypoint (`http://localhost:3000` below); restrict its network access. Run only one search instance.

## GraphQL operations

Named queries live in [operations.graphql](src/operations.graphql). Each recipe reload uses one query for core data, ratings, image presence, inspirations, and assigned tag IDs and names, without service-health queries. GraphQL errors under a known optional field preserve that source's previous indexed values while successful sources update; core, unrecognized, and unscoped errors fail the reload. Null ratings, inspirations, or tags also preserve previous values, while an error-free null image confirms absence. Tags become unique `tag_ids` and corresponding `tag_names`; a successful empty list clears both. An unavailable tags source requires both previous arrays, including known empty arrays: a legacy document without both fields is not recoverable tag data. Only an error-free null recipe authorizes deletion. [generate_operations.py](generate_operations.py) uses the pinned Python `graphql-core` dependency to validate every operation against the synchronized schema and generate independent Zig constants, including any required fragments. It does not generate response types or validate runtime variable values.

`IndexRecipe` also reads required `createdAt`, `updatedAt`, and `nameSortKey`. Dates are strictly parsed from RFC 3339 and stored as `created_at`/`updated_at` int64 Unix microseconds, never indexing time or a default. Malformed/missing dates fail the reload with the recipe ID and source field in diagnostics. Fractional precision beyond microseconds is truncated. Leap seconds are rejected because Unix time cannot represent them distinctly. Rebuilds and optional-source events reuse source dates unchanged. `name_sort` copies the recipes service's German base-letter key; `recipe_id_sort` copies the stable ID. Both strings enable Typesense sorting explicitly. Confirmed unrated values index as zero average/count; source outages still preserve previous ratings or fail for new documents.

After changing operations or the GraphQL schema, synchronize and regenerate:

```sh
mise run sync
mise run --raw in-devcontainer search generate
mise run --raw in-devcontainer search check
```

The devcontainer installs Python and `graphql-core` and generates constants on initialization. Both `zig build` and `zig build test` reject invalid operations or stale constants; the project generation pipeline and Docker build regenerate them. Python validation tests run as part of the project test goal. Neither Python nor `graphql-core` is included in the production runtime image.

## API and recovery

`POST /search` accepts a flat object of Typesense options. Defaults are `query_by=name,tag_names,method,ingredients` and `num_typos=2`. With the default fields, three-value `num_typos`, `prefix`, `infix`, and `query_by_weights` lists keep their original name/method/ingredients positions; the inserted tag setting uses the Typesense default, or the method weight for `query_by_weights`. Explicit `query_by` and four-value lists are forwarded unchanged. Only recipe IDs are returned; field selection and highlighting options cannot override this.

### Backup mode

Search accepts the shared `MODE=production|testing|backup` contract, defaulting an absent `MODE` to production and rejecting empty or unknown values. In backup mode it does not start the NATS/rebuild worker, so it cannot autonomously write derived index state. Application search and rebuild requests return 503 Problem Details with code `maintenance-mode`; `GET /health` remains available and reports `ready: true` for the backup-mode service. Search is derived data, not backup authority; the #43 lifecycle is responsible for refreshing it before restoring client access.

```sh
curl --fail-with-body http://localhost:3000/search \
  -H 'Content-Type: application/json' \
  --data '{"q":"Kartofelsuppe","facet_by":"ingredients","page":1,"per_page":10}'
```

The response contains ordered `recipeIds`, `facetCounts`, `found`, `outOf`, `page`, `perPage`, and boolean `searchCutoff`. The latter forwards Typesense's `search_cutoff` explicitly; missing or non-boolean cutoff metadata fails with 503 rather than silently treating incomplete results as complete. Grouped hits are flattened in group/hit order. Fetch recipe details through GraphQL. Errors use RFC 9457 Problem Details: invalid options return 400, unavailable dependencies or an incomplete index return 503.

Offset pagination is not a snapshot during writes. Browse deduplicates IDs client-side, but concurrent index updates can still cause skipped hits across pages; snapshot consistency is not guaranteed.

A rebuild runs on startup and every 24 hours after success; failures retry after 30 seconds.

The collection is **`recipes`**, defined directly by `schema.json`. Startup creates it if absent. For an existing populated collection, each rebuild first adds missing optional `tag_ids` and `tag_names` string-array fields and verifies them before reloading documents; `tag_ids` remains faceted. An incompatible existing tag field fails explicitly rather than dropping the collection or its recoverable data. Search becomes ready only after the entire rebuild succeeds, including tag backfill; failed migrations or unavailable tag data remain not-ready and retry normally. Restart repeats schema verification and the full rebuild. Other schema changes still require an explicit migration.

To trigger and inspect a rebuild:

```sh
curl --fail-with-body -X POST http://localhost:3000/search/reindex
curl --fail-with-body http://localhost:3000/search/reindex/2 # Use the returned jobId.
curl --fail-with-body http://localhost:3000/search/reindex
```

Job lookup returns 202 while pending/running, 200 on success and 500 on failure. The latest sixteen results are retained; expired jobs return 410. IDs reset on restart. Search is unavailable during rebuilding and after a failed rebuild until recovery. `GET /health` reports liveness, not readiness; inspect `ready` in its body.

Events queue during rebuilds. Active rebuild requests queue another pass; pending requests coalesce. Daily reconciliation recovers missed events and direct backend writes.

Tag assignment mutations publish the existing per-recipe `tags.changed` event through GraphQL; search reloads the affected recipe. The private testing-only `DELETE /tags` reset is a direct backend operation and publishes no event. The established #58/message-bus contract explicitly does not define `tags.reset` or a GraphQL reset mutation. After a private test reset, request `POST /search/reindex` and wait for its successful completion (or restart search for the startup rebuild) before relying on tag projections. Successful empty tag reads then clear prior assignments across the full projection.

Source outages never authorize deletion. Optional fields retain their previous indexed values; without a previous document, an optional-source outage blocks indexing. Restore the dependency and retry/rebuild. Malformed events remain unfinished and require recovery under the [message-bus contract](../message-bus/README.md). Inspect status and service logs. For a corrupt/unreadable checkpoint, repair permissions or remove the checkpoint from the search data volume and restart for a full baseline; never advance it manually.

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

`test_typesense.py` verifies every expression, equal keys, German keys, unrated values, and microsecond storage against the pinned engine using a uniquely named disposable collection. Run it inside the search devcontainer with `TYPESENSE_TEST_KEY_FILE` pointing to a private mounted key file; no key contents are logged. Normal checks skip these opt-in engine tests when that variable is absent. `search-test` covers source metadata, event reloads, and rebuild preservation on the full deployed stack.

## Shared-tag similarity

GraphQL constructs similarity searches privately: query text is the source's assigned tag IDs, `query_by=tag_ids`, exact OR-membership in `filter_by` plus source-ID exclusion, and `sort_by=_text_match:desc,recipe_id_sort:asc`. Identifier queries disable typo, prefix, and split/join expansion. Typesense 29 does not reliably round-trip backtick/backslash escapes in ID-exclusion literals, so those characters and control characters fail explicitly before searching; generated recipe UUIDs and categorized tag slugs are supported. Exact eligibility is independent of native relevance: Typesense may omit some theoretically overlapping recipes under its normal query matching. Do not force exhaustive token dropping or merge wildcard results. GraphQL captures every hit returned by that query across pages of 100; it rejects cutoffs and missing/malformed cutoff metadata rather than returning a successful partial list. Untagged sources return empty without searching.

The real pinned-engine fixtures verify populated-collection tag migration, more than 100 native matches with deterministic ID ties, and exact eligibility even for typo/prefix-similar tag IDs. They deliberately assert that native multi-tag matching need not include single-overlap documents.
