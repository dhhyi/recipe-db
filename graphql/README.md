---
publish: true
eleventyNavigation:
  key: graphql
  parent: "Projects: API & Infrastructure"
---

# `graphql`

Combines backend REST services into a single GraphQL API for frontends and the MCP server. Normal clients use `/graphql` through trusted ingress, not the backend APIs directly.

Implemented in [Rust](https://www.rust-lang.org/) using [async-graphql](https://async-graphql.github.io/async-graphql/en/index.html) and [axum](https://github.com/tokio-rs/axum), built with [cargo-chef](https://github.com/LukeMathWalker/cargo-chef).

## Schema generation

From the repository root, run `mise run merge-graphql-schemas` to refresh and distribute the schema to its consumers; see [generated source synchronization](../CONTRIBUTING.md#generated-source-synchronization). Use `mise run --force merge-graphql-schemas` to refresh after external Docker or registry changes. Build or generation failures leave existing schemas unchanged.

## Related documents

- [Project overview](../docs/projects.md)
- [`graphql-test` suite](../graphql-test/README.md)
- [GraphQL errors and partial results](../docs/guides/graphql-errors.md)
- [Browser authentication and configured tokens](../docs/browser-authentication.md)
