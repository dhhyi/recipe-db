---
publish: true
eleventyNavigation:
  key: Getting started
  parent: "Guides: Development"
  order: 1
---

# Getting started

Recipe DB development uses a local Docker Compose stack and project-specific VS Code devcontainers. This guide explains the required tools and where development and integration tests run.

## Contents

- [Prerequisites](#prerequisites)
- [Local development stack](#local-development-stack)
- [Project devcontainers](#project-devcontainers)
- [Integration tests](#integration-tests)
- [Related documents](#related-documents)

## Prerequisites

- [Mise](https://mise.jdx.dev/) for development tools and repository setup.
- Docker with Docker Compose for the local stack and devcontainers.
- [VS Code with Dev Containers](https://code.visualstudio.com/docs/devcontainers/containers) for project development.

## Local development stack

After checkout, initialize the repository and start the local stack from the repository root on your workstation:

```sh
mise install
mise run dev-up
```

Initialization installs the required tools and runs the repository's setup tasks. These bootstrap commands run on the workstation; project development runs inside devcontainers.

The local stack provides:

- Recipe DB at <http://localhost:8080>.
- GraphQL at <http://localhost:8080/graphql>.
- The Traefik dashboard at <http://localhost:3000/dashboard/>.

Use the [demo-data project](../../demo-data/README.md) to generate recipes, ratings, inspirations and images through GraphQL.

## Project devcontainers

Open the project you want to work on in its VS Code devcontainer. Each devcontainer includes its project's dependencies and editor support for file watchers and tasks. Do not run project tooling directly on the workstation.

The [project overview](../projects.md) links to the individual projects.

## Integration tests

Integration suites run as standalone Compose jobs against the development stack. Use a ready, disposable stack: tests may modify or delete its data. The [project-configuration guide](project-configuration.md#project-commands) describes command roles; integration-test project READMEs provide execution instructions and suite-specific prerequisites.

The browser-based end-to-end suite is in the [`e2e-test` project](../../e2e-test/README.md). The [testing guide](testing.md) explains test placement and validation policy.

## Related documents

- [Project overview](../projects.md)
- [Contributing](../../CONTRIBUTING.md)
- [Project-checks guide](project-checks.md)
- [Project-configuration guide](project-configuration.md)
- [Testing guide](testing.md)
- [`demo-data` project](../../demo-data/README.md)
- [`e2e-test` project](../../e2e-test/README.md)
