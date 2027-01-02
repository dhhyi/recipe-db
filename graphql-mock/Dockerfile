FROM node:26-trixie@sha256:6d2c7d5d074bf72f81ddc252b4fbb5d625bc028eeda49cb4b8c2ff8eda1ee617

WORKDIR /app
COPY package.json pnpm-lock.yaml ./
RUN npm install -g pnpm@12.31.0 && pnpm install --prod --frozen-lockfile
COPY server.js recipe-db.graphqls ./
USER node
EXPOSE 4100
HEALTHCHECK --interval=5s --timeout=2s --retries=12 CMD node -e "fetch('http://127.0.0.1:4100/health').then((response) => process.exit(response.ok ? 0 : 1)).catch(() => process.exit(1))"
CMD ["node", "server.js"]
