import { test, expect } from "../../fixtures.js";
import { graphqlMocks, identityHtml } from "./stays-open.mocks.js";

test.use({ graphqlMocks: [graphqlMocks, { scope: "test" }], identityHtml });

test("saving freezes controls and navigation until the existing recipe is saved", async ({
  page,
  graphqlGates,
}) => {
  await page.emulateMedia({ reducedMotion: "no-preference" });
  if (page.viewportSize().width < 500) {
    await page.setViewportSize({ width: 390, height: 500 });
  }
  const gate = graphqlGates.hold("UpdateRecipe");
  let updateCount = 0;
  page.on("request", (request) => {
    if (
      new URL(request.url()).pathname === "/graphql" &&
      request.method() === "POST" &&
      request.postDataJSON().query.includes("mutation UpdateRecipe")
    ) {
      updateCount += 1;
    }
  });
  await page.goto("/edit/recipe-1");

  const name = page.getByRole("textbox", { name: "Name", exact: true });
  const save = page.getByRole("button", { name: "Speichern", exact: true });
  const ingredient = page.getByRole("textbox", { name: "Zutat" }).first();
  const header = page.locator("header-component");
  const returnLink = page.getByRole("link", {
    name: "Zurück zum Rezept",
    exact: true,
  });
  await expect(name).toHaveValue("Soup");
  await name.fill("  Soup updated  ");
  await ingredient.fill("Fine salt");
  await expect(save).toBeEnabled();
  await save.click();
  await gate.started;

  await expect(page.locator("main[aria-busy]")).toHaveCount(0);
  await expect(save).toBeDisabled();
  await expect(save).toHaveText("Speichern");
  await expect(save).toHaveAttribute("aria-busy", "true");
  await expect(page.locator("button[aria-busy='true']")).toHaveCount(1);
  for (const control of [
    name,
    page.getByRole("textbox", { name: "Zubereitung" }),
    page.getByRole("textbox", { name: "Menge/Einheit" }).first(),
    ingredient,
    page.getByRole("textbox", { name: "Link" }).first(),
  ]) {
    await expect(control).toHaveAttribute("readonly", "");
    await expect(control).not.toBeEditable();
  }
  await expect(
    page.getByRole("button", { name: "Zutat entfernen" }).first(),
  ).toBeDisabled();
  await expect(
    page.getByRole("button", { name: "Änderungen verwerfen" }),
  ).toBeDisabled();
  await expect(returnLink).toHaveAttribute("href", "/recipe/recipe-1");
  await expect(returnLink).toHaveAttribute("aria-disabled", "true");
  await expect(header).toHaveAttribute("inert", "");
  await expect(header.locator("a[href='/']")).toHaveCount(1);

  const dialogs = [];
  page.on("dialog", (dialog) => dialogs.push(dialog.type()));
  const dialogPromise = page.waitForEvent("dialog");
  const reload = page.evaluate(() => window.location.reload());
  const dialog = await dialogPromise;
  expect(dialog.type()).toBe("beforeunload");
  await dialog.dismiss();
  await reload;
  await expect(page).toHaveURL("/edit/recipe-1");

  await page.keyboard.press("Enter");
  await page.evaluate(() => {
    document.querySelector("a[href='/recipe/recipe-1']").click();
    document.querySelector("header-component a[href='/']").click();
  });
  await expect(page).toHaveURL("/edit/recipe-1");

  await page.evaluate(() => {
    document.addEventListener("animationstart", (event) => {
      if (event.target.getAttribute("role") === "status") {
        event.target.getAnimations().forEach((animation) => animation.pause());
      }
    });
  });
  if (page.viewportSize().width < 500) {
    await page.evaluate(() =>
      window.scrollTo(0, document.documentElement.scrollHeight),
    );
  }
  const scrollBeforeResponse = await page.evaluate(() => window.scrollY);
  if (page.viewportSize().width < 500) {
    expect(scrollBeforeResponse).toBeGreaterThan(0);
  }
  gate.release();

  const status = page.getByRole("status");
  await expect(status).toHaveText("Gespeichert");
  await expect
    .poll(() =>
      status.evaluate((element) =>
        element
          .getAnimations()
          .some((animation) => animation.playState === "paused"),
      ),
    )
    .toBe(true);
  const animationFrames = await status.evaluate((element) => {
    const animation = element
      .getAnimations()
      .find((item) => item.playState === "paused");
    animation.currentTime = 0;
    const start = {
      opacity: Number(getComputedStyle(element).opacity),
      transform: getComputedStyle(element).transform,
    };
    animation.currentTime = animation.effect.getTiming().duration / 2;
    const middle = {
      opacity: Number(getComputedStyle(element).opacity),
      transform: getComputedStyle(element).transform,
    };
    animation.finish();
    return { start, middle };
  });
  expect(animationFrames.middle.opacity).toBeGreaterThan(
    animationFrames.start.opacity,
  );
  expect(animationFrames.middle.transform).not.toBe(
    animationFrames.start.transform,
  );
  await expect(page).toHaveURL("/edit/recipe-1");
  expect(
    Math.abs(
      (await page.evaluate(() => window.scrollY)) - scrollBeforeResponse,
    ),
  ).toBeLessThanOrEqual(1);
  await expect(name).toHaveValue("Soup updated");
  await expect(save).toBeDisabled();
  await expect(page.locator("main[aria-busy]")).toHaveCount(0);
  await expect(header).not.toHaveAttribute("inert");
  expect(dialogs).toEqual(["beforeunload"]);
  expect(updateCount).toBe(1);
});

test("creation displays and discards to the saved normalized recipe", async ({
  page,
}) => {
  await page.goto("/edit/new");
  const name = page.getByRole("textbox", { name: "Name", exact: true });
  await name.fill("  Soup created  ");
  await page.getByRole("button", { name: "Speichern", exact: true }).click();
  await expect(page.getByRole("status")).toHaveText("Gespeichert");
  await expect(page).toHaveURL("/edit/recipe-2");
  await expect(name).toHaveValue("Soup created");
  await name.fill("Unsaved");
  await page.getByRole("button", { name: "Änderungen verwerfen" }).click();
  await expect(name).toHaveValue("Soup created");
});

test.describe("a partial save with recipe validation errors", () => {
  test.use({
    graphqlMocks: [
      [
        ...graphqlMocks.map((mock) => {
          if (mock.operationName === "UpdateRecipe") {
            return {
              ...mock,
              variables: {
                id: "recipe-1",
                input: {
                  name: "Soup",
                  method: "Mix",
                  ingredients: [
                    { amount: "200", unit: "g", name: "", optional: false },
                  ],
                  inspirations: ["https://example.com"],
                },
              },
              responses: [
                {
                  data: { updateRecipe: null },
                  errors: [
                    {
                      message: "Recipe validation failed.",
                      extensions: {
                        code: "schema-validation-failed",
                        recipeId: "recipe-1",
                        completedSteps: ["inspirations-updated"],
                        errors: [
                          {
                            argumentName: "value",
                            pointer: "/ingredients/0/name",
                            detail: "Must not be empty.",
                          },
                        ],
                      },
                    },
                  ],
                },
              ],
            };
          }
          return mock;
        }),
        {
          operationName: "UpdateRecipe",
          variables: {
            id: "recipe-1",
            input: {
              name: "Soup",
              method: "Mix",
              ingredients: [
                { amount: "200", unit: "g", name: "Salt", optional: false },
              ],
              inspirations: ["https://example.com"],
            },
          },
          response: {
            data: {
              updateRecipe: {
                id: "recipe-1",
                name: "Soup",
                method: "Mix",
                ingredients: [
                  { amount: "200", unit: "g", name: "Salt", optional: false },
                ],
                inspirations: [{ url: "https://example.com" }],
              },
            },
          },
        },
      ],
      { scope: "test" },
    ],
  });

  test("keeps the form editable and retries without a reload", async ({
    page,
  }) => {
    let recipeReads = 0;
    page.on("request", (request) => {
      if (
        new URL(request.url()).pathname === "/graphql" &&
        request.method() === "POST" &&
        request.postDataJSON().query.includes("query RecipeById")
      ) {
        recipeReads += 1;
      }
    });
    if (page.viewportSize().width < 500) {
      await page.setViewportSize({ width: 390, height: 500 });
    }
    await page.goto("/edit/recipe-1");
    const ingredient = page.getByRole("textbox", { name: "Zutat" }).first();
    await expect(ingredient).toHaveValue("Salt");
    await ingredient.fill("");
    await page
      .getByRole("textbox", { name: "Link" })
      .first()
      .fill("https://example.com");
    await ingredient.focus();
    if (page.viewportSize().width < 500) {
      await page.evaluate(() => window.scrollTo(0, 100));
    }
    const scrollBefore = await page.evaluate(() => window.scrollY);
    if (page.viewportSize().width < 500) {
      expect(scrollBefore).toBeGreaterThan(0);
    }
    await ingredient.evaluate((element) => {
      window.savedIngredient = element;
    });
    await ingredient.press("Enter");
    await expect(ingredient).toHaveAccessibleDescription(
      "Zutat darf nicht leer sein. Must not be empty.",
    );
    await expect(ingredient).toBeFocused();
    await expect(ingredient).toBeEditable();
    await expect(page.getByRole("alert").last()).toContainText(
      "Die Inspirationen wurden gespeichert. Die Änderungen am Rezept wurden nicht gespeichert.",
    );
    expect(
      await ingredient.evaluate(
        (element) => element === window.savedIngredient,
      ),
    ).toBe(true);
    expect(
      Math.abs((await page.evaluate(() => window.scrollY)) - scrollBefore),
    ).toBeLessThanOrEqual(1);
    await expect(ingredient).toHaveValue("");
    await expect(ingredient).toHaveAccessibleDescription(
      "Zutat darf nicht leer sein. Must not be empty.",
    );
    await expect(
      page.getByRole("textbox", { name: "Link" }).first(),
    ).toHaveValue("https://example.com");
    expect(
      await ingredient.evaluate(
        (element) => element === window.savedIngredient,
      ),
    ).toBe(true);
    expect(
      Math.abs((await page.evaluate(() => window.scrollY)) - scrollBefore),
    ).toBeLessThanOrEqual(1);
    expect(recipeReads).toBe(1);
    await ingredient.fill("Salt");
    await page.getByRole("button", { name: "Erneut speichern" }).click();
    await expect(page.getByRole("status")).toHaveText("Gespeichert");
    expect(recipeReads).toBe(1);
  });
});

test.describe("a successful write with a failed response read", () => {
  test.use({
    graphqlMocks: [
      graphqlMocks.map((mock) =>
        mock.operationName === "CreateRecipe"
          ? {
              ...mock,
              variables: {
                ...mock.variables,
                input: {
                  ...mock.variables.input,
                  inspirations: ["https://example.com"],
                },
              },
              response: {
                data: {
                  createRecipe: {
                    ...mock.response.data.createRecipe,
                    inspirations: null,
                  },
                },
                errors: [
                  {
                    message: "inspirations service is unavailable",
                    path: ["createRecipe", "inspirations"],
                    extensions: {
                      code: "service-unavailable",
                      status: 503,
                      service: "inspirations",
                    },
                  },
                ],
              },
            }
          : mock,
      ),
      { scope: "test" },
    ],
  });

  test("keeps the input and transitions to the created recipe", async ({
    page,
  }) => {
    await page.goto("/edit/new");
    const name = page.getByRole("textbox", { name: "Name", exact: true });
    await name.fill("  Soup created  ");
    const inspiration = page.getByRole("textbox", { name: "Link" }).first();
    await inspiration.fill("https://example.com");
    await page.getByRole("button", { name: "Speichern", exact: true }).click();
    await expect(page).toHaveURL("/edit/recipe-2");
    await expect(name).toHaveValue("Soup created");
    await expect(inspiration).toHaveValue("https://example.com");
    await expect(page.getByRole("alert")).toContainText("The recipe was saved");
    await expect(
      page.getByRole("button", { name: "Erneut speichern" }),
    ).toBeDisabled();
    await inspiration.fill("https://example.net");
    await page.getByRole("button", { name: "Änderungen verwerfen" }).click();
    await expect(inspiration).toHaveValue("https://example.com");
  });
});
