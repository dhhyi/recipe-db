import { readFile } from "node:fs/promises";
import { recipeById } from "./bring-link.helpers.js";

export const visualTags = [
  { category: "CUISINE", name: "Deutsch" },
  { category: "CUISINE", name: "Italienisch" },
  { category: "CUISINE", name: "Mediterran" },
  { category: "DIETARY_STYLE", name: "Vegetarisch" },
  { category: "DIETARY_STYLE", name: "Vegan" },
  { category: "COURSE", name: "Dessert" },
  { category: "COURSE", name: "Suppe" },
  { category: "COURSE", name: "Hauptgericht" },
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
