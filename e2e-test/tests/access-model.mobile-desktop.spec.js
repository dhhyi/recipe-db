import { test, expect, graphql } from "./fixtures.js";

test.use({ trace: "off", resetApplicationData: false });

async function withRecipe(owner, name, use) {
  const { createRecipe } = await graphql(
    owner.api,
    "mutation($value: RecipeInput!) { createRecipe(value: $value) { id name } }",
    { value: { name } },
  );
  try {
    await use(createRecipe);
  } finally {
    await graphql(owner.api, "mutation($id: ID!) { deleteRecipe(id: $id) }", {
      id: createRecipe.id,
    });
  }
}

async function rate(identity, id, value) {
  return graphql(
    identity.api,
    "mutation($id: ID!, $rating: Int!) { rate(id: $id, rating: $rating) { average count myRating } }",
    { id, rating: value },
  );
}

test("public shells and personal HTMX fragments remain isolated between users", async ({
  authContexts,
  ownerIdentity,
  baseURL,
}) => {
  const first = await authContexts.memberOne();
  const second = await authContexts.memberTwo();
  const anonymous = await authContexts.anonymous();
  await withRecipe(ownerIdentity, "Access cache isolation", async ({ id }) => {
    await rate(first, id, 2);
    await rate(second, id, 4);
    let publicHtml;
    let etag;
    for (const [identity, vote, canEdit] of [
      [ownerIdentity, null, true],
      [first, 2, false],
      [anonymous, null, false],
      [second, 4, false],
    ]) {
      const shell = await identity.api.get(`/recipe/${id}`);
      const html = await shell.text();
      expect(shell.status()).toBe(200);
      expect(html).not.toContain("my-rating=");
      expect(html).not.toContain("Rezept bearbeiten");
      if (publicHtml === undefined) {
        publicHtml = html;
        etag = shell.headers().etag;
        expect(etag).toBeTruthy();
      } else {
        expect(html).toBe(publicHtml);
        expect(shell.headers().etag).toBe(etag);
      }
      const fragment = await identity.api.get(`/recipe/${id}/rating`, {
        headers: { "HX-Request": "true" },
      });
      expect(fragment.headers()["cache-control"]).toBe("no-store");
      const body = await fragment.text();
      if (vote === null) expect(body).not.toContain("my-rating=");
      else expect(body).toContain(`my-rating="${vote}"`);
      const controls = await identity.api.get(`/recipe/${id}/controls`);
      expect(controls.headers()["cache-control"]).toBe("no-store");
      expect((await controls.text()).includes("Rezept bearbeiten")).toBe(
        canEdit,
      );

      const page = await identity.browserContext.newPage();
      try {
        const controlsResponse = page.waitForResponse(
          (response) =>
            new URL(response.url()).pathname === `/recipe/${id}/controls` &&
            response.request().method() === "GET",
        );
        await page.goto(`${baseURL}/recipe/${id}`);
        expect((await controlsResponse).ok()).toBe(true);
        await expect(
          page.locator(`[hx-get="/recipe/${id}/controls"]`),
        ).toHaveCount(0);
        if (canEdit) {
          await expect(
            page.getByRole("button", { name: "Bearbeiten", exact: true }),
          ).toBeVisible();
        } else {
          await expect(
            page.getByRole("button", { name: "Bearbeiten", exact: true }),
          ).toHaveCount(0);
        }
        const widget = page.locator(`#recipe-rating-${id} rating-component`);
        await expect(widget).toHaveAttribute("rating", "3");
        if (vote === null)
          await expect(widget).not.toHaveAttribute("my-rating");
        else await expect(widget).toHaveAttribute("my-rating", String(vote));
        await page
          .getByRole("link", { name: "Zur Startseite", exact: true })
          .click();
        await page.waitForURL(new URL("/", baseURL).href, {
          waitUntil: "load",
        });
        await expect(
          page.getByRole("searchbox", { name: "Rezepte suchen" }),
        ).toBeVisible();
        await page.goBack();
        await expect(page).toHaveURL(`${baseURL}/recipe/${id}`);
        await expect(widget).toHaveAttribute("rating", "3");
        if (vote === null)
          await expect(widget).not.toHaveAttribute("my-rating");
        else await expect(widget).toHaveAttribute("my-rating", String(vote));
        expect(
          await page.evaluate(
            () => localStorage.getItem("htmx-history-cache") ?? "",
          ),
        ).not.toContain("my-rating");
      } finally {
        await page.close();
      }
    }
  });
});
