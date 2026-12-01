import { test as base, expect } from "@playwright/test";
import { readFile } from "node:fs/promises";
import { createAuthIdentity } from "./auth-contexts.js";

export { expect };

export async function graphql(
  request,
  query,
  variables = {},
  context = "GraphQL request",
) {
  const response = await request.post("/graphql", {
    data: { query, variables },
  });
  const body = await response.text();
  expect(
    response.ok(),
    `${context} failed with HTTP ${response.status()}: ${body}`,
  ).toBeTruthy();
  const result = JSON.parse(body);
  expect(result.errors, `${context} returned GraphQL errors`).toBeUndefined();
  return result.data;
}

export async function withIgnoredServices(request, names, use) {
  const set = async (names) => {
    const data = await graphql(
      request,
      "mutation($names: [String!]!) { setIgnoredServices(names: $names) }",
      { names },
      "Set ignored services",
    );
    expect(data.setIgnoredServices).toEqual([...new Set(names)]);
  };
  try {
    await set(names);
    await use();
  } finally {
    await set([]);
  }
}

async function resetRestService(request, service) {
  const response = await request.delete(`${process.env.REST_API}/${service}`);
  const body = await response.text();
  expect(response.status(), `Reset ${service} failed: ${body}`).toBe(204);
}

async function resetApplicationData(request) {
  const { recipes } = await graphql(request, "query { recipes { id } }");
  for (const { id } of recipes) {
    await graphql(request, "mutation($id: ID!) { deleteRecipe(id: $id) }", {
      id,
    });
  }
  for (const service of ["ratings", "images", "inspirations", "tags"]) {
    await resetRestService(request, service);
  }
  await expect
    .poll(
      async () => {
        const { recipes } = await graphql(request, "query { recipes { id } }");
        return recipes.map((recipe) => recipe.id);
      },
      {
        message: "Application recipes are empty after the E2E reset",
        timeout: 30_000,
      },
    )
    .toEqual([]);
  await expect
    .poll(
      async () => {
        const { searchRecipes } = await graphql(
          request,
          'query { searchRecipes(options: { q: "*" }) { found } }',
        );
        return searchRecipes.found;
      },
      {
        message: "Deleted recipes are removed from search",
        timeout: 30_000,
      },
    )
    .toBe(0);
}

export async function waitForRecipeIndexed(request, id) {
  await expect
    .poll(
      async () => {
        const response = await request.post("/graphql", {
          data: {
            query:
              "query($options: JSON!) { searchRecipes(options: $options) { recipes { id } } }",
            variables: {
              options: { q: "*", filter_by: `id:=${id}`, per_page: 1 },
            },
          },
        });
        if (!response.ok()) return [];
        const result = await response.json();
        if (result.errors) return [];
        return (
          result.data?.searchRecipes?.recipes?.map((recipe) => recipe.id) ?? []
        );
      },
      {
        message: `Recipe ${id} converges in search`,
        timeout: 60_000,
      },
    )
    .toEqual([id]);
}

export async function waitForRecipePageText(request, id, text) {
  await expect
    .poll(
      async () => {
        const response = await request.get(`/recipe/${id}`);
        return response.ok() && (await response.text()).includes(text);
      },
      {
        message: `Recipe page ${id} converges to "${text}"`,
        timeout: 15_000,
      },
    )
    .toBe(true);
}

export async function waitForRecipePageHeading(request, id, name) {
  await expect
    .poll(
      async () => {
        const response = await request.get(`/recipe/${id}`);
        return (
          response.ok() &&
          (await response.text()).includes(`<h1 itemprop="name">${name}</h1>`)
        );
      },
      {
        message: `Recipe page ${id} heading converges to "${name}"`,
        timeout: 15_000,
      },
    )
    .toBe(true);
}

export async function waitForImageDecoded(image) {
  await expect
    .poll(
      () => image.evaluate((element) => element.decode().then(() => true)),
      {
        message: `Image ${await image.getAttribute("src")} decodes successfully`,
        timeout: 15_000,
      },
    )
    .toBe(true);
}

async function createRecipe(request, name) {
  const { createRecipe: recipe } = await graphql(
    request,
    "mutation($value: RecipeInput!) { createRecipe(value: $value) { id name } }",
    {
      value: {
        name,
        ingredients: [
          { amount: "200", unit: "g", name: "Milchreis" },
          { amount: "500", unit: "ml", name: "Milch" },
          { name: "Salz" },
          { name: "Zimt", optional: true },
        ],
        method:
          "Milchreis und Milch langsam aufkochen.\n\nUnter Rühren garen und mit Salz abschmecken.",
      },
    },
    `Seed recipe "${name}"`,
  );
  expect(recipe, `Recipe ${name} was created`).toMatchObject({
    id: expect.any(String),
    name,
  });
  return recipe;
}

export async function uploadImage(
  request,
  recipe,
  filename,
  { buffer, mimeType = "image/png", crop = null } = {},
) {
  const image =
    buffer ??
    (await readFile(new URL(`./assets/${filename}`, import.meta.url)));
  const response = await request.post("/graphql", {
    headers: { "apollo-require-preflight": "true" },
    multipart: {
      operations: JSON.stringify({
        query:
          "mutation($id: ID!, $file: Upload!, $crop: ImageCropInput) { addImage(recipeId: $id, file: $file, crop: $crop) { id url thumbUrl size width height } }",
        variables: { id: recipe.id, file: null, crop },
      }),
      map: JSON.stringify({ 0: ["variables.file"] }),
      0: {
        name: filename,
        mimeType,
        buffer: image,
      },
    },
  });
  const body = await response.text();
  expect(
    response.ok(),
    `Image seed for ${recipe.name} failed: ${body}`,
  ).toBeTruthy();
  const result = JSON.parse(body);
  expect(
    result.errors,
    `Image seed for ${recipe.name} returned GraphQL errors`,
  ).toBeUndefined();
  expect(
    result.data?.addImage,
    `Image seed for ${recipe.name} returned no metadata`,
  ).toMatchObject({
    url: expect.any(String),
    size: expect.any(Number),
    width: expect.any(Number),
    height: expect.any(Number),
  });
  return result.data.addImage;
}

const visualTagCatalog = [
  { category: "cuisine", name: "Deutsch" },
  { category: "cuisine", name: "Italienisch" },
  { category: "cuisine", name: "Mediterran" },
  { category: "dietary-style", name: "Vegetarisch" },
  { category: "dietary-style", name: "Vegan" },
  { category: "course", name: "Dessert" },
  { category: "course", name: "Suppe" },
  { category: "course", name: "Hauptgericht" },
];

const visualTagSeed = 0x5eed1234;

function seededRandom(seed) {
  let state = seed >>> 0;
  return () => {
    state += 0x6d2b79f5;
    let value = state;
    value = Math.imul(value ^ (value >>> 15), value | 1);
    value ^= value + Math.imul(value ^ (value >>> 7), value | 61);
    return ((value ^ (value >>> 14)) >>> 0) / 4294967296;
  };
}

async function seedRandomRecipeTags(request, recipes) {
  const { tags: inventory } = await graphql(
    request,
    "query { tags { id category { id } name } }",
    {},
    "Load visual tag inventory",
  );
  const knownTags = new Map(
    inventory.map((tag) => [JSON.stringify([tag.category.id, tag.name]), tag]),
  );
  const tags = [];
  for (const { category, name } of visualTagCatalog) {
    const key = JSON.stringify([category, name]);
    let tag = knownTags.get(key);
    if (!tag) {
      const { createTag } = await graphql(
        request,
        "mutation($category: ID!, $name: String!) { createTag(category: $category, name: $name) { id category { id } name } }",
        { category, name },
        `Create visual tag "${name}"`,
      );
      expect(createTag).toMatchObject({
        id: expect.any(String),
        category: { id: category },
        name,
      });
      tag = createTag;
    }
    tags.push(tag);
  }

  const random = seededRandom(visualTagSeed);
  for (const recipe of recipes) {
    const count = Math.floor(random() * (tags.length + 1));
    const shuffledTags = [...tags];
    for (let index = shuffledTags.length - 1; index > 0; index -= 1) {
      const otherIndex = Math.floor(random() * (index + 1));
      [shuffledTags[index], shuffledTags[otherIndex]] = [
        shuffledTags[otherIndex],
        shuffledTags[index],
      ];
    }
    const addTagIds = shuffledTags.slice(0, count).map((tag) => tag.id);
    await graphql(
      request,
      "mutation($recipeId: ID!, $tagIds: [ID!]!) { changeRecipeTags(recipeId: $recipeId, addTagIds: $tagIds) { id } }",
      { recipeId: recipe.id, tagIds: addTagIds },
      `Assign visual tags to "${recipe.name}"`,
    );
  }
}

function disableViewTransitions() {
  document.startViewTransition = undefined;
}

export const test = base.extend({
  viewTransitions: [false, { option: true }],
  configureViewTransitions: [
    async ({ context, viewTransitions }, use) => {
      if (!viewTransitions) {
        await context.addInitScript(disableViewTransitions);
      }
      await use();
    },
    { auto: true },
  ],
  authContexts: async (
    {
      browser,
      contextOptions,
      viewport,
      userAgent,
      deviceScaleFactor,
      isMobile,
      hasTouch,
      locale,
      timezoneId,
      colorScheme,
      reducedMotion,
      viewTransitions,
    },
    use,
  ) => {
    let tokens;
    try {
      const source =
        process.env.E2E_AUTH_TOKENS ??
        (await readFile(
          new URL("../.secrets/auth-tokens.json", import.meta.url),
          "utf8",
        ));
      tokens = JSON.parse(source);
    } catch {
      throw new Error(
        "E2E auth tokens are missing or invalid; run mise run create-auth-test-fixture.",
      );
    }
    if (
      !["owner", "memberOne", "memberTwo"].every(
        (identity) =>
          typeof tokens[identity] === "string" && tokens[identity].length > 0,
      )
    ) {
      throw new Error(
        "E2E auth tokens are missing or invalid; run mise run create-auth-test-fixture.",
      );
    }

    const contexts = [];
    const baseURL = process.env.BASE_URL || "http://traefik";
    const identitiesByAuthorization = new Map(
      Object.entries(tokens).map(([identity, token]) => [
        "Bearer " + token,
        identity,
      ]),
    );
    const createIdentity = (
      identity,
      origin = baseURL,
      contextOverrides = {},
    ) =>
      createAuthIdentity(browser, identity, tokens[identity], origin, {
        ...contextOptions,
        viewport,
        userAgent,
        deviceScaleFactor,
        isMobile,
        hasTouch,
        locale,
        timezoneId,
        colorScheme,
        reducedMotion,
        ...contextOverrides,
        baseURL: origin,
      }).then(async (context) => {
        contexts.push(context);
        if (!viewTransitions) {
          await context.browserContext.addInitScript(disableViewTransitions);
        }
        return context;
      });
    await use({
      anonymous: (origin = baseURL, contextOverrides = {}) =>
        createIdentity("anonymous", origin, contextOverrides),
      memberOne: (origin = baseURL, contextOverrides = {}) =>
        createIdentity("memberOne", origin, contextOverrides),
      memberTwo: (origin = baseURL, contextOverrides = {}) =>
        createIdentity("memberTwo", origin, contextOverrides),
      owner: (origin = baseURL, contextOverrides = {}) =>
        createIdentity("owner", origin, contextOverrides),
      authorizationHeader: (identity) =>
        tokens[identity] ? "Bearer " + tokens[identity] : undefined,
      identifyAuthorization: (authorization) =>
        authorization == null
          ? null
          : (identitiesByAuthorization.get(authorization) ?? "unknown"),
    });
    await Promise.all(contexts.map((context) => context.close()));
  },
  ownerIdentity: async ({ authContexts }, use) => {
    await use(await authContexts.owner());
  },
  request: async ({ ownerIdentity }, use) => {
    await use(ownerIdentity.api);
  },
  resetApplicationData: [
    async ({ request }, use) => {
      await withIgnoredServices(request, [], async () => {
        await resetApplicationData(request);
        await use();
      });
    },
    { auto: true },
  ],
  basicRecipe: async ({ request }, use) => {
    await use(await createRecipe(request, "E2E Milchreis"));
  },
  recipeWithImage: async ({ request, basicRecipe }, use) => {
    await uploadImage(request, basicRecipe, "milchreis.png");
    await use(basicRecipe);
  },
  multiImageRecipe: async ({ request, basicRecipe }, use) => {
    const older = await uploadImage(request, basicRecipe, "milchreis.png");
    const newer = await uploadImage(request, basicRecipe, "image-b.png");
    await use({ ...basicRecipe, images: [newer, older] });
  },
  recipeWithoutImage: async ({ basicRecipe }, use) => {
    await use(basicRecipe);
  },
  overviewRecipes: async ({ request }, use) => {
    const recipes = [];
    for (let index = 1; index <= 12; index++) {
      const recipe = await createRecipe(
        request,
        index === 1
          ? "E2E Milchreis"
          : `E2E Milchreis ${String(index).padStart(2, "0")}`,
      );
      await uploadImage(
        request,
        recipe,
        index % 2 === 0 ? "image-b.png" : "milchreis.png",
      );
      recipes.push(recipe);
    }
    await seedRandomRecipeTags(request, recipes);
    for (const recipe of recipes) {
      await waitForRecipeIndexed(request, recipe.id);
    }
    await use(recipes);
  },
  degradedRecipes: async ({ request, overviewRecipes }, use) => {
    await withIgnoredServices(
      request,
      [
        "search",
        "ratings",
        "inspirations",
        "images",
        "tags",
        "image-inline",
        "link-extract",
      ],
      () => use(overviewRecipes),
    );
  },
  taggedDemoRecipe: async ({ request, demoRecipe }, use) => {
    await seedRandomRecipeTags(request, [demoRecipe]);
    await use(demoRecipe);
  },
  relatedDemoRecipes: async ({ request, taggedDemoRecipe }, use) => {
    const { recipe: source } = await graphql(
      request,
      "query($id: ID!) { recipe(id: $id) { tags { id } } }",
      { id: taggedDemoRecipe.id },
    );
    expect(source.tags).toHaveLength(3);
    const matches = [];
    for (let index = 1; index <= 5; index += 1) {
      matches.push(await createRecipe(request, `E2E Milchreis ${index}`));
    }
    // Equal tag scores use UUID order; assign visual content in that order.
    matches.sort((left, right) => left.id.localeCompare(right.id));
    const names = [
      "E2E Milchreis mit Zimt",
      "E2E Milchreis mit Beeren",
      "E2E Milchreis mit Apfel",
      "E2E Milchreis mit Vanille",
      "E2E Milchreis mit Kirschen",
    ];
    for (const [index, recipe] of matches.entries()) {
      recipe.name = names[index];
      await graphql(
        request,
        "mutation($id: ID!, $value: RecipeInput!) { updateRecipe(id: $id, value: $value) { id } }",
        { id: recipe.id, value: { name: recipe.name } },
      );
      await uploadImage(
        request,
        recipe,
        index % 2 === 0 ? "milchreis.png" : "image-b.png",
      );
      await graphql(
        request,
        "mutation($id: ID!, $tags: [ID!]!) { changeRecipeTags(recipeId: $id, addTagIds: $tags) { id } }",
        { id: recipe.id, tags: source.tags.map((tag) => tag.id) },
      );
      await waitForRecipeIndexed(request, recipe.id);
    }
    await expect
      .poll(
        async () => {
          const { similarRecipeIds } = await graphql(
            request,
            "query($id: ID!) { similarRecipeIds(recipeId: $id) }",
            { id: taggedDemoRecipe.id },
          );
          return similarRecipeIds;
        },
        { message: "Five related visual recipes converge", timeout: 60_000 },
      )
      .toEqual(matches.map((recipe) => recipe.id));
    await use({ source: taggedDemoRecipe, matches });
  },
  searchRecipes: async ({ request }, use) => {
    const recipes = [];
    for (let index = 1; index <= 25; index++) {
      recipes.push(
        await createRecipe(
          request,
          `E2E Suchrezept ${String(index).padStart(2, "0")}`,
        ),
      );
    }
    for (const recipe of recipes) {
      await waitForRecipeIndexed(request, recipe.id);
    }
    await use(recipes);
  },
  demoRecipe: async ({ recipeWithImage }, use) => {
    await use(recipeWithImage);
  },
});
