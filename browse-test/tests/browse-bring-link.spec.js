import { expect, test } from "./graphql-mocks.js";
import {
  browseIdentity,
  recipeById,
  expectBringDestination,
} from "./bring-link.helpers.js";

test("Bring link follows HTMX recipe navigation and excludes third-party scripts", async ({
  page,
  graphqlMocks,
}) => {
  await graphqlMocks.add([
    browseIdentity(),
    recipeById("bring-first", ["Ei"]),
    recipeById("bring-second", ["Mehl"]),
    recipeById("bring-empty", []),
  ]);

  const noThirdParty = [];
  page.on("request", (request) => {
    const hostname = new URL(request.url()).hostname;
    if (/getbring\.com|google-analytics\.com/.test(hostname)) {
      noThirdParty.push(request.url());
    }
  });
  await page.goto("/recipe/bring-first");
  await expectBringDestination(page, "bring-first");
  await page.evaluate(async (id) => {
    await htmx.ajax("GET", `/recipe/${id}`, {
      target: "main",
      select: "main > *",
      swap: "innerHTML",
    });
  }, "bring-second");
  await expectBringDestination(page, "bring-second");
  await page.goto("/recipe/bring-empty");
  await expect(
    page.getByRole("link", { name: "Auf die Einkaufsliste", exact: true }),
  ).toHaveCount(0);
  expect(noThirdParty).toEqual([]);
});
