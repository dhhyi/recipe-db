# Contributing

## Commit and pull request titles

Use plain, short descriptions that start with a capital letter. Do not add prefix labels or groups such as `backend:`, `chore:`, or `fix:`.

Link issues through the pull request's Development sidebar or use `Closes #<number>` in the description for issues the PR fully resolves. The PR metadata workflow adds same-repository linked issues to the title, for example `Add recipe filters (#123, #456)`.

To keep a pull request in draft, open it as a draft with `[WIP]` in the title. Remove `[WIP]` when it is ready: the metadata workflow automatically marks drafts without this marker ready for review. Publish validates ready PRs, not drafts. To put a ready PR back into draft, add `[WIP]` before converting it to draft.

## Frontend design

Follow the [design guidelines](docs/guides/design.md) when designing or changing a frontend.

## Documentation

Follow the [documentation standards](docs/guides/documentation.md). It is the authoritative guide for placement, guide/cookbook categories, duplication boundaries, README layouts and maintenance.

## Development synchronization

Follow the [development synchronization cookbook](docs/cookbooks/development-synchronization.md).

## Bazel rule freshness

See the [project-checks guide](docs/guides/project-checks.md#bazel-checks) for Bazel rule freshness.

## Project checks, tests, and formatting

See the [project-configuration guide](docs/guides/project-configuration.md#project-commands) for command declarations, the [project-checks guide](docs/guides/project-checks.md) for running checks and the [testing guide](docs/guides/testing.md) for test placement.

## Dependency security updates

Follow the [dependency security updates guide](docs/guides/dependency-security-updates.md).

## Issue planning

Follow the [issue planning and workflow guide](docs/guides/issue-planning.md).
