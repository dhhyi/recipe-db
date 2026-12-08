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
            errors: [
              {
                argumentName: "value",
                pointer: "/name",
                detail: "Name must not be empty.",
              },
            ],
          },
        },
      ],
    },
  },
  {
    operationName: "UpdateRecipe",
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
              {
                argumentName: "value",
                pointer: "/legacy",
                detail: "Unknown property.",
              },
              {
                argumentName: "value",
                pointer: "/other",
                detail: "Unknown property.",
              },
              {
                argumentName: "value",
                pointer: "/name",
                detail: "Name must not be empty.",
              },
            ],
          },
        },
      ],
    },
  },
  {
    operationName: "UpdateRecipe",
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
