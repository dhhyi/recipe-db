---
publish: true
eleventyNavigation:
  key: Shared styling
  parent: Guides
---

# Shared styling

Recipe DB's frontends use different technologies, but share a consistent visual language. The `design` project brings their styling together without requiring each frontend to build its own stylesheet.

## Contents

- [Shared design](#shared-design)
- [Contributing frontend styles](#contributing-frontend-styles)
- [Related documents](#related-documents)

## Shared design

The [`design` project](../../design/README.md) provides shared [Lit](https://lit.dev/) web components and a stylesheet combining [Blades CSS](https://blades.ninja/) defaults with [Tailwind CSS](https://tailwindcss.com/) utilities and the application's shared styles. Frontends load the stylesheet at `/design/styles.css`; frontends using the shared web components also load `/design/components.js`.

The Design build gathers the Tailwind utilities used across participating frontends into that shared stylesheet. Each frontend can therefore use the same visual defaults and layout utilities, even though its pages are built independently. Storybook documents the shared components.

## Contributing frontend styles

A frontend that loads the shared stylesheet declares the files or directories containing its utility classes in `tailwind.sources` in the second document of its `.project.yaml`. The `tailwind.ignore` entries exclude project-relative paths or globs from scanning and the Design build context. For an example, see [`browse/.project.yaml`](../../browse/.project.yaml).

Synchronizing these declarations makes the frontend sources available to the Design build and updates the Tailwind sources it scans. Follow the [generated source synchronization guidance](../../CONTRIBUTING.md#generated-source-synchronization) after changing them; rebuilding Design then includes the utilities found in the declared sources.

Frontend devcontainers configure Tailwind CSS IntelliSense to use [`design/src/design.css`](../../design/src/design.css), so projects do not need copied Tailwind configuration.

## Related documents

- [`design` project](../../design/README.md)
- [Design guidelines](design.md)
- [Project overview](../projects.md)
