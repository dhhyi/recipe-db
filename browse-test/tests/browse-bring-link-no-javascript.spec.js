import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { recipeById, expectBringDestination } from "./bring-link.helpers.js";

test("Bring link renders and stays contained without JavaScript on a narrow screen", async ({
  browser,
  baseURL,
  graphqlMocks,
}) => {
  const id = randomUUID();
  await graphqlMocks.add([recipeById(id, ["Ei"])]);
  const context = await browser.newContext({
    baseURL,
    javaScriptEnabled: false,
    viewport: { width: 320, height: 780 },
  });
  try {
    const page = await context.newPage();
    const response = await page.goto(`/recipe/${id}`);
    expect(response?.ok()).toBeTruthy();
    await expectBringDestination(page, id);
    expect(
      await page.evaluate(
        () => document.documentElement.scrollWidth <= innerWidth,
      ),
    ).toBeTruthy();
  } finally {
    await context.close();
  }
});
