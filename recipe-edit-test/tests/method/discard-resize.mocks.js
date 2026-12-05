import { recipeQuery } from "../../mock-validation.js";

export const identityHtml =
  '<header-component auth-role="owner"></header-component>';

export const savedMethod = [
  "Milch langsam erhitzen und einmal aufkochen.",
  "Reis einstreuen und gründlich verrühren.",
  "Bei kleiner Hitze weiterköcheln lassen.",
  "Zwischendurch regelmäßig umrühren.",
  "Zum Schluss mit Zimt abschmecken.",
  "Vor dem Servieren kurz ruhen lassen.",
].join("\n\n");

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
          method: savedMethod,
          inspirations: [],
          ingredients: [],
        },
        inspirationsOnline: true,
      },
    },
  },
];
