import { readFile } from "node:fs/promises";
import { recipeById } from "./bring-link.helpers.js";
import { controls, identity } from "./degraded.helpers.js";
import { detailFragments } from "./detail-mocks.js";
import { tagCategory } from "./tag-category-mocks.js";

export const visualTags = [
  { category: tagCategory("cuisine"), name: "Deutsch" },
  { category: tagCategory("cuisine"), name: "Italienisch" },
  { category: tagCategory("cuisine"), name: "Mediterran" },
  { category: tagCategory("dietary-style"), name: "Vegetarisch" },
  { category: tagCategory("dietary-style"), name: "Vegan" },
  { category: tagCategory("course"), name: "Dessert" },
  { category: tagCategory("course"), name: "Suppe" },
  { category: tagCategory("course"), name: "Hauptgericht" },
].map((tag, index) => ({ id: `visual-tag-${index}`, ...tag }));

// Preserve the seeded E2E fixtures and processed image pixels.
const tagIndices = [
  [2, 4, 7],
  [0, 1, 2, 4, 5, 6, 7],
  [0, 5],
  [0, 1, 2, 3, 4, 5, 6, 7],
  [1, 2, 3, 4, 6, 7],
  [0, 1, 2, 3, 4, 5],
  [3, 5, 6],
  [0, 1, 2, 3, 6],
  [],
  [1, 4],
  [3, 6, 7],
  [1, 2, 3, 4, 5, 7],
];
const thumbnails = await Promise.all(
  ["milchreis", "image-b"].map(async (name) => {
    const bytes = await readFile(
      new URL(`./assets/${name}-thumb.png`, import.meta.url),
    );
    return `data:image/png;base64,${bytes.toString("base64")}`;
  }),
);
export const visualImages = await Promise.all(
  ["milchreis", "image-b"].map(async (name, index) => {
    const bytes = await readFile(
      new URL(`./assets/${name}.png`, import.meta.url),
    );
    return {
      url: `data:image/png;base64,${bytes.toString("base64")}`,
      thumbUrl: thumbnails[index],
    };
  }),
);
export const visualRecipes = tagIndices.map((assigned, index) => {
  const id = `overview-${index + 1}`;
  const url = thumbnails[index % 2];
  return {
    id,
    name:
      index === 0
        ? "E2E Milchreis"
        : `E2E Milchreis ${String(index + 1).padStart(2, "0")}`,
    tags: assigned.map((index) => visualTags[index]),
    image: { url, thumbUrl: url },
    rating: { recipeId: id, average: 0, count: 0 },
  };
});

export function visualRecipeById(id) {
  const recipe = recipeById(id, []);
  Object.assign(recipe.response.data.recipe, visualRecipes[0], {
    id,
    method:
      "Milchreis und Milch langsam aufkochen.\n\nUnter Rühren garen und mit Salz abschmecken.",
    ingredients: [
      { amount: "200", unit: "g", name: "Milchreis", optional: null },
      { amount: "500", unit: "ml", name: "Milch", optional: null },
      { amount: null, unit: null, name: "Salz", optional: null },
      { amount: null, unit: null, name: "Zimt", optional: true },
    ],
    image: visualImages[0],
    images: [{ id: "visual-image", url: visualImages[0].url }],
    rating: { recipeId: id, average: 0, count: 0 },
  });
  return recipe;
}

export function visualDetailFragments(
  id,
  role,
  rating = { average: 0, count: 0, myRating: null },
) {
  const canRate = role !== "anonymous";
  const aggregate = {
    recipeId: id,
    average: rating.average,
    count: rating.count,
  };
  const fragments = detailFragments(id);
  fragments[0].response.data.myCapabilities = {
    role,
    canManageRecipes: role === "owner",
  };
  fragments[0].response.data.recipe.tags = visualRecipes[0].tags;
  fragments[1] = controls(role, true);
  fragments[1].response.data.imagesOnline = true;
  fragments[2].response.data.myCapabilities = { role, canRate };
  fragments[2].response.data.rating = aggregate;
  return [
    identity(role),
    ...fragments,
    ...(canRate
      ? [
          {
            operationName: "RecipeRating",
            variables: { id },
            response: {
              data: {
                myCapabilities: { role, canRate },
                recipe: {
                  id,
                  rating: { ...aggregate, myRating: rating.myRating },
                },
              },
            },
          },
        ]
      : []),
  ];
}
