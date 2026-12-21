# Recipe DB

[Visit the live Recipe DB](https://rezept-db.freeddns.org/)

This project is intended to be a playground for a microservice architecture in the domain of a recipe collection.

As part of the exercise, I want to try as many different programming languages, frameworks and methods as possible. The goal is to learn how to deal with problems that arise in this polyglot architecture.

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
- Efficient [static code analysis and formatting](CONTRIBUTING.md#project-checks-tests-and-formatting), backed by [Bazel build caching](docs/bazel-cache-artifacts.md).

# Documentation

- **Develop locally:** [Getting started](docs/guides/getting-started.md) and [contributing](CONTRIBUTING.md).
- **Authentication and MCP access:** [Authentication and authorization](docs/guides/authentication-and-authorization.md).
- **Deploy a release:** [Production release cookbook](docs/production-release-cookbook.md) and [Kubernetes operations reference](docs/production-kubernetes.md).
- **Configure and recover production:** [Private configuration and recovery](docs/production-configuration.md) and [clean Raspberry Pi rebuild](docs/raspberry-pi-rebuild.md).

Individual service documentation is linked from the [project overview](docs/projects.md).
