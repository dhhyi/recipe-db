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

See [GraphQL schema distribution](../docs/cookbooks/development-synchronization.md#distribute-the-graphql-schema) for refreshing and distributing the schema to its consumers.

## Related documents

- [Project overview](../docs/projects.md)
- [`graphql-test` suite](../graphql-test/README.md)
- [API errors](../docs/guides/api-errors.md)
- [Authentication and authorization](../docs/guides/authentication-and-authorization.md)
