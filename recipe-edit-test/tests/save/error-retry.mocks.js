import { recipeQuery, updateRecipe } from "../../mock-validation.js";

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
  {
    operationName: "UpdateRecipe",
    query: updateRecipe,
    variables: {
      id: "recipe-1",
      input: { name: "Soup updated", method: "Mix", ingredients: [] },
    },
    responses: [
      {
        data: { updateRecipe: null },
        errors: [
          {
            message: "Server validation failed",
            extensions: { code: "invalid-input" },
          },
        ],
      },
      {
        data: {
          updateRecipe: {
            id: "recipe-1",
            name: "Soup updated",
            method: "Mix",
            ingredients: [],
            inspirations: [],
          },
        },
      },
    ],
  },
];
