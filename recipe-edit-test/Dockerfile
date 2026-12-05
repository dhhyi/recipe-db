FROM node:26-trixie@sha256:6d2c7d5d074bf72f81ddc252b4fbb5d625bc028eeda49cb4b8c2ff8eda1ee617

ARG PLAYWRIGHT_VERSION
ENV PLAYWRIGHT_BROWSERS_PATH=/ms-playwright
RUN npm install -g pnpm@12.6.0 playwright@${PLAYWRIGHT_VERSION}
WORKDIR /app
RUN playwright install --with-deps chromium
COPY recipe-edit-test/package.json recipe-edit-test/pnpm-lock.yaml ./
RUN pnpm install --frozen-lockfile && local_version="$(pnpm exec playwright --version)" && global_version="$(playwright --version)" && printf 'Playwright versions must match: project=%s, global=%s\n' "$local_version" "$global_version" && test "$local_version" = "$global_version" && chmod -R a+rX /app /ms-playwright
COPY recipe-edit-test/playwright.config.js recipe-edit-test/playwright-profiles.js recipe-edit-test/fixtures.js recipe-edit-test/mock-gates.js recipe-edit-test/mock-validation.js recipe-edit-test/recipe-db.graphqls ./
COPY recipes-edit/operations.graphql ./
COPY recipe-edit-test/tests ./tests
CMD ["pnpm", "integration"]
