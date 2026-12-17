---
publish: true
eleventyNavigation:
  key: design
  parent: Projects
---

# `design`

Shared UI component library, implemented using [Lit](https://lit.dev/) web components with [Blades CSS](https://blades.ninja/) and spacing/layout tools from [Tailwind CSS](https://tailwindcss.com/), documented in [Storybook](https://storybook.js.org/).

## Storybook

Use Storybook's theme switch to review every story in light and dark mode. Do not create dedicated light/dark stories or hard-code a theme in a story; stories should describe distinct component states and follow the selected theme.

Story `play` functions run automatically when a story opens, including in the published static Storybook. Keep them assertion-only: verify the story's initial rendered state and do not click, type, scroll, resize, or otherwise drive interactions. Put browser interaction scenarios in separate Vitest Browser tests. Present candidate additional initial-state assertions for review before adding them.

Run Design's local browser tests with `mise run --raw in-devcontainer design test`. The command runs Storybook story-render smoke tests and assertion-only `play` functions, plus standalone Vitest Browser interaction and visual tests. It does not require the shared application stack and is run in CI, not pre-commit. The Vitest addon is configured for the test command only; the normal static Storybook does not include its test-running UI.

Use deterministic, isolated fixtures for data-fetching stories; unexpected requests should fail closed rather than reach application services. Put app-specific header wiring and assembled-page visual permutations in the owning application's browser tests against its real renderer. Reserve E2E for representative cross-application navigation, shared-layout smoke checks, and assembled-page screenshots that protect a distinct full-stack integration risk.

## Tailwind CSS

The shared `design` project builds the Tailwind stylesheet used by frontend projects. A frontend that loads `/design/styles.css` declares the files or directories containing its utility classes with `tailwind.sources` in the second document of its `.project.yaml`. Use `tailwind.ignore` to exclude paths from scanning and the Design Docker context.

The Tailwind CSS IntelliSense extension is installed in each frontend devcontainer and configured to use `design/src/design.css`, so no copied Tailwind configuration is necessary.

## Related documents

- [Design guidelines](../docs/guides/design.md)
- [Project overview](../docs/projects.md)
- [`e2e-test`](../e2e-test/README.md) suite
