---
publish: true
eleventyNavigation:
  key: message-bus
  parent: "Projects: API & Infrastructure"
---

# `message-bus`

Provides shared [NATS JetStream](https://docs.nats.io/nats-concepts/jetstream) infrastructure for recipe-change notifications. GraphQL is the only application publisher; Search refreshes its derived index and Browse invalidates its disposable HTML cache independently.

The broker and its monitoring endpoints remain private. No separate notification HTTP service is included.

## Related documents

- [Project overview](../docs/projects.md)
- [Message-bus guide](../docs/guides/message-bus.md)
- [`graphql` project](../graphql/README.md)
- [`search` project](../search/README.md)
- [`browse` project](../browse/README.md)
- [Testing guide](../docs/guides/testing.md)
