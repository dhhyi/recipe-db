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
    users --> support
    users --> graphql
    mcp --> graphql
    graphql <--> search
    graphql --> backend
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
```

## Frontend

Even though the frontend parts have access to a unified GraphQL API, they use different technologies.

### Parts with limited interaction — see [`browse`](../browse/README.md)

### Heavy interaction

Pages for adding and editing recipes and images are implemented as dedicated frontends.

#### Recipe adding and editing — see [`recipes-edit`](../recipes-edit/README.md)

#### Image adding and editing — see [`images-edit`](../images-edit/README.md)

### Style

Consistent styling including shared Web Components, see [`design`](../design/README.md).

### Other frontends

The [`pwa`](../pwa/) project serves the app's progressive web app assets. The [`documentation`](../documentation/) project publishes this site.

### Agent integration

Adding recipes and images from an AI agent via an [MCP](https://modelcontextprotocol.io/) server, see [`mcp`](../mcp/README.md) ([`mcp-test`](../mcp-test/README.md)).

## API

A GraphQL gateway combines the backend REST services into a single API (see [`graphql`](../graphql/README.md) and [`graphql-test`](../graphql-test/README.md)).

### Search — see [`search`](../search/README.md) ([`search-test`](../search-test/))

## Backend

The backend is organized in a variety of services where the only one _actually_ necessary is the one holding recipe data. Each service exposes a REST API which is tested with a different integration testing framework.

### Recipes — see [`recipes`](../recipes/README.md) ([`recipes-test`](../recipes-test/README.md))

### Ratings — see [`ratings`](../ratings/README.md) ([`ratings-test`](../ratings-test/README.md))

### Images — see [`images`](../images/README.md) ([`images-test`](../images-test/README.md))

### Inspiration — see [`inspirations`](../inspirations/README.md) ([`inspirations-test`](../inspirations-test/README.md))

### Tags — see [`tags`](../tags/) ([`tags-test`](../tags-test/))

### Utility services

#### Link extract — see [`link-extract`](../link-extract/README.md) ([`link-extract-test`](../link-extract-test/README.md))

#### Image inline — see [`image-inline`](../image-inline/README.md) ([`image-inline-test`](../image-inline-test/README.md))
