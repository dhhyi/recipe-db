export const identityHtml =
  '<header-component auth-role="owner"></header-component>';

const method = Array(40).fill("Mix").join("\n");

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
          method,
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
      input: { name: "Soup updated", method, ingredients: [] },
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
            method,
            ingredients: [],
            inspirations: [],
          },
        },
      },
    ],
  },
];

export const longErrorMocks = graphqlMocks.map((mock) =>
  mock.operationName === "UpdateRecipe"
    ? {
        ...mock,
        responses: [
          {
            data: { updateRecipe: null },
            errors: [
              {
                message: "Server validation failed. ".repeat(80),
                extensions: { code: "invalid-input" },
              },
            ],
          },
        ],
      }
    : mock,
);
