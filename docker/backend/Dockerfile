# The Strapi image of compose.production.yml, built in CI for arm64
# (.github/workflows/ci.yml) and pulled by the host. Build context: backend/.
# Secrets and the database settings come from .env at run time; uploads live
# in the media volume, on /app/public/uploads.
#
# Node 22: Strapi 5 supports 18 to 22, and 18 is out of support.
FROM docker.io/library/node:22-alpine AS build
WORKDIR /app
ENV NODE_ENV=production
COPY package.json package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY . .
# The admin panel, compiled once here instead of at every start.
RUN npm run build

FROM docker.io/library/node:22-alpine
WORKDIR /app
ENV NODE_ENV=production HOST=0.0.0.0 PORT=1338
COPY --from=build --chown=node:node /app /app
USER node
EXPOSE 1338
# Strapi directly, not through npm: it gets the stop signal and shuts down cleanly.
CMD ["node_modules/.bin/strapi", "start"]
