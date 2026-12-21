---
publish: true
eleventyNavigation:
  key: Project configuration
  parent: Guides
---

# Project configuration

Each project's `.project.yaml` describes its development environment and repository-specific settings. It contains two YAML documents separated by `---`.

## Contents

- [Configuration documents](#configuration-documents)
- [Project commands](#project-commands)
- [Formatter configuration](#formatter-configuration)
- [Related documents](#related-documents)

## Configuration documents

The first document configures the project's devcontainer. Its [schema](https://raw.githubusercontent.com/dhhyi/devcontainer-creator/dist/language_schema.json) describes the available development environment settings.

The second document declares repository-specific project metadata. See the [project metadata schema](../../.scripts/project-schema.json) and [`graphql/.project.yaml`](../../graphql/.project.yaml) for an example. The [shared styling guide](shared-styling.md#contributing-frontend-styles) explains the styling declarations.

## Project commands

Projects declare their development commands in the second document. These commands have separate responsibilities so checks, tests and formatting can run independently.

| Command | Responsibility |
| --- | --- |
| `generate` | Produce declared outputs needed by checks and tests. |
| `check` | Compile, lint and validate generated outputs as applicable, without running project-local tests. |
| `test` | Run local unit or component tests in the project's devcontainer without the shared application stack. |
| `integration` | Run integration tests against the development stack. This optional command is available to projects with `category: test`, regardless of their directory name. |
| `format` | Apply formatting separately from checks and tests. The corresponding `format-check` verifies formatting without modifying files. |

Integration discovery skips missing declarations. Blank scripts are skipped and produce a warning in GitHub Actions.

## Formatter configuration

Declare `format` as an ordered list of entries with `check`, `apply` and `files`. Entries run sequentially. See [`search/.project.yaml`](../../search/.project.yaml) for an example.

Both commands receive the same sorted, project-relative files as fish `$argv`. File patterns use Git `:(glob)` semantics and include tracked and non-ignored untracked files, but not deleted files.

Checks must not modify checkout files. Prefer a formatter's native verification mode. When that is unavailable or the formatter only accepts a whole project, see the [image editor](../../images-edit/.project.yaml) and [tags](../../tags/.project.yaml) for copy-based examples.

Keep formatter configuration and tool/version declarations in the project.

## Related documents

- [Getting started](getting-started.md)
- [Project checks](project-checks.md)
- [Testing guide](testing.md)
