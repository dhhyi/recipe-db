---
publish: true
eleventyNavigation:
  key: Development synchronization
  parent: "Cookbooks: Development"
  order: 2
---

# Development synchronization

Use these procedures from the repository root on the workstation to update generated development files. Run the sections relevant to the change; they do not depend on one another.

## Contents

1. [Synchronize devcontainers](#synchronize-devcontainers)
2. [Synchronize shared files](#synchronize-shared-files)
3. [Distribute the GraphQL schema](#distribute-the-graphql-schema)

## Synchronize devcontainers

After changing project devcontainer configuration, synchronize all projects or one named project:

```sh
mise run sync-devcontainers
mise run sync-devcontainer:graphql
```

Tasks skip projects whose inputs and declared outputs are unchanged. To regenerate even when local inputs are unchanged, such as after an upstream generator or base-image change, run:

```sh
mise run --force sync-devcontainer:graphql
```

When adding, renaming or removing a project, update its task in [devcontainer synchronization tasks](../../.mise/tasks/devcontainers-sync.toml). Verify project coverage, freshness and failure handling; see [script testing](../guides/testing.md#script-testing) for test guidance.

## Synchronize shared files

After changing generated ignore-file inputs, run:

```sh
mise run sync-files
```

For project-specific ignore patterns, see [project configuration](../guides/project-configuration.md#ignore-settings).

After changing shared styling declarations, run:

```sh
mise run sync-tailwind
```

See [shared styling](../guides/shared-styling.md#contributing-frontend-styles) for the declarations and rebuilding Design.

## Distribute the GraphQL schema

To refresh and distribute the schema to projects declaring `graphqlSchema`, run:

```sh
mise run merge-graphql-schemas
```

For a refresh after external Docker or registry changes, use `mise run --force merge-graphql-schemas`. A build or generation failure leaves existing schemas unchanged; resolve the failure before retrying.
