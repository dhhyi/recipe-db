import {
  defaultCrop,
  graphqlMocks as errorMocks,
  identityHtml,
  imageMocks,
  images,
  source,
} from "./errors.mocks.js";

export { identityHtml, imageMocks, images, source };

const [capabilities, galleryReads] = errorMocks;
const { responses, ...upload } = errorMocks.find(
  (mock) => mock.variables.recipeId === "test-recipe",
);

export const graphqlMocks = [
  capabilities,
  galleryReads,
  {
    ...upload,
    variables: { ...upload.variables, crop: defaultCrop },
    response: responses.at(-1),
  },
];
