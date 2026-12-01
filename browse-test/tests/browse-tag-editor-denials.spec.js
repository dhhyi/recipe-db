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
  closeTagDialog,
} from "./tag-editor.helpers.js";

async function expectTagEditingDenied(dialog) {
  await expect(dialog.locator("[data-tag-feedback]")).toContainText(
    /nicht erlaubt|nicht berechtigt|anmeldung erforderlich/i,
  );
  await expect(
    dialog.locator("#recipe-tag-search:visible:enabled"),
  ).toHaveCount(0);
  await expect(
    dialog.locator("[data-tag-mutation] button:enabled"),
  ).toHaveCount(0);
  await expect(dialog).toHaveAttribute("closedby", "any");
  await expect(dialog.getByRole("button", { name: "Schließen" })).toBeEnabled();
}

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

    for (const status of [401, 403]) {
      test(`headerless ${status} during initial assignment load denies editing`, async ({
        page,
        graphqlMocks,
      }) => {
        const id = randomUUID();
        await setupTagRecipe(page, graphqlMocks, id);
        await page.route(
          (url) => url.pathname === `/recipe/${id}/tags`,
          (route) =>
            route.request().method() === "GET" &&
            new URL(route.request().url()).searchParams.get("edit") === "1"
              ? route.fulfill({ status, body: "Access denied" })
              : route.fallback(),
        );
        const denied = page.waitForResponse(
          (response) =>
            new URL(response.url()).pathname === `/recipe/${id}/tags` &&
            new URL(response.url()).searchParams.get("edit") === "1",
        );
        const dialog = await openTagDialog(page);
        const response = await denied;
        expect(response.status()).toBe(status);
        expect(response.headers()["x-tag-replace"]).toBeUndefined();
        await expectTagEditingDenied(dialog);
        await graphqlMocks.add([assignments(id)]);
        await closeTagDialog(page, dialog, id);
      });

      for (const phase of ["options", "mutation"]) {
        test(`headerless ${status} during ${phase} preserves confirmed tags and denies editing`, async ({
          page,
          graphqlMocks,
        }) => {
          const id = randomUUID();
          const confirmed = {
            id: "confirmed",
            name: "E2E Bekannt",
            category: "COURSE",
          };
          const choice = {
            id: "choice",
            name: "E2E Auswahl",
            category: "COURSE",
          };
          const assigned = [confirmed];
          const tags = [confirmed, choice];
          await setupTagRecipe(page, graphqlMocks, id, assigned);
          await graphqlMocks.add([
            assignments(id, assigned),
            assignments(id, assigned),
            inventory(tags),
          ]);
          const dialog = await openTagDialog(page);
          const search = dialog.getByRole("searchbox", { name: "Tag suchen" });
          await expect(tagOptions(dialog)).toHaveCount(1);
          await expect(
            dialog.getByRole("button", { name: `${confirmed.name} entfernen` }),
          ).toBeVisible();
          const path = `/recipe/${id}/tags`;
          const deniedPath = phase === "options" ? `${path}/options` : path;
          const deniedMethod = phase === "options" ? "GET" : "POST";
          await page.route(
            (url) => url.pathname === deniedPath,
            (route) =>
              route.request().method() === deniedMethod
                ? route.fulfill({ status, body: "Access denied" })
                : route.fallback(),
          );
          const denied = page.waitForResponse(
            (response) =>
              new URL(response.url()).pathname === deniedPath &&
              response.request().method() === deniedMethod,
          );
          if (phase === "mutation") {
            await graphqlMocks.add([
              assignments(id, assigned),
              inventory(tags),
            ]);
          }
          await search.fill(choice.name);
          if (phase === "mutation") {
            await expectTagQuery(dialog, choice.name);
            await expect(tagOptions(dialog)).toHaveCount(1);
            await tagOptions(dialog).first().click();
          }
          const response = await denied;
          expect(response.status()).toBe(status);
          expect(response.headers()["x-tag-replace"]).toBeUndefined();
          await expectTagEditingDenied(dialog);
          if (phase === "mutation") {
            await expect(dialog.locator("[data-tag-feedback]")).toContainText(
              /änderung konnte nicht bestätigt werden/i,
            );
          }
          const assignedTags = dialog.locator("#recipe-tag-assigned");
          await expect(assignedTags).toContainText(confirmed.name);
          await expect(assignedTags).not.toContainText(choice.name);
          await graphqlMocks.add([assignments(id, assigned)]);
          await closeTagDialog(page, dialog, id);
        });
      }
    }
  });
}
