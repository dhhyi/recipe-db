import {
  defaultCrop,
  graphqlMocks as errorMocks,
  identityHtml,
  imageMocks,
  images,
  source,
} from "./errors.mocks.js";

export { identityHtml, imageMocks, images, source };

export const returnDocument =
  "<!doctype html><title>Rezept</title><h1>Testrezept</h1>";

const capabilities = errorMocks.find(
  ({ query }) =>
    query.includes("maintenance") && query.includes("myCapabilities"),
);
const { query: recipeQuery, variables: recipeVariables } = errorMocks.find(
  ({ query }) => query.includes('recipe(id: "test-recipe")'),
);
const { query: uploadQuery, variables: uploadVariables } = errorMocks.find(
  ({ query, variables }) =>
    query.includes("addImage") && variables.recipeId === "test-recipe",
);

export const graphqlMocks = [
  capabilities,
  {
    query: recipeQuery,
    variables: recipeVariables,
    response: {
      data: { recipe: { name: "Testrezept", images: [images.existing] } },
    },
  },
  {
    query: uploadQuery,
    variables: { ...uploadVariables, crop: defaultCrop },
    response: {
      errors: [
        {
          // GraphQL rejects an expired or invalid bearer token before execution.
          message: "Invalid credentials",
          extensions: { status: 401, code: "invalid-credentials" },
        },
      ],
    },
  },
];
