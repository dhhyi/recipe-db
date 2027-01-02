# Recipe DB

[Visit the live Recipe DB](https://rezept-db.freeddns.org/)

<p><img src="docs/assets/raspberry-pi.jpg" alt="The Raspberry Pi running Recipe DB" width="303"></p>

A personal recipe collection and a playground for learning, running proudly on a Raspberry Pi. [Read the project story](docs/guides/project-story.md).

I want to explore as many programming languages and frameworks as possible, and learn about the problems that arise when combining them in a microservice architecture.

There are really just three rules:

- No technology should be used twice. (Different languages, frameworks, libraries, etc.)
- Cut as early as possible to get as many running parts as possible.
- Limit the amount of JavaScript/TypeScript to a minimum. (I see enough of it in my day job.)

The project follows some core principles:

- Dedicated technologies for different purposes:
  - Fast, [cacheable](docs/guides/browse-caching.md), read-only [server-side responses for browsing](browse/README.md).
  - Flexible browser-side apps for [recipe editing](recipes-edit/README.md) and [image editing](images-edit/README.md).
- [Shared styling](docs/guides/shared-styling.md) across all user-facing technologies.
- Developer support with [swap-in devcontainers](docs/guides/getting-started.md#project-devcontainers) and [demo-data](demo-data/README.md).
- [Layered testing](docs/guides/testing.md).
- Efficient [static code analysis and formatting](CONTRIBUTING.md#project-checks-tests-and-formatting), backed by [Bazel build caching](docs/guides/bazel-cache-artifacts.md).

# Documentation

- **Develop locally:** [Getting started](docs/guides/getting-started.md) and [contributing](CONTRIBUTING.md).
- **Authentication and MCP access:** [Authentication and authorization](docs/guides/authentication-and-authorization.md).
- **Production operations:** [Deployment and operations overview](docs/guides/production-operations.md).

Individual service documentation is linked from the [project overview](docs/projects.md).
