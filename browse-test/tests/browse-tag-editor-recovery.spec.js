import { randomUUID } from "node:crypto";
import { devices } from "@playwright/test";
import { expect, test } from "./graphql-mocks.js";
import {
  assignments,
  inventory,
  setupTagRecipe,
  openTagDialog,
  tagOptions,
  expectTagQuery,
} from "./tag-editor.helpers.js";

for (const device of ["desktop", "mobile"]) {
  test.describe(device, () => {
    test.use({ viewport: { width: 1280, height: 900 } });
    if (device === "mobile") {
      const mobile = devices["Pixel 7"];
      test.use({
        userAgent: mobile.userAgent,
        deviceScaleFactor: mobile.deviceScaleFactor,
        isMobile: mobile.isMobile,
        hasTouch: mobile.hasTouch,
        viewport: { width: 390, height: 844 },
      });
    }

    test("failed detail refresh after close can be retried", async ({
      page,
      graphqlMocks,
    }) => {
      const id = randomUUID();
      const tag = { id: "retry", category: "COURSE", name: "E2E Erneut" };
      await setupTagRecipe(page, graphqlMocks, id, [tag]);
      await graphqlMocks.add([
        assignments(id, [tag]),
        assignments(id, [tag]),
        inventory([tag]),
      ]);
      const dialog = await openTagDialog(page);
      let fail = true;
      await page.route(`**/recipe/${id}/tags`, (route) => {
        if (route.request().method() === "GET" && fail) {
          fail = false;
          return route.abort("failed");
        }
        return route.fallback();
      });
      await dialog.getByRole("button", { name: "Schließen" }).click();
      await expect(dialog).toBeHidden();
      const detail = page.locator("#recipe-tags");
      await expect(detail.locator("[data-detail-tag-feedback]")).toContainText(
        "Tags konnten nicht aktualisiert werden.",
      );
      await graphqlMocks.add([assignments(id, [tag])]);
      const refreshed = page.waitForResponse(
        (response) =>
          new URL(response.url()).pathname === `/recipe/${id}/tags` &&
          !new URL(response.url()).searchParams.has("edit"),
      );
      await detail.locator("[data-tag-retry]").click();
      expect((await refreshed).status()).toBe(200);
      await expect(detail.locator("[data-recipe-tag]")).toHaveText(tag.name);
    });

    test("reopening after a failed detail refresh fetches fresh assignments and clears search", async ({
      page,
      graphqlMocks,
    }) => {
      const id = randomUUID();
      const original = {
        id: "original",
        category: "COURSE",
        name: "E2E Vorher",
      };
      const added = { id: "added", category: "COURSE", name: "E2E Danach" };
      const tags = [original, added];
      await setupTagRecipe(page, graphqlMocks, id, [original]);
      await graphqlMocks.add([
        assignments(id, [original]),
        assignments(id, [original]),
        inventory(tags),
        assignments(id, [original]),
        inventory(tags),
      ]);
      const dialog = await openTagDialog(page);
      const search = dialog.getByRole("searchbox", { name: "Tag suchen" });
      await search.fill(added.name);
      await expectTagQuery(dialog, added.name);
      await expect(tagOptions(dialog)).toHaveCount(1);
      let failRefresh = true;
      await page.route(
        (url) => url.pathname === `/recipe/${id}/tags`,
        (route) => {
          const url = new URL(route.request().url());
          if (
            route.request().method() === "GET" &&
            !url.searchParams.has("edit") &&
            failRefresh
          ) {
            failRefresh = false;
            return route.abort("failed");
          }
          return route.fallback();
        },
      );
      await dialog.getByRole("button", { name: "Schließen" }).click();
      await expect(dialog).toBeHidden();
      await expect(
        page.locator("#recipe-tags [data-detail-tag-feedback]"),
      ).toContainText("Tags konnten nicht aktualisiert werden.");
      await graphqlMocks.add([
        assignments(id, tags),
        assignments(id, tags),
        inventory(tags),
      ]);
      const freshAssignments = page.waitForResponse(
        (response) =>
          new URL(response.url()).pathname === `/recipe/${id}/tags` &&
          new URL(response.url()).searchParams.get("edit") === "1" &&
          response.request().method() === "GET",
      );
      await openTagDialog(page);
      expect((await freshAssignments).status()).toBe(200);
      await expect(search).toHaveValue("");
      for (const tag of tags) {
        await expect(
          dialog.getByRole("button", { name: `${tag.name} entfernen` }),
        ).toBeVisible();
      }
      await expect(
        dialog.getByText("Keine passenden Tags gefunden."),
      ).toBeVisible();
      await expect(
        dialog.getByRole("button", { name: added.name, exact: true }),
      ).toHaveCount(0);
    });

    test("options loading failure is distinct from an empty search and can be retried", async ({
      page,
      graphqlMocks,
    }) => {
      const id = randomUUID();
      const tag = { id: "choice", category: "COURSE", name: "E2E Auswahl" };
      await setupTagRecipe(page, graphqlMocks, id);
      await graphqlMocks.add([
        assignments(id),
        assignments(id),
        inventory([tag]),
      ]);
      const dialog = await openTagDialog(page);
      const search = dialog.getByRole("searchbox", { name: "Tag suchen" });
      await expect(tagOptions(dialog)).toHaveCount(1);
      let fail = true;
      await page.route(`**/recipe/${id}/tags/options**`, (route) => {
        if (fail) {
          fail = false;
          return route.abort("failed");
        }
        return route.fallback();
      });
      await search.fill(tag.name);
      await expect(dialog.getByRole("alert")).toContainText(
        "Tag-Auswahl konnte nicht geladen werden.",
      );
      await expect(
        dialog.getByText("Keine passenden Tags gefunden."),
      ).toHaveCount(0);
      await graphqlMocks.add([assignments(id), inventory([tag])]);
      await dialog
        .getByRole("button", { name: "Tag-Auswahl erneut laden" })
        .click();
      await expect(tagOptions(dialog)).toHaveText(tag.name);
      await graphqlMocks.add([assignments(id), inventory([tag])]);
      await search.fill("E2E Nicht vorhanden");
      await expect(
        dialog.getByText("Keine passenden Tags gefunden."),
      ).toBeVisible();
      await expect(dialog.getByRole("alert")).toHaveCount(0);
    });
  });
}
