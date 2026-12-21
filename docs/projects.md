---
publish: true
eleventyNavigation:
  key: Projects
  order: 4
---

# Projects

Recipe DB is a playground of independently built services and frontends. The [project introduction](../README.md) explains the ideas behind it; this overview connects those ideas to the projects that make them work.

## Contents

- [Architecture](#architecture)
- [Frontend](#frontend)
  - [Limited interaction](#limited-interaction)
  - [Heavy interaction](#heavy-interaction)
  - [Style](#style)
  - [Other frontends](#other-frontends)
  - [Agent integration](#agent-integration)
- [API](#api)
- [Backend](#backend)
  - [Utility services](#utility-services)
- [Infrastructure](#infrastructure)
  - [Search](#search)
  - [Message bus](#message-bus)
- [Operations](#operations)

## Architecture

[Traefik](https://traefik.io/) connects the services. The [GraphQL gateway](../graphql/README.md) combines backend REST APIs for frontends and the MCP server. [Docker](https://www.docker.com/) builds projects independently.

```mermaid
flowchart TD
    subgraph users["Users"]
        browse["Browse"]
        recipesEdit["Recipe editor"]
        imagesEdit["Image editor"]
    end
    subgraph support["Support"]
        design["Design"]
        pwa["PWA"]
        documentation["Documentation"]
    end
    subgraph agents["Agents"]
        mcp["MCP"]
    end
    subgraph api["API"]
        graphql["GraphQL"]
    end
    subgraph infrastructure["Infrastructure"]
        search["Search"]
        messageBus["Message Bus"]
    end
    subgraph backend["Backend"]
        recipes["Recipes"]
        ratings["Ratings"]
        images["Images"]
        inspirations["Inspirations"]
        tags["Tags"]
        linkExtract["Link extract"]
        imageInline["Image inline"]
    end
    users --> support
    users --> api
    mcp --> api
    graphql --> backend
    infrastructure <--> graphql
    click browse "../browse/README.md" "Browse"
    click recipesEdit "../recipes-edit/README.md" "Recipe editor"
    click imagesEdit "../images-edit/README.md" "Image editor"
    click design "../design/README.md" "Design"
    click mcp "../mcp/README.md" "MCP"
    click pwa "../pwa/README.md" "PWA"
    click documentation "../documentation/README.md" "Documentation"
    click graphql "../graphql/README.md" "GraphQL"
    click recipes "../recipes/README.md" "Recipes"
    click ratings "../ratings/README.md" "Ratings"
    click images "../images/README.md" "Images"
    click inspirations "../inspirations/README.md" "Inspirations"
    click tags "../tags/README.md" "Tags"
    click search "../search/README.md" "Search"
    click linkExtract "../link-extract/README.md" "Link extract"
    click imageInline "../image-inline/README.md" "Image inline"
    click messageBus "../message-bus/README.md" "Message bus"
```

Follow a project link in the diagram or explore the sections below. Normal client data operations go through GraphQL; public image delivery is an exception.

## Frontend

Browsing, editing and shared styling use different technologies while contributing to one application.

### Limited interaction

<span id="parts-with-limited-interaction--see-browse"></span>[`browse`](../browse/README.md) renders recipe pages on the server, using [htmx](https://htmx.org/) for interaction. It reuses shared recipe HTML for detail pages and uses search results to build overview cards. Explore [Browse caching](guides/browse-caching.md) for diagrams and details, and [search and indexing](guides/search.md) for the derived index.

Tests: [`browse-test`](../browse-test/README.md) and [`e2e-test`](../e2e-test/README.md).

### Heavy interaction

Editing uses dedicated browser applications. Both send normal data operations through GraphQL.

- <span id="recipe-adding-and-editing--see-recipes-edit"></span>[`recipes-edit`](../recipes-edit/README.md) creates and edits recipes. Test: [`recipe-edit-test`](../recipe-edit-test/README.md).
- <span id="image-adding-and-editing--see-images-edit"></span>[`images-edit`](../images-edit/README.md) edits image galleries and crops; the [`images`](../images/README.md) backend stores and publishes the resulting images. See [image handling](guides/image-handling.md).

The [`e2e-test`](../e2e-test/README.md) suite also exercises the application through the browser.

### Style

The [`design`](../design/README.md) project gives these independently built frontends a shared visual language and web components. Explore [shared styling](guides/shared-styling.md).

### Other frontends

The [`pwa` project](../pwa/README.md) serves the app's progressive web app assets. The [`documentation` project](../documentation/README.md) publishes this site.

### Agent integration

The [`mcp`](../mcp/README.md) server lets agents work with recipes through GraphQL, under the same authorization policy as other clients. See [authentication and authorization](guides/authentication-and-authorization.md) and the [`mcp-test`](../mcp-test/README.md) suite.

## API

The [`graphql`](../graphql/README.md) gateway brings the backend REST services together for frontends and MCP. It also publishes change notifications so derived data can be refreshed. The [`graphql-test`](../graphql-test/README.md) suite tests the gateway.

## Backend

Services own different parts of a recipe. Their internal REST APIs are accessed by clients through GraphQL.

- <span id="recipes--see-recipes-recipes-test"></span>[`recipes`](../recipes/README.md) stores recipes. Test: [`recipes-test`](../recipes-test/README.md).
- <span id="ratings--see-ratings-ratings-test"></span>[`ratings`](../ratings/README.md) stores individual ratings and provides averages. Test: [`ratings-test`](../ratings-test/README.md).
- <span id="images--see-images-images-test"></span>[`images`](../images/README.md) manages recipe image collections and serves published images. Test: [`images-test`](../images-test/README.md).
- <span id="inspiration--see-inspirations-inspirations-test"></span>[`inspirations`](../inspirations/README.md) stores links that inspired recipes. Test: [`inspirations-test`](../inspirations-test/README.md).
- <span id="tags--see-tags-tags-test"></span>[`tags`](../tags/README.md) stores categorized tags and recipe assignments. Test: [`tags-test`](../tags-test/README.md).

### Utility services

- <span id="link-extract--see-link-extract-link-extract-test"></span>[`link-extract`](../link-extract/README.md) extracts metadata from a URL. Test: [`link-extract-test`](../link-extract-test/README.md).
- <span id="image-inline--see-image-inline-image-inline-test"></span>[`image-inline`](../image-inline/README.md) converts an image URL to a data URL. Test: [`image-inline-test`](../image-inline-test/README.md).

## Infrastructure

### Search

<span id="search--see-search-search-test"></span>The [`search`](../search/README.md) project maintains derived recipe and tag indexes for discovery; the source services remain authoritative. See [search and indexing](guides/search.md) and [`search-test`](../search-test/README.md).

### Message bus

The [`message-bus` project](../message-bus/README.md) provides shared [NATS JetStream](https://docs.nats.io/nats-concepts/jetstream) infrastructure. GraphQL publishes recipe-change notifications; Search and Browse consume them independently to refresh the search index and invalidate cached HTML. See the [message-bus guide](guides/message-bus.md) for the event contract and delivery guarantees.

## Operations

For deployment environments and paths to release, backup and recovery procedures, start with [production operations](guides/production-operations.md).
