import { pngFile } from "../png.js";

export const identityHtml =
  '<header-component auth-role="owner"></header-component>';

export const source = pngFile(800, 450);
export const defaultCrop = { x: 100, y: 0, width: 600, height: 450 };
// Minimum size moved to the bottom-right corner; both drags clamp, so it is viewport-independent.
export const crop = { x: 500, y: 225, width: 300, height: 225 };
const existing = { id: "existing", thumbUrl: "/images/existing-thumb.png" };
const saved = { id: "saved", thumbUrl: "/images/saved-thumb.png" };

export const outage = {
  errors: [
    {
      message: "Invalid crop",
      extensions: {
        code: "invalid-crop",
        status: 400,
        service: "images",
      },
    },
  ],
};

export const graphqlMocks = [
  {
    query: `query {
      maintenance
      myCapabilities { role canManageImages }
    }`,
    variables: {},
    response: {
      data: {
        maintenance: false,
        myCapabilities: { role: "owner", canManageImages: true },
      },
    },
  },
  {
    query: `query {
      recipe(id: "test-recipe") { name images { id thumbUrl } }
    }`,
    variables: {},
    responses: [
      { data: { recipe: { name: "Testrezept", images: [existing] } } },
      { data: { recipe: { name: "Testrezept", images: [saved, existing] } } },
    ],
  },
  {
    query: `query {
      recipe(id: "unknown-recipe") { name images { id thumbUrl } }
    }`,
    variables: {},
    response: { data: { recipe: { name: "Testrezept", images: [existing] } } },
  },
  {
    query: `mutation ($recipeId: ID!, $file: Upload!, $crop: ImageCropInput!) {
      addImage(recipeId: $recipeId, file: $file, crop: $crop) {
        url thumbUrl size width height
      }
    }`,
    variables: {
      recipeId: "unknown-recipe",
      file: {
        name: source.name,
        type: source.mimeType,
        size: source.buffer.length,
      },
      crop: defaultCrop,
    },
    responses: [
      {
        errors: [
          {
            message: "Backend timeout",
            extensions: {
              code: "invalid-crop",
              status: 504,
              service: "images",
              outcome: "unknown",
              errors: [
                {
                  argumentName: "crop",
                  pointer: "/width",
                  detail: "Width was rejected.",
                },
              ],
            },
          },
        ],
      },
      {
        data: {
          addImage: {
            url: "/images/saved.png",
            thumbUrl: "/images/saved-thumb.png",
            size: 1234,
            width: 648,
            height: 486,
          },
        },
      },
    ],
  },
  {
    query: `mutation ($recipeId: ID!, $file: Upload!, $crop: ImageCropInput!) {
      addImage(recipeId: $recipeId, file: $file, crop: $crop) {
        url thumbUrl size width height
      }
    }`,
    variables: {
      recipeId: "test-recipe",
      file: {
        name: source.name,
        type: source.mimeType,
        size: source.buffer.length,
      },
      crop,
    },
    responses: [
      outage,
      {
        data: {
          addImage: {
            url: "/images/saved.png",
            thumbUrl: "/images/saved-thumb.png",
            size: 1234,
            width: 648,
            height: 486,
          },
        },
      },
    ],
  },
];

export const images = { existing, saved };

export const imageMocks = {
  "/images/existing-thumb.png": {
    contentType: "image/png",
    body: pngFile(8, 6).buffer,
  },
  "/images/saved-thumb.png": {
    contentType: "image/png",
    body: pngFile(4, 3).buffer,
  },
};
