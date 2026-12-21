---
publish: true
eleventyNavigation:
  key: Project checks
  parent: "Guides: Development"
  order: 5
---

# Project checks

Project checks run in the project's devcontainer. The [project-configuration guide](project-configuration.md#project-commands) describes the commands projects declare.

## Contents

- [Running checks](#running-checks)
- [Bazel checks](#bazel-checks)
- [Related documents](#related-documents)

## Running checks

For example, run GraphQL's checks, local tests or formatting check from the repository root:

```sh
mise run --raw in-devcontainer graphql check
mise run --raw in-devcontainer graphql test
mise run --raw in-devcontainer graphql format-check
```

Use `format` instead of `format-check` to apply formatting. For integration tests, start a disposable development stack and follow the relevant test project's instructions.

CI runs local project tests even when a project has no `check` command; pre-commit does not run them. CI checks formatting without applying it.

## Bazel checks

Run Bazel through `mise run --raw bazel ...`. This creates `BUILD.bazel` if missing but does not refresh existing rules. After switching branches or changing project metadata, file membership, generator logic or other rule-generation inputs, run `mise run --raw generate-bazel-build` when current rules are needed. Pre-commit and CI regenerate rules before their checks. Direct Bazel or Bazelisk calls do not provide the missing-file safeguard.

## Related documents

- [Getting started](getting-started.md)
- [Project configuration](project-configuration.md)
- [Testing guide](testing.md)
