import { expect, test } from "./graphql-mocks.js";
import {
  browseIdentity,
  recipeById,
  expectBringDestination,
} from "./bring-link.helpers.js";

test("Bring link renders and stays contained without JavaScript on a narrow screen", async ({
  browser,
  baseURL,
  graphqlMocks,
}) => {
  await graphqlMocks.add([
    browseIdentity(),
    recipeById("bring-narrow", ["Ei"]),
  ]);
  const context = await browser.newContext({
    baseURL,
    javaScriptEnabled: false,
    viewport: { width: 320, height: 780 },
  });
  try {
    const page = await context.newPage();
    const response = await page.goto("/recipe/bring-narrow");
    expect(response?.ok()).toBeTruthy();
    await expectBringDestination(page, "bring-narrow");
    expect(
      await page.evaluate(
        () => document.documentElement.scrollWidth <= innerWidth,
      ),
    ).toBeTruthy();
  } finally {
    await context.close();
  }
});
