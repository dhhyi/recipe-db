---
publish: true
eleventyNavigation:
  key: Project configuration
  parent: "Guides: Development"
  order: 4
---

# Project configuration

Each project's `.project.yaml` describes its development environment and repository-specific settings. It contains two YAML documents separated by `---`.

## Contents

- [Configuration documents](#configuration-documents)
- [Project category](#project-category)
- [Project commands](#project-commands)
- [Generator configuration](#generator-configuration)
- [Formatter configuration](#formatter-configuration)
- [GraphQL](#graphql)
- [Integration dependencies](#integration-dependencies)
- [Ignore settings](#ignore-settings)
- [Shared styling](#shared-styling)
- [Related documents](#related-documents)

## Configuration documents

The first document configures the project's devcontainer and editor, including the base image, build dependencies, setup, ports and image publication, plus shared resources such as volumes and routing. Its [schema](https://raw.githubusercontent.com/dhhyi/devcontainer-creator/dist/language_schema.json) describes the available settings.

The second document declares repository-specific project metadata. See the [project metadata schema](../../.scripts/project-schema.json) for available settings.

After changing `.project.yaml`, run `mise run sync` to synchronize generated files. For targeted tasks, see [development synchronization](../cookbooks/development-synchronization.md).

## Project category

Every project declares a `category`. The `frontend`, `api` and `backend` categories identify production applications; `test` projects can declare integration tests. The schema also defines `job`, `static` and `tooling` categories for supporting projects.

Production application projects require `startupGroup` to identify workloads that can transition together, not to enforce dependency order. See [deployment behavior](../production-kubernetes.md#deployment-behavior) for details.

API and backend projects require `backupRole` to declare their role in backup cleanup. The `authoritative-read-only` and `cleanup-participant` roles require a positive `storageVersion` for captured storage; other roles must omit it. Cleanup participants can opt into compaction with `backupCompact`. See [backup cleanup](../production-kubernetes.md#backup-cleanup) and the [backup-participant checklist](../production-kubernetes.md#backup-participant-development-checklist) for details.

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

## Generator configuration

Declare `generate` as an ordered list of entries, each with a `command` and an `output`. Commands run in order in the project's devcontainer. Declare the generated files needed by checks and tests.

Each `output` is a project-relative file path or glob; `**` matches zero or more directories. For checks and tests, every output pattern must match at least one file, and matching files must remain within the project.

## Formatter configuration

Declare `format` as an ordered list of entries with `check`, `apply` and `files`. Entries run sequentially.

Both commands receive the same sorted, project-relative files as fish `$argv`. File patterns use Git `:(glob)` semantics and include tracked and non-ignored untracked files, but not deleted files.

Checks must not modify checkout files. Prefer a formatter's native verification mode. When that is unavailable or the formatter only accepts a whole project, see the [image editor](../../images-edit/.project.yaml) and [tags](../../tags/.project.yaml) for copy-based examples.

Keep formatter configuration and tool/version declarations in the project.

## GraphQL

`graphqlSchema` names the project-relative directory where the canonical GraphQL schema (`recipe-db.graphqls`) is distributed for project tooling. Mocked browser projects that do not use the shared GraphQL mock server must declare it for schema validation. See the [testing guide](testing.md#checking-and-updating-mocks) for validation policy.

Test projects can set `graphqlMock: true` to enable fail-closed routing to the shared GraphQL mock server instead of the real GraphQL service.

## Integration dependencies

`integrationDependencies` declares projects, project categories or `nats` needed by integration tests. Dependencies are resolved transitively, including declarations on application projects. CI uses the resolved dependencies to decide when cached integration results can be reused; incomplete declarations can allow stale results. These declarations do not start services.

When a test project enables `graphqlMock`, its resolved dependencies include the mock and omit the real GraphQL branch; other suites are unaffected. A suite with no resolved dependencies runs without the CI integration cache.

## Ignore settings

`docker.ignore` adds project-specific patterns to Docker build ignores. Use Docker ignore syntax and preserve files required by the build. Project-local builds use their project's patterns; Design's root-context build also uses Design's patterns. Other root-context builds do not use project-specific `docker.ignore` patterns.

`prettier.ignore` adds project-specific patterns to the generated root Prettier ignore file using gitignore syntax. Both settings use project-relative patterns.

## Shared styling

Frontends that load the shared stylesheet declare the existing project-relative files or directories containing their utility classes in `tailwind.sources`. `tailwind.ignore` excludes project-relative paths or globs from scanning and the Design build context. See the [shared styling guide](shared-styling.md) for how frontends use the stylesheet.

## Related documents

- [Getting started](getting-started.md)
- [Project checks](project-checks.md)
- [Shared styling](shared-styling.md)
- [Testing guide](testing.md)
