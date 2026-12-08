# syntax=docker/dockerfile:1

# ---- Build: compile the Angular app ----
FROM node:26-alpine AS build
WORKDIR /app
COPY package.json package-lock.json ./
RUN --mount=type=cache,target=/root/.npm npm ci
COPY angular.json tsconfig.json tsconfig.app.json ./
COPY public ./public
COPY src ./src
RUN npx ng build --configuration production

# ---- Runtime: static files + reverse proxy, non-root nginx ----
FROM nginxinc/nginx-unprivileged:stable-alpine AS runtime
# Upstream for /api/*; the nginx entrypoint substitutes it into the config template at start.
ENV BACKEND_URL=http://backend
# Export the pod's DNS servers as NGINX_LOCAL_RESOLVERS for the template's resolver directive.
ENV NGINX_ENTRYPOINT_LOCAL_RESOLVERS=1
COPY nginx/default.conf.template /etc/nginx/templates/default.conf.template
COPY nginx/security-headers.conf /etc/nginx/snippets/security-headers.conf
COPY --from=build /app/dist/intraday-market-data/browser /usr/share/nginx/html
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
  CMD wget -qO- http://127.0.0.1:8080/healthz >/dev/null || exit 1
