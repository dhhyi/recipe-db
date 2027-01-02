FROM node:lts-trixie-slim@sha256:e4db4c914bf8ad241bd24804fc25d272d89bad97e68cdc8a1414862790a02c39 AS builder
RUN apt-get update \
  && apt-get install -y --no-install-recommends ca-certificates \
  && rm -rf /var/lib/apt/lists/*
RUN --mount=type=cache,id=images-edit-npm,target=/root/.npm,sharing=locked \
  npm i -g pnpm@12.31.0
WORKDIR /app
COPY package.json pnpm-*.yaml /app/
COPY patches /app/patches/
RUN --mount=type=cache,id=images-edit-pnpm,target=/app/.pnpm-store,sharing=locked \
  pnpm i --frozen-lockfile
COPY . /app/
RUN pnpm codegen --skip-elm-format
RUN --mount=type=cache,id=images-edit-elm,target=/root/.elm,sharing=locked \
  pnpm build --optimize

FROM nginx:stable-alpine@sha256:0e52bd054126cdc040b1276c0af347aeb02a41b9cfe305d6094767ac30e97949
# COPY nginx.conf /etc/nginx/templates/default.conf.template
COPY nginx.conf /etc/nginx/conf.d/default.conf
COPY index.html /usr/share/nginx/html
COPY --from=builder /app/elm.js /usr/share/nginx/html
HEALTHCHECK --start-period=60s --start-interval=10s --interval=60s --timeout=20s --retries=3 \
  CMD ["busybox", "wget", "-q", "-T", "20", "-Y", "off", "-O", "/dev/null", "http://127.0.0.1/health"]
