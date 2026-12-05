import { recipeQuery } from "../../mock-validation.js";

export const identityHtml =
  '<header-component auth-role="owner"></header-component>';

export const returnDocument =
  "<!doctype html><title>Return destination</title>";

export const graphqlMocks = [
  {
    operationName: "MyCapabilities",
    query: `query MyCapabilities {
      maintenance
      myCapabilities {
        role
        canManageRecipes
      }
    }`,
    variables: {},
    response: {
      data: {
        maintenance: false,
        myCapabilities: { role: "owner", canManageRecipes: true },
      },
    },
  },
  {
    operationName: "ServiceOnline",
    query: `query ServiceOnline {
      inspirationsOnline: isServiceOnline(name: "inspirations")
    }`,
    variables: {},
    response: { data: { inspirationsOnline: false } },
  },
  {
    operationName: "RecipeById",
    query: recipeQuery,
    variables: { id: "recipe-1" },
    response: {
      data: {
        recipe: {
          id: "recipe-1",
          name: "Soup",
          method: "Mix",
          inspirations: [],
          ingredients: [],
        },
        inspirationsOnline: false,
      },
    },
  },
];
