---
publish: true
eleventyNavigation:
  key: Projects
  order: 4
---

# Projects

Recipe DB is a monorepo of independently built services and frontends. This overview links to each project's documentation.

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

## Frontend

Even though the frontend parts have access to a unified GraphQL API, they use different technologies.

### Limited interaction

- <span id="parts-with-limited-interaction--see-browse"></span>[`browse` project](../browse/README.md)

### Heavy interaction

Pages for adding and editing recipes and images are implemented as dedicated frontends.

- <span id="recipe-adding-and-editing--see-recipes-edit"></span>[`recipes-edit` project](../recipes-edit/README.md)
- <span id="image-adding-and-editing--see-images-edit"></span>[`images-edit` project](../images-edit/README.md)

### Style

Consistent styling including shared Web Components, see the [`design` project](../design/README.md).

### Other frontends

The [`pwa` project](../pwa/README.md) serves the app's progressive web app assets. The [`documentation` project](../documentation/README.md) publishes this site.

### Agent integration

Adding recipes and images from an AI agent via an [MCP](https://modelcontextprotocol.io/) server, see the [`mcp` project](../mcp/README.md) ([`mcp-test` suite](../mcp-test/README.md)).

## API

A GraphQL gateway combines the backend REST services into a single API (see the [`graphql` project](../graphql/README.md) and [`graphql-test` suite](../graphql-test/README.md)).

## Backend

The backend is organized in a variety of services where the only one _actually_ necessary is the one holding recipe data. Each service exposes a REST API which is tested with a different integration testing framework.

- <span id="recipes--see-recipes-recipes-test"></span>[`recipes` project](../recipes/README.md) ([`recipes-test` suite](../recipes-test/README.md))
- <span id="ratings--see-ratings-ratings-test"></span>[`ratings` project](../ratings/README.md) ([`ratings-test` suite](../ratings-test/README.md))
- <span id="images--see-images-images-test"></span>[`images` project](../images/README.md) ([`images-test` suite](../images-test/README.md))
- <span id="inspiration--see-inspirations-inspirations-test"></span>[`inspirations` project](../inspirations/README.md) ([`inspirations-test` suite](../inspirations-test/README.md))
- <span id="tags--see-tags-tags-test"></span>[`tags` project](../tags/README.md) ([`tags-test` suite](../tags-test/README.md))

### Utility services

- <span id="link-extract--see-link-extract-link-extract-test"></span>[`link-extract` project](../link-extract/README.md) ([`link-extract-test` suite](../link-extract-test/README.md))
- <span id="image-inline--see-image-inline-image-inline-test"></span>[`image-inline` project](../image-inline/README.md) ([`image-inline-test` suite](../image-inline-test/README.md))

## Infrastructure

### Search

- <span id="search--see-search-search-test"></span>[`search` project](../search/README.md) ([`search-test` suite](../search-test/README.md))

### Message bus

The [`message-bus` project](../message-bus/README.md) provides shared [NATS JetStream](https://docs.nats.io/nats-concepts/jetstream) infrastructure. GraphQL publishes recipe-change notifications; Search and Browse consume them independently to refresh the search index and invalidate cached HTML. See the [message-bus guide](guides/message-bus.md) for the event contract and delivery guarantees.
