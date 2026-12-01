import { expect, test } from "./graphql-mocks.js";

function browseSearchMocks() {
  return [
    {
      operationName: "BrowseServices",
      variables: {},
      response: { data: { searchOnline: true, ratingsOnline: false } },
    },
    {
      operationName: "BrowseSearch",
      variables: { options: { q: "*", page: 1, per_page: 24 } },
      response: {
        data: {
          searchRecipes: { recipes: [], found: 0, page: 1, perPage: 24 },
        },
      },
    },
    {
      operationName: "BrowseControls",
      variables: {},
      response: {
        data: {
          maintenance: false,
          myCapabilities: {
            role: "anonymous",
            canManageRecipes: false,
            canManageImages: false,
          },
          recipeEditOnline: false,
        },
      },
    },
    {
      operationName: "BrowseIdentity",
      variables: {},
      response: {
        data: {
          maintenance: false,
          myCapabilities: { role: "anonymous" },
          myEmail: null,
        },
      },
    },
  ];
}

test("search controls fit the content area without horizontal overflow", async ({
  page,
  graphqlMocks,
}) => {
  await graphqlMocks.add(browseSearchMocks());
  await page.setViewportSize({ width: 390, height: 844 });
  await page.goto("/");
  await expect(
    page.getByRole("searchbox", { name: "Rezepte suchen" }),
  ).toBeVisible();
  expect(
    await page.evaluate(
      () => document.documentElement.scrollWidth <= window.innerWidth,
    ),
  ).toBeTruthy();
  await page.setViewportSize({ width: 1280, height: 900 });
  if (page.viewportSize().width >= 1024) {
    const searchControls = await page.getByRole("search").boundingBox();
    const sort = await page.getByLabel("Sortieren nach", { exact: true });
    const sortControls = await sort.boundingBox();
    const content = await page.locator("main").boundingBox();
    expect(Math.abs(searchControls.x - content.x)).toBeLessThan(2);
    expect(
      Math.abs(sortControls.x + sortControls.width - content.x - content.width),
    ).toBeLessThan(2);
    expect(
      await page
        .locator("[data-browse-grid]")
        .evaluate(
          (grid) =>
            getComputedStyle(grid).gridTemplateColumns.split(/\s+/).length,
        ),
    ).toBe(4);
  }
});
