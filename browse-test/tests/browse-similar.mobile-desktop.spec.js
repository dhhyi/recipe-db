import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { detailFragments, recipeInspirations } from "./detail-mocks.js";
import { tagCategories } from "./tag-category-mocks.js";

function browseIdentity() {
  return {
    operationName: "BrowseIdentity",
    variables: {},
    response: {
      data: {
        maintenance: false,
        myCapabilities: { role: "anonymous" },
        myEmail: null,
      },
    },
  };
}

function recipeById(id, name = "Mock recipe") {
  return {
    operationName: "RecipeById",
    variables: { id },
    response: {
      data: {
        tagCategories,
        recipe: {
          id,
          name,
          updatedAt: "2026-01-01T00:00:00Z",
          method: Array(30).fill("Mock method.").join("\n\n"),
          tags: [],
          image: null,
          images: [],
          ingredients: [],
          rating: { recipeId: id, average: 0, count: 0 },
        },
      },
    },
  };
}

function similarCard(id, name = `Mock similar ${id}`) {
  return {
    operationName: "SimilarRecipeCard",
    variables: { id },
    response: {
      data: {
        recipe: {
          id,
          name,
          tags: [],
          image: null,
          rating: { recipeId: id, average: 0, count: 0 },
        },
      },
    },
  };
}

const cards = (page) =>
  page.locator("#similar-recipes recipe-tile-component[data-recipe-id]");
const cardIds = (page) =>
  cards(page).evaluateAll((elements) =>
    elements.map((element) => element.dataset.recipeId),
  );
const remainingIds = (page) =>
  page
    .locator("#similar-recipes input[name='remainingId']")
    .evaluateAll((elements) => elements.map((element) => element.value));

function similarResults(sourceId, ids) {
  return [
    {
      operationName: "SimilarRecipeIds",
      variables: { recipeId: sourceId },
      response: { data: { similarRecipeIds: ids } },
    },
    ...ids.map((id) => similarCard(id)),
  ];
}

async function loadSimilar(page, id, name, navigate) {
  const response = page.waitForResponse(
    (result) => new URL(result.url()).pathname === `/recipe/${id}/similar`,
  );
  await navigate();
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(name);
  await expect(page.locator(".htmx-settling")).toHaveCount(0);
  await page.evaluate(() =>
    window.scrollTo(0, document.documentElement.scrollHeight),
  );
  expect((await response).ok()).toBeTruthy();
}

test("lazy similarity loads and appends cards only on explicit actions", async ({
  page,
  graphqlMocks,
}) => {
  const sourceId = randomUUID();
  const ids = Array.from({ length: 11 }, () => randomUUID());
  await graphqlMocks.add([
    browseIdentity(),
    ...detailFragments(sourceId),
    recipeInspirations(sourceId),
    recipeById(sourceId, "Mock similar source"),
    {
      operationName: "SimilarRecipeIds",
      variables: { recipeId: sourceId },
      response: { data: { similarRecipeIds: ids } },
    },
    ...ids.map((id) => similarCard(id)),
  ]);

  const initialRequests = [];
  const appendRequests = [];
  let releaseInitial;
  const initialGate = new Promise((resolve) => {
    releaseInitial = resolve;
  });
  page.on("request", (request) => {
    if (
      new URL(request.url()).pathname === `/recipe/${sourceId}/similar/more`
    ) {
      appendRequests.push(request);
    }
  });
  await page.route(`**/recipe/${sourceId}/similar`, async (route) => {
    initialRequests.push(route.request());
    await initialGate;
    await route.fallback();
  });
  try {
    await page.goto(`/recipe/${sourceId}`);
    const section = page.locator("#similar-recipes");
    await expect(section).toHaveAttribute("hx-trigger", "intersect once");
    expect((await section.boundingBox()).y).toBeGreaterThan(
      page.viewportSize().height,
    );
    expect(initialRequests).toHaveLength(0);
    await page.evaluate(() =>
      window.scrollTo(0, document.documentElement.scrollHeight),
    );
    await expect.poll(() => initialRequests.length).toBe(1);
    expect(initialRequests[0].headers()["hx-request"]).toBe("true");
    await expect(cards(page)).toHaveCount(0);
    const response = page.waitForResponse(
      (result) =>
        new URL(result.url()).pathname === `/recipe/${sourceId}/similar`,
    );
    releaseInitial();
    expect((await response).headers()["cache-control"]).toContain("no-store");
    await expect(cards(page)).toHaveCount(3);
    expect(await cardIds(page)).toEqual(ids.slice(0, 3));
    expect(await remainingIds(page)).toEqual(ids.slice(3));
    expect(appendRequests).toHaveLength(0);

    const changedIds = [ids[0], ids[1], randomUUID()];
    await graphqlMocks.add(similarResults(sourceId, changedIds));
    const button = section.getByRole("button", { name: "Mehr anzeigen" });
    for (const count of [6, 9, 11]) {
      await button.scrollIntoViewIfNeeded();
      await expect(page.locator(".htmx-settling")).toHaveCount(0);
      const scrollY = await page.evaluate(() => window.scrollY);
      await button.click();
      await expect(cards(page)).toHaveCount(count);
      await expect(page.locator(".htmx-settling")).toHaveCount(0);
      await expect
        .poll(() =>
          page.evaluate(
            (before) =>
              Math.abs(
                window.scrollY -
                  Math.min(
                    before,
                    Math.max(
                      0,
                      document.documentElement.scrollHeight -
                        window.innerHeight,
                    ),
                  ),
              ),
            scrollY,
          ),
        )
        .toBeLessThanOrEqual(1);
      expect(await cardIds(page)).toEqual(ids.slice(0, count));
      expect(await remainingIds(page)).toEqual(ids.slice(count));
      expect(appendRequests).toHaveLength(Math.ceil((count - 3) / 3));
      await expect(page).toHaveURL(`/recipe/${sourceId}`);
    }
    await expect(button).toHaveCount(0);
    expect(initialRequests).toHaveLength(1);

    await graphqlMocks.add([
      browseIdentity(),
      recipeById(sourceId, "Mock similar source"),
      ...detailFragments(sourceId),
      recipeInspirations(sourceId),
    ]);
    await loadSimilar(page, sourceId, "Mock similar source", () =>
      page.reload(),
    );
    await expect.poll(() => cardIds(page)).toEqual(changedIds);
    expect(initialRequests).toHaveLength(2);
  } finally {
    releaseInitial();
  }
});

test("reload refreshes similar results and cards navigate to recipes", async ({
  page,
  graphqlMocks,
}) => {
  const sourceId = randomUUID();
  const first = randomUUID();
  const replacement = randomUUID();
  await graphqlMocks.add([
    browseIdentity(),
    recipeById(sourceId, "Source recipe"),
    ...detailFragments(sourceId),
    recipeInspirations(sourceId),
    ...similarResults(sourceId, [first]),
  ]);
  await loadSimilar(page, sourceId, "Source recipe", () =>
    page.goto(`/recipe/${sourceId}`),
  );
  await expect(cards(page)).toHaveCount(1);
  expect(await cardIds(page)).toEqual([first]);

  await graphqlMocks.add([
    browseIdentity(),
    recipeById(sourceId, "Source recipe"),
    ...detailFragments(sourceId),
    recipeInspirations(sourceId),
    ...similarResults(sourceId, [replacement]),
  ]);
  await loadSimilar(page, sourceId, "Source recipe", () => page.reload());
  await expect(cards(page)).toHaveCount(1);
  await expect.poll(() => cardIds(page)).toEqual([replacement]);

  await graphqlMocks.add([
    browseIdentity(),
    recipeById(replacement, "Selected recipe"),
    ...detailFragments(replacement),
    recipeInspirations(replacement),
    ...similarResults(replacement, []),
  ]);
  await loadSimilar(page, replacement, "Selected recipe", () =>
    cards(page).first().locator('a[slot="title"]').click(),
  );
  await expect(page).toHaveURL(`/recipe/${replacement}`);
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(
    "Selected recipe",
  );

  await graphqlMocks.add([
    browseIdentity(),
    recipeById(replacement, "Selected recipe"),
    ...detailFragments(replacement),
    recipeInspirations(replacement),
    ...similarResults(replacement, []),
  ]);
  await loadSimilar(page, replacement, "Selected recipe", () => page.reload());
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(
    "Selected recipe",
  );

  await graphqlMocks.add([
    browseIdentity(),
    recipeById(sourceId, "Source recipe"),
    ...detailFragments(sourceId),
    recipeInspirations(sourceId),
    ...similarResults(sourceId, [replacement]),
  ]);
  await loadSimilar(page, sourceId, "Source recipe", () => page.goBack());
  await expect(page).toHaveURL(`/recipe/${sourceId}`);
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(
    "Source recipe",
  );
  await expect.poll(() => cardIds(page)).toEqual([replacement]);
});

test("pending and failed appends retain the exact queue for retry", async ({
  page,
  graphqlMocks,
}) => {
  const sourceId = randomUUID();
  const ids = Array.from({ length: 7 }, () => randomUUID());
  await graphqlMocks.add([
    browseIdentity(),
    ...detailFragments(sourceId),
    recipeInspirations(sourceId),
    recipeById(sourceId),
    {
      operationName: "SimilarRecipeIds",
      variables: { recipeId: sourceId },
      response: { data: { similarRecipeIds: ids } },
    },
    ...ids.slice(0, 6).map((id) => similarCard(id)),
  ]);

  await page.goto(`/recipe/${sourceId}`);
  await page.evaluate(() =>
    window.scrollTo(0, document.documentElement.scrollHeight),
  );
  await expect(
    page.locator("recipe-tile-component[data-recipe-id]"),
  ).toHaveCount(3);

  const initialCards = await cardIds(page);
  const queue = await remainingIds(page);
  expect(initialCards).toEqual(ids.slice(0, 3));
  expect(queue).toEqual(ids.slice(3));
  let release;
  const gate = new Promise((resolve) => {
    release = resolve;
  });
  let failure = "abort";
  const requests = [];
  await page.route(`**/recipe/${sourceId}/similar/more`, async (route) => {
    requests.push(route.request());
    if (failure === "abort") {
      await gate;
      await route.abort("connectionfailed");
    } else if (failure === "http") {
      await route.fulfill({ status: 500, body: "Service unavailable" });
    } else {
      await route.fallback();
    }
  });
  const button = page.locator("#similar-recipes form button[type='submit']");
  try {
    await button.dblclick();
    await expect.poll(() => requests.length).toBe(1);
    await expect(button).toBeDisabled();
    await expect(button).toHaveAttribute("aria-busy", "true");
    expect(requests[0].method()).toBe("POST");
    expect(requests[0].headers()["hx-request"]).toBe("true");
    expect(await cardIds(page)).toEqual(initialCards);
    expect(await remainingIds(page)).toEqual(queue);
    release();

    const error = page.getByText(
      "Ähnliche Rezepte konnten nicht geladen werden",
      { exact: false },
    );
    await expect(error).toBeVisible();
    await expect(button).toBeEnabled();
    await expect(button).toHaveText("Erneut versuchen");
    await expect(button).not.toHaveAttribute("aria-busy", "true");
    expect(await cardIds(page)).toEqual(initialCards);
    expect(await remainingIds(page)).toEqual(queue);
    await expect(page).toHaveURL(`/recipe/${sourceId}`);

    failure = "http";
    // Verify that the HTTP failure displays feedback independently of the abort.
    await error.evaluate((element) => {
      element.hidden = true;
    });
    const failedResponse = page.waitForResponse(
      (response) =>
        new URL(response.url()).pathname ===
          `/recipe/${sourceId}/similar/more` && response.status() === 500,
    );
    await button.click();
    await failedResponse;
    await expect(error).toBeVisible();
    await expect(button).toBeEnabled();
    await expect(button).toHaveText("Erneut versuchen");
    await expect(button).not.toHaveAttribute("aria-busy", "true");
    expect(await cardIds(page)).toEqual(initialCards);
    expect(await remainingIds(page)).toEqual(queue);

    failure = null;
    await button.click();
    await expect(cards(page)).toHaveCount(6);
    expect(await cardIds(page)).toEqual(ids.slice(0, 6));
    expect(await remainingIds(page)).toEqual(ids.slice(6));
    expect(requests).toHaveLength(3);
    for (const request of requests) {
      expect(
        new URLSearchParams(request.postData()).getAll("remainingId"),
      ).toEqual(queue);
    }
    await expect(error).toBeHidden();
    await expect(page).toHaveURL(`/recipe/${sourceId}`);
  } finally {
    release();
  }
});

test("initial lazy failure offers explicit retry", async ({
  page,
  graphqlMocks,
}) => {
  const sourceId = randomUUID();
  const cardId = randomUUID();
  await graphqlMocks.add([
    browseIdentity(),
    ...detailFragments(sourceId),
    recipeInspirations(sourceId),
    recipeById(sourceId),
    {
      operationName: "SimilarRecipeIds",
      variables: { recipeId: sourceId },
      response: { data: { similarRecipeIds: [cardId] } },
    },
    similarCard(cardId),
  ]);

  let fail = true;
  let requests = 0;
  await page.route(`**/recipe/${sourceId}/similar`, (route) => {
    requests += 1;
    return fail ? route.abort("failed") : route.fallback();
  });
  await page.goto(`/recipe/${sourceId}`);
  await page.evaluate(() =>
    window.scrollTo(0, document.documentElement.scrollHeight),
  );
  await expect(
    page.getByText("Ähnliche Rezepte konnten nicht geladen werden", {
      exact: false,
    }),
  ).toBeVisible();
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(
    "Mock recipe",
  );
  await expect(cards(page)).toHaveCount(0);
  expect(requests).toBe(1);
  fail = false;
  await page
    .locator("#similar-recipes")
    .getByRole("button", { name: /erneut|wiederholen/i })
    .click();
  await expect(
    page.locator("recipe-tile-component[data-recipe-id]"),
  ).toHaveCount(1);
  expect(requests).toBe(2);
  await expect(page).toHaveURL(`/recipe/${sourceId}`);
});

test("empty similarity hides the section", async ({ page, graphqlMocks }) => {
  const sourceId = randomUUID();
  await graphqlMocks.add([
    browseIdentity(),
    ...detailFragments(sourceId),
    recipeInspirations(sourceId),
    recipeById(sourceId),
    {
      operationName: "SimilarRecipeIds",
      variables: { recipeId: sourceId },
      response: { data: { similarRecipeIds: [] } },
    },
  ]);

  await page.goto(`/recipe/${sourceId}`);
  const response = page.waitForResponse(
    (result) =>
      new URL(result.url()).pathname === `/recipe/${sourceId}/similar`,
  );
  await page.evaluate(() =>
    window.scrollTo(0, document.documentElement.scrollHeight),
  );
  expect((await response).ok()).toBeTruthy();
  await expect(page.locator("#similar-recipes")).toHaveAttribute("hidden", "");
  await expect(page.locator("#similar-recipes")).toBeHidden();
});
