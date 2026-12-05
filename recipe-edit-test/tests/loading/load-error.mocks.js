import { recipeQuery } from "../../mock-validation.js";

export const identityHtml =
  '<header-component auth-role="owner"></header-component>';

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
    operationName: "RecipeById",
    query: recipeQuery,
    variables: { id: "recipe-1" },
    response: {
      data: { recipe: null, inspirationsOnline: true },
      errors: [{ message: "Backend down" }],
    },
  },
];
