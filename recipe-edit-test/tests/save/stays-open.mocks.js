import {
  createRecipe,
  recipeQuery,
  updateRecipe,
} from "../../mock-validation.js";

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
    operationName: "ServiceOnline",
    query: `query ServiceOnline {
      inspirationsOnline: isServiceOnline(name: "inspirations")
    }`,
    variables: {},
    response: { data: { inspirationsOnline: true } },
  },
  {
    operationName: "CreateRecipe",
    query: createRecipe,
    variables: {
      input: {
        name: "  Soup created  ",
        method: null,
        ingredients: [],
        inspirations: [],
      },
    },
    response: {
      data: {
        createRecipe: {
          id: "recipe-2",
          name: "Soup created",
          method: null,
          ingredients: [],
          inspirations: [],
        },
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
          ingredients: [
            { amount: "200", unit: "g", name: "Salt", optional: false },
          ],
        },
        inspirationsOnline: true,
      },
    },
  },
  {
    operationName: "UpdateRecipe",
    query: updateRecipe,
    variables: {
      id: "recipe-1",
      input: {
        name: "  Soup updated  ",
        method: "Mix",
        ingredients: [
          { amount: "200", unit: "g", name: "Fine salt", optional: false },
        ],
        inspirations: [],
      },
    },
    responses: [
      {
        data: {
          updateRecipe: {
            id: "recipe-1",
            name: "Soup updated",
            method: "Mix",
            ingredients: [
              { amount: "200", unit: "g", name: "Fine salt", optional: false },
            ],
            inspirations: [],
          },
        },
      },
    ],
  },
];
