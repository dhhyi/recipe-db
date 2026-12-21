---
publish: true
eleventyNavigation:
  key: Project checks
  parent: Guides
---

# Project checks

Projects declare their development commands in the second document of `.project.yaml`. These commands have separate responsibilities so checks, tests and formatting can run independently.

## Contents

- [Command roles](#command-roles)
- [Related documents](#related-documents)

## Command roles

| Command | Responsibility |
| --- | --- |
| `generate` | Produce declared outputs. Bazel's `check` and `test` targets depend on these outputs. |
| `check` | Compile, lint and validate generated outputs as applicable, without running project-local tests. |
| `test` | Run local unit or component tests in the project's devcontainer without the shared application stack. Bazel discovers tests independently, including for projects without `check`. CI runs them; pre-commit does not. |
| `integration` | Run integration tests against the development stack. This optional command is available to projects with `category: test`, regardless of their directory name. The shared integration runner uses the project's existing test-profile Compose service. |
| `format` | Apply formatting separately from checks and tests. The corresponding `format-check` verifies formatting without modifying files. |

The integration runner skips projects without an `integration` declaration. Blank integration scripts do nothing and produce a warning annotation in GitHub Actions.

## Related documents

- [Getting started](getting-started.md)
- [Testing guide](testing.md)
- [Formatter configuration](../../CONTRIBUTING.md#project-checks-tests-and-formatting)
