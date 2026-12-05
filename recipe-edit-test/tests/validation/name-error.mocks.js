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
      input: { name: "", method: "Mix", ingredients: [] },
    },
    response: {
      data: { updateRecipe: null },
      errors: [
        {
          message: "Recipe validation failed.",
          extensions: {
            code: "schema-validation-failed",
            status: 422,
            errors: [{ pointer: "/name", detail: "Name must not be empty." }],
          },
        },
      ],
    },
  },
  {
    operationName: "UpdateRecipe",
    query: updateRecipe,
    variables: {
      id: "recipe-1",
      input: { name: "", method: "Stir", ingredients: [] },
    },
    response: {
      data: { updateRecipe: null },
      errors: [
        {
          message: "Recipe validation failed.",
          extensions: {
            code: "schema-validation-failed",
            status: 422,
            errors: [
              { pointer: "/name", detail: "Name must not be empty." },
              { pointer: "/legacy", detail: "Unknown property." },
              { pointer: "/other", detail: "Unknown property." },
            ],
          },
        },
      ],
    },
  },
  {
    operationName: "UpdateRecipe",
    query: updateRecipe,
    variables: {
      id: "recipe-1",
      input: { name: "Soup corrected", method: "Mix", ingredients: [] },
    },
    response: {
      data: {
        updateRecipe: {
          id: "recipe-1",
          name: "Soup corrected",
          method: "Mix",
          ingredients: [],
          inspirations: [],
        },
      },
    },
  },
];
