---
publish: true
eleventyNavigation:
  key: mcp
  parent: "Projects: API & Infrastructure"
---

# `mcp`

Exposes a stateless [MCP](https://modelcontextprotocol.io/) server over Streamable HTTP at `/mcp` so agents can read, search and manage recipe data. Implemented in C#/[.NET](https://dotnet.microsoft.com/) with the official [ModelContextProtocol SDK](https://github.com/modelcontextprotocol/csharp-sdk), it calls the GraphQL gateway through a [StrawberryShake](https://chillicream.com/docs/strawberryshake)-generated client.

## Tools

| Tool | Purpose |
| --- | --- |
| `get_recipe_schema` | Discover the current recipe creation and update JSON schemas. |
| `add_recipe` | Create a recipe from validated JSON. |
| `list_recipes` | List recipe IDs and names. |
| `get_recipe` | Read full recipe details, with errors for unavailable optional data. |
| `change_recipe` | Patch only the supplied recipe fields. |
| `search_recipes` | Search indexed recipes with pagination. |
| `get_search_schema` | Discover the live search index fields and capabilities. |
| `search_recipes_advanced` | Search with flat options and optional rating/tag enrichment. |
| `list_tag_categories` | List tag categories, including empty categories. |
| `list_tags` | List the current tag inventory, optionally filtered by category. |
| `create_tag` | Create a tag in a category. |
| `delete_tag` | Delete an unused tag. |
| `change_recipe_tags` | Atomically add and/or remove a recipe's tag assignments. |
| `add_recipe_image` | Import an image from a direct public HTTP(S) URL as the new default. |
| `delete_recipe_image` | Delete an image by stable ID. |
| `reorder_recipe_images` | Set the complete image order using stable IDs; the first is the default. |
| `add_rating` | Rate an existing recipe. |

There is intentionally no tool for deleting recipes. Tool descriptions and advertised argument schemas provide detailed usage, including image-import requirements. Every call is validated against its argument schema; recipe JSON is also validated against the current schema returned by `get_recipe_schema`.

## Related documents

- [Project overview](../docs/projects.md)
- [`graphql` project](../graphql/README.md)
- [`mcp-test` suite](../mcp-test/README.md)
- [MCP configured-token access](../docs/browser-authentication.md#mcp-configured-token-access)
- [Search and indexing guide](../docs/guides/search.md)
- [Image handling](../docs/guides/image-handling.md)
