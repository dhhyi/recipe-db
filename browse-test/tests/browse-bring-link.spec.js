import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { detailFragments, detailLazy } from "./detail-mocks.js";
import {
  browseIdentity,
  recipeById,
  expectBringDestination,
} from "./bring-link.helpers.js";

async function loadDetail(page, id, navigate) {
  const responses = ["inspirations", "similar"].map((suffix) =>
    page.waitForResponse(
      (response) =>
        new URL(response.url()).pathname === `/recipe/${id}/${suffix}`,
    ),
  );
  await navigate();
  await page.evaluate(() => window.scrollTo(0, document.body.scrollHeight));
  await Promise.all(responses);
}

test("Bring link follows HTMX recipe navigation and excludes third-party scripts", async ({
  page,
  graphqlMocks,
}) => {
  const first = randomUUID();
  const second = randomUUID();
  const empty = randomUUID();
  await graphqlMocks.add([
    browseIdentity(),
    recipeById(first, ["Ei"]),
    recipeById(second, ["Mehl"]),
    recipeById(empty, []),
    ...[first, second, empty].flatMap((id) => [
      ...detailFragments(id),
      ...detailLazy(id),
    ]),
  ]);

  const noThirdParty = [];
  page.on("request", (request) => {
    const hostname = new URL(request.url()).hostname;
    if (/getbring\.com|google-analytics\.com/.test(hostname)) {
      noThirdParty.push(request.url());
    }
  });
  await loadDetail(page, first, () => page.goto(`/recipe/${first}`));
  await expectBringDestination(page, first);
  await loadDetail(page, second, () =>
    page.evaluate(async (id) => {
      await htmx.ajax("GET", `/recipe/${id}`, {
        target: "main",
        select: "main > *",
        swap: "innerHTML",
      });
    }, second),
  );
  await expectBringDestination(page, second);
  await loadDetail(page, empty, () =>
    page.evaluate(async (id) => {
      await htmx.ajax("GET", `/recipe/${id}`, {
        target: "main",
        select: "main > *",
        swap: "innerHTML",
      });
    }, empty),
  );
  await expect(
    page.getByRole("link", { name: "Auf die Einkaufsliste", exact: true }),
  ).toHaveCount(0);
  expect(noThirdParty).toEqual([]);
});
