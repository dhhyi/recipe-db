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
- [API](#api)
- [Backend](#backend)
- [Infrastructure](#infrastructure)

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
        search["Search"]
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
    subgraph infrastructure["Infrastructure"]
        messageBus["Message bus (NATS JetStream)"]
    end
    users --> support
    users --> graphql
    mcp --> graphql
    graphql <--> search
    graphql --> backend
    graphql -. publishes .-> messageBus
    messageBus -. notifications .-> search
    messageBus -. notifications .-> browse
    click browse "../browse/README.md" "Browse"
    click recipesEdit "../recipes-edit/README.md" "Recipe editor"
    click imagesEdit "../images-edit/README.md" "Image editor"
    click design "../design/README.md" "Design"
    click mcp "../mcp/README.md" "MCP"
    click pwa "../pwa/" "PWA"
    click documentation "../documentation/" "Documentation"
    click graphql "../graphql/README.md" "GraphQL"
    click recipes "../recipes/README.md" "Recipes"
    click ratings "../ratings/README.md" "Ratings"
    click images "../images/README.md" "Images"
    click inspirations "../inspirations/README.md" "Inspirations"
    click tags "../tags/" "Tags"
    click search "../search/README.md" "Search"
    click linkExtract "../link-extract/README.md" "Link extract"
    click imageInline "../image-inline/README.md" "Image inline"
    click messageBus "../message-bus/README.md" "Message bus"
```

## Frontend

Even though the frontend parts have access to a unified GraphQL API, they use different technologies.

<div id="parts-with-limited-interaction--see-browse"></div>

### Parts with limited interaction — see the [`browse` project](../browse/README.md)

### Heavy interaction

Pages for adding and editing recipes and images are implemented as dedicated frontends.

<div id="recipe-adding-and-editing--see-recipes-edit"></div>

#### Recipe adding and editing — see the [`recipes-edit` project](../recipes-edit/README.md)

<div id="image-adding-and-editing--see-images-edit"></div>

#### Image adding and editing — see the [`images-edit` project](../images-edit/README.md)

### Style

Consistent styling including shared Web Components, see the [`design` project](../design/README.md).

### Other frontends

The [`pwa` project](../pwa/) serves the app's progressive web app assets. The [`documentation` project](../documentation/) publishes this site.

### Agent integration

Adding recipes and images from an AI agent via an [MCP](https://modelcontextprotocol.io/) server, see the [`mcp` project](../mcp/README.md) ([`mcp-test` suite](../mcp-test/README.md)).

## API

A GraphQL gateway combines the backend REST services into a single API (see the [`graphql` project](../graphql/README.md) and [`graphql-test` suite](../graphql-test/README.md)).

<div id="search--see-search-search-test"></div>

### Search — see the [`search` project](../search/README.md) ([`search-test` suite](../search-test/))

## Backend

The backend is organized in a variety of services where the only one _actually_ necessary is the one holding recipe data. Each service exposes a REST API which is tested with a different integration testing framework.

<div id="recipes--see-recipes-recipes-test"></div>

### Recipes — see the [`recipes` project](../recipes/README.md) ([`recipes-test` suite](../recipes-test/README.md))

<div id="ratings--see-ratings-ratings-test"></div>

### Ratings — see the [`ratings` project](../ratings/README.md) ([`ratings-test` suite](../ratings-test/README.md))

<div id="images--see-images-images-test"></div>

### Images — see the [`images` project](../images/README.md) ([`images-test` suite](../images-test/README.md))

<div id="inspiration--see-inspirations-inspirations-test"></div>

### Inspiration — see the [`inspirations` project](../inspirations/README.md) ([`inspirations-test` suite](../inspirations-test/README.md))

<div id="tags--see-tags-tags-test"></div>

### Tags — see the [`tags` project](../tags/) ([`tags-test` suite](../tags-test/))

### Utility services

<div id="link-extract--see-link-extract-link-extract-test"></div>

#### Link extract — see the [`link-extract` project](../link-extract/README.md) ([`link-extract-test` suite](../link-extract-test/README.md))

<div id="image-inline--see-image-inline-image-inline-test"></div>

#### Image inline — see the [`image-inline` project](../image-inline/README.md) ([`image-inline-test` suite](../image-inline-test/README.md))

## Infrastructure

The [`message-bus` project](../message-bus/README.md) provides shared [NATS JetStream](https://docs.nats.io/nats-concepts/jetstream) infrastructure. GraphQL publishes recipe-change notifications; Search and Browse consume them independently to refresh the search index and invalidate cached HTML. See the [message-bus guide](guides/message-bus.md) for the event contract and delivery guarantees.
