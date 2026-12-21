---
publish: true
eleventyNavigation:
  key: Shared styling
  parent: "Guides: Frontend"
  order: 2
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

Frontends that use the shared stylesheet [declare their styling sources](project-configuration.md#shared-styling) in their project configuration.

Synchronizing these declarations makes the frontend sources available to the Design build and updates the Tailwind sources it scans. Follow the [shared-file synchronization procedure](../cookbooks/development-synchronization.md#synchronize-shared-files) after changing them; rebuilding Design then includes the utilities found in the declared sources.

Frontend devcontainers configure Tailwind CSS IntelliSense to use [`design/src/design.css`](../../design/src/design.css), so projects do not need copied Tailwind configuration.

## Related documents

- [`design` project](../../design/README.md)
- [Design guidelines](design.md)
- [Project overview](../projects.md)
