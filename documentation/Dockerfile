FROM node:lts-alpine@sha256:c6ad9e9c1d80f6eb607c26b4b0a132ff7a2344fad1c78ea3baa2a7d4c8de6d94 AS builder
RUN --mount=type=cache,id=documentation-npm,target=/root/.npm,sharing=locked \
  npm i -g pnpm@12.31.0
WORKDIR /app/documentation
COPY documentation/package.json documentation/pnpm-lock.yaml documentation/pnpm-workspace.yaml ./
RUN --mount=type=cache,id=documentation-pnpm,target=/app/documentation/.pnpm-store,sharing=locked \
  pnpm install --frozen-lockfile
COPY . /app/
RUN pnpm build

FROM nginx:stable-alpine@sha256:0e52bd054126cdc040b1276c0af347aeb02a41b9cfe305d6094767ac30e97949
COPY documentation/nginx.conf /etc/nginx/conf.d/default.conf
COPY --from=builder /app/documentation/_site /usr/share/nginx/html/documentation
HEALTHCHECK --start-period=60s --start-interval=10s --interval=60s --timeout=20s --retries=3 \
  CMD ["busybox", "wget", "-q", "-T", "20", "-Y", "off", "-O", "/dev/null", "http://127.0.0.1/health"]
