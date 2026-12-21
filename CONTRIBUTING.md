# Contributing

## Commit and pull request titles

Use plain, short descriptions that start with a capital letter. Do not add prefix labels or groups such as `backend:`, `chore:`, or `fix:`.

Link issues through the pull request's Development sidebar or use `Closes #<number>` in the description for issues the PR fully resolves. The PR metadata workflow adds same-repository linked issues to the title, for example `Add recipe filters (#123, #456)`.

To keep a pull request in draft, open it as a draft with `[WIP]` in the title. Remove `[WIP]` when it is ready: the metadata workflow automatically marks drafts without this marker ready for review. Publish validates ready PRs, not drafts. To put a ready PR back into draft, add `[WIP]` before converting it to draft.

## Frontend design

Follow the [design guidelines](docs/guides/design.md) when designing or changing a frontend.

## Documentation

Follow the [documentation standards](docs/guides/documentation.md). It is the authoritative guide for placement, guide/cookbook categories, duplication boundaries, README layouts and maintenance.

## E2E screenshot baselines

The Playwright screenshot baselines use Git LFS. Install Git LFS in the environment where you run Git, then run `git lfs install` before cloning or updating the repository. If you already have a checkout with pointer files, run `git lfs pull` to download the images before running E2E tests or updating baselines. `git lfs ls-files` marks downloaded files with `*` and pointers with `-`.

## Devcontainer synchronization

Run `mise run sync-devcontainers` to synchronize all projects, or `mise run sync-devcontainer:graphql` for one project. Tasks skip generation when their inputs and declared outputs are unchanged. Use `mise run --force sync-devcontainer:graphql` to regenerate explicitly, including when adopting upstream generator or base-image changes that local file dependencies cannot detect.

When adding, renaming, or removing a project, update its task in [.mise/tasks/devcontainers-sync.toml](.mise/tasks/devcontainers-sync.toml). Declare the generated devcontainer JSON, Dockerfile, and update script as outputs. Also declare `.vscode/tasks.json` for projects with editor tasks. Do not declare entire output directories, which can contain runtime lock files or unrelated editor settings.

Run `mise run test-scripts .scripts/tests/mise-tasks.bats` to verify project coverage, freshness, and failure handling.

## Ignore-file synchronization

Run `mise run sync-files` to synchronize generated ignore files. See [project configuration](docs/guides/project-configuration.md#ignore-settings) for project-specific patterns.

## Generated source synchronization

Run `mise run merge-graphql-schemas` to distribute the GraphQL schema to projects declaring `graphqlSchema`.

Run `mise run sync-tailwind` to synchronize shared Tailwind sources. See the [shared styling guide](docs/guides/shared-styling.md#contributing-frontend-styles) for declaring sources and exclusions.

## Bazel rule freshness

See the [project-checks guide](docs/guides/project-checks.md#bazel-checks) for Bazel rule freshness.

## Project checks, tests, and formatting

See the [project-configuration guide](docs/guides/project-configuration.md#project-commands) for command declarations, the [project-checks guide](docs/guides/project-checks.md) for running checks and the [testing guide](docs/guides/testing.md) for test placement.

## Dependency security updates

[Dependabot configuration](.github/dependabot.yml) covers npm/pnpm, Cargo, Go, pip, Maven, Gradle, and GitHub Actions dependency sources. The security-only policy disables routine version-update PRs with `open-pull-requests-limit: 0`.

For new supported ecosystems or manifest layouts, extend the [coverage regression suite](.scripts/tests/dependabot.bats) and its [Bazel inputs](.scripts/tests/groups.yaml). Document unsupported sources below.

Enable the dependency graph, Dependabot alerts, and Dependabot security updates in GitHub repository settings. Review security-update PRs and require successful checks before merging.

Dependabot security updates do not cover Docker/Compose images, Hex/Mix, Elm, or devcontainer dependencies, even though Dependabot supports version updates for those ecosystems. LuaRocks, Nimble, opam, Mise pins, embedded tool downloads, and OS packages also need separate handling. Do not edit generated devcontainer or Compose files to update their dependencies; change their source configuration instead.

## Issue planning

Follow the [issue planning and workflow guide](docs/guides/issue-planning.md).
