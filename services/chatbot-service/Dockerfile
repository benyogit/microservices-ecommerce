# syntax=docker/dockerfile:1
#
# Build context is the `services/` folder (`docker build -f
# chatbot-service/Dockerfile .` from inside services/, or via
# services/docker-compose.yml) — this service is an npm workspace
# member, so `npm ci`/`npm install` need the workspace root's
# package.json/package-lock.json, even though, unlike
# catalogue-service/cart-service, it has no dependency on
# packages/event-bus (it publishes no events).

FROM node:20-alpine AS base
WORKDIR /app
COPY package.json package-lock.json ./
COPY chatbot-service/package.json chatbot-service/package.json

# ---- development: full deps, source mounted at runtime, hot reload ----
FROM base AS development
ENV NODE_ENV=development
RUN npm install
COPY chatbot-service chatbot-service
WORKDIR /app/chatbot-service
EXPOSE 3002
CMD ["npm", "run", "dev"]

# ---- build: compile this service to dist/ ----
FROM base AS build
RUN npm ci
COPY chatbot-service chatbot-service
RUN npm run build --workspace=chatbot-service

# ---- production: minimal runtime image, only dist/ + prod deps ----
FROM node:20-alpine AS production
WORKDIR /app
ENV NODE_ENV=production
ENV PORT=3002
COPY package.json package-lock.json ./
COPY chatbot-service/package.json chatbot-service/package.json
RUN npm ci --omit=dev
COPY --from=build /app/chatbot-service/dist chatbot-service/dist
WORKDIR /app/chatbot-service
EXPOSE 3002
USER node
HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
  CMD node -e "require('http').get('http://localhost:3002/health', r => process.exit(r.statusCode === 200 ? 0 : 1)).on('error', () => process.exit(1))"
CMD ["node", "dist/server.js"]
