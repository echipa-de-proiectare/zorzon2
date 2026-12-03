# The site image of compose.production.yml: the React/Vite build served by
# nginx (frontend/nginx.conf), built in CI for arm64. Build context: frontend/.
# No VITE_API_URL: src/site.js finds the API (admin.<domain>) from the hostname,
# so the same image works on the production names and on the temporary ones.
FROM docker.io/library/node:22-alpine AS build
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY . .
RUN npm run build

FROM docker.io/library/nginx:1.29-alpine
COPY --from=build /app/dist /usr/share/nginx/html
COPY nginx.conf /etc/nginx/conf.d/default.conf
EXPOSE 80
