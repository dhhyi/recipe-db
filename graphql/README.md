---
publish: true
eleventyNavigation:
  key: graphql
  parent: "Projects: API & Infrastructure"
---

# `graphql`

Combines all backend REST services into a single GraphQL API, implemented in Rust using [async-graphql](https://async-graphql.github.io/async-graphql/en/index.html) and [axum](https://github.com/tokio-rs/axum), built with [cargo-chef](https://github.com/LukeMathWalker/cargo-chef) (mirroring the `recipes-edit` Dockerfile/devcontainer setup).

Query/mutation fields are merged per domain module (`recipes`, `ratings`, `images`, `inspirations`, `image-inline`, `link-extract`, `traefik`) via `MergedObject`. Fields other domains contribute to `Recipe`/`Link`/`ExtractedLink` are added via `ComplexObject` - since Rust only allows one `impl ComplexObject` per type, those types are defined centrally (`src/recipe.rs`, `src/link.rs`) with field bodies delegating to the owning domain module.

Running `mise run merge-graphql-schemas` from the repository root ensures development Compose configuration, refreshes the cached canonical SDL at `.generated/graphql/recipe-db.graphqls` when GraphQL build inputs change, then repairs metadata-declared consumer copies. It reuses available Docker build caches and never uses a devcontainer. Schema generation needs no account map, auth provider, running server, or `REST_ENDPOINT`; build or generation failures leave existing schemas unchanged.

The public Mise task owns prerequisite ordering and freshness checks. The underlying `.scripts/merge-graphql-schemas.sh` only distributes an already cached SDL; invoking that script directly does not run Mise dependencies or build the schema. Use `mise run --force merge-graphql-schemas` to refresh against external Docker or registry changes that are not local file inputs.

Downstream connection/DNS failures, timeouts, and HTTP 502/503/504 without a complete backend Problem Details envelope resolve nullable read fields to `null` with a GraphQL error at the failed field path and extensions `{ "code": "service-unavailable", "status": 503, "service": "<name>" }`. A complete backend envelope has `type: "about:blank"`, nonempty `title`, `detail`, and `code`, and a `status` matching the HTTP response; its code, status, and location entries are forwarded instead, alongside `service`. Nullable boundaries preserve unaffected parents, siblings, list entries, and root results. Healthy empty and confirmed-not-found responses retain their normal meanings; other application, authorization, and malformed-response errors remain explicit. Traefik availability is advisory: discovery failures are errors, and downstream requests are not cached as offline or suppressed by prior failures.

Unavailable writes are explicit errors, never success-shaped fallbacks. A timeout or disconnect after dispatch, or a gateway failure on a write, reports an unknown outcome; a multi-service failure reports confirmed completed steps and known recipe IDs. Writes are not automatically retried or rolled back, and events are emitted only for confirmed writes.

Backend Problem Details retain their `code` and HTTP `status` in GraphQL error extensions. Their `errors` entries retain their details and identify the affected GraphQL argument with `argumentName`; nested `pointer` values are relative to that argument. Entries without a matching argument have `argumentName: null` and retain the original backend locator. Locationless errors remain actionable through the outer code and message.

Configure `LocationMapping` at each mutation's backend call: map a JSON pointer prefix to an argument and optional target prefix, or map a form/query parameter to an argument and optional relative pointer. For example, recipe `/ingredients/0/name` maps to `value` with the same pointer, inspiration `/0` maps to `value` and `/inspirations/0`, and query parameter `cropWidth` maps to `crop` and `/width`. The mapper retains every entry and other error metadata; see its [unit tests](src/rest_client.rs).

## Related documents

- [Project overview](../docs/projects.md)
- [`graphql-test` suite](../graphql-test/README.md)
