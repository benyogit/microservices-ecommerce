# Catalogue Service

Manages the product catalogue, including products and categories. Persists
to MongoDB and publishes domain events to Kafka on create/delete, via a
transactional outbox (see "Transactional outbox" below) rather than a
direct publish call.

## Structure

- `features/product/` — `ProductRepository` interface +
  `MongoProductRepository`, `ProductService` (business logic + Kafka
  events), `ProductController`, routes, `product.schema.ts` (zod, request
  validation), and `product.events.ts` (zod, Kafka event payload
  validation)
- `features/category/` — same shape as `features/product/`, for categories
- `features/` holds domain code, one self-contained folder per resource
  (controller + routes + service + repository + schema together) rather
  than splitting by technical layer — a domain-first layout that scales
  better as more resources are added, and keeps everything needed to
  understand or extract one resource in one place
- `infra/db/mongo.ts` — injectable `MongoConnection`, including
  `withTransaction` for the multi-document transactions the outbox needs
- `infra/outbox/` — `OutboxRepository`/`MongoOutboxRepository` (the
  `outbox_events` collection) and `OutboxRelay` (the poller that actually
  publishes); see "Transactional outbox" below
- `EventPublisher` / `KafkaEventPublisher` / `RabbitMQEventPublisher` now
  live in `../packages/event-bus`, not here — they were
  byte-for-byte identical (or near enough) between this service and
  cart-service, so they were extracted into a shared npm workspace
  package rather than kept duplicated. See that package's README for
  what's there and why the rest of `infra/` (Mongo, S3) stays
  service-specific and un-shared.
- `utils/di/container.ts` picks `KafkaEventPublisher` or
  `RabbitMQEventPublisher` via `EVENT_BUS` (`kafka` default, or
  `rabbitmq`) — see Configuration below
- `infra/storage/media-storage.ts` — `MediaStorage` interface: a signed
  URL to upload an image/video to (`getUploadUrl`) and the public/CDN URL
  to read it back (`getPublicUrl`), without the service caring which
  provider is behind it (S3, Azure Blob, ...). `Product.images` persists
  only storage keys (`string[]`) — never the resolved URL, since that
  would go stale if the bucket/CDN domain ever changes. `ProductService`
  maps keys to `{ key, url }` via `getPublicUrl` at response time, so the
  HTTP API still returns a usable URL per image without storing one.
- `infra/storage/s3-media-storage.ts` — `S3MediaStorage`, the current
  `MediaStorage` implementation (S3 presigned PUT URLs)
- `utils/http/asyncHandler.ts` — wraps async route handlers so rejected
  promises reach Express's error middleware instead of crashing the process
- `utils/http/validate.ts` — `validateBody(schema)` middleware: 400s with
  field-level errors on an invalid request body, otherwise replaces
  `req.body` with the parsed/typed value
- `utils/di/types.ts` / `utils/di/container.ts` — Inversify DI: symbol
  tokens and the composition root binding each interface to its current
  implementation
- `utils/` holds this kind of internal wiring/helpers; `infra/` is
  reserved for layers that talk to an outer service (Mongo, Kafka, S3)
- `app.ts` — builds the Express app, mounts the routers, and serves the
  OpenAPI spec at `GET /openapi.yaml` and the AsyncAPI spec at
  `GET /asyncapi.yaml`
- `server.ts` — starts the HTTP server
- `index.ts` — single shared entry point re-exporting `product` and
  `category`, so each subfolder doesn't need its own duplicate `index.ts`
- `openapi.yaml` — the OpenAPI 3.0 spec for this service's HTTP API
- `asyncapi.yaml` — the AsyncAPI 3.1 spec for the Kafka events this
  service publishes

## Dependency injection

Repositories, the outbox, the event publisher, and media storage are
bound behind interfaces (`ProductRepository`, `CategoryRepository`,
`OutboxRepository`, `EventPublisher`, `MediaStorage`) in
`utils/di/container.ts`, and constructor-injected into services,
repositories, and controllers via Inversify (`@injectable()` /
`@inject()`). To
add caching or swap S3 for Azure Blob, implement the relevant interface
and change its binding in `container.ts` — no changes needed in the
services or controllers. `EventPublisher` already has two real
implementations (Kafka, RabbitMQ) picked at startup via `EVENT_BUS`,
rather than needing a code change at all.

## HTTP API

| Method | Path             | Description       |
| ------ | ---------------- | ------------------ |
| GET    | `/health`         | Liveness check      |
| GET    | `/products`      | List/search products — optional `categoryId`, `q`, `minPrice`, `maxPrice` query params, combinable |
| GET    | `/products/:id`  | Get a product      |
| POST   | `/products`      | Create a product (validated body); returns `{ product, imageUploadUrl }` — the client uploads the product's first image directly to `imageUploadUrl` (a signed PUT URL) |
| DELETE | `/products/:id`  | Delete a product    |
| POST   | `/products/:id/images` | Add another image to a product (validated body, optional `contentType`); returns `{ image, uploadUrl }` |
| GET    | `/categories`     | List categories     |
| GET    | `/categories/:id` | Get a category      |
| POST   | `/categories`     | Create a category (validated body) |
| DELETE | `/categories/:id` | Delete a category    |
| GET    | `/openapi.yaml`   | The OpenAPI 3.0 spec for this API |
| GET    | `/asyncapi.yaml`  | The AsyncAPI 3.1 spec for the events this service publishes |

Run with `npm run dev` (or `npm run build && npm start`). Listens on `PORT`
(default `3000`).

## Request validation

`POST /products` and `POST /categories` validate the request body against
a zod schema (`features/product/product.schema.ts`,
`features/category/category.schema.ts`) via the `validateBody` middleware.
`GET /products`'s query params are validated the same way via
`validateQuery` (e.g. rejects `minPrice > maxPrice`, non-numeric prices).
An invalid request gets a `400` with field-level errors instead of
reaching the service/repository layer.

## Product/category relationship

`Category` has no reference to products at all. `Product.categoryIds` is
a bounded array (a product realistically has a handful of categories),
which is the side MongoDB modeling favors for this kind of many-to-many:
storing the reverse (`Category.productIds`) would make each category
document an unbounded, frequently-contended array as products are added.
"Products in category X" is a query, not a stored relationship:
`GET /products?categoryId=X`.

That query — plus `q` (text search) and price range — is served by one
compound index on the products collection:
`{ categoryIds: 1, name: 'text', description: 'text' }`, lazily created
by `MongoProductRepository` on first use. MongoDB allows non-text fields
in a text index as long as they're used for equality matches, which is
exactly what `categoryIds: categoryId` is, so category filtering and text
search share a single index instead of needing two separate lookups.

## OpenAPI

`openapi.yaml` at the service root is the source of truth for this
service's HTTP API and is served live at `GET /openapi.yaml`, so other
services (an API gateway, a client generator, another team) can fetch it
without needing this repo. Keep it in sync with
`features/product/product.routes.ts` / `features/category/category.routes.ts`
and the zod schemas when the API changes.

## Configuration

| Env var          | Default                  |
| ----------------- | ------------------------ |
| `MONGO_URI`       | `mongodb://localhost:27017` |
| `MONGO_DB_NAME`    | `catalogue`               |
| `EVENT_BUS`        | `kafka` (or `rabbitmq`)   |
| `KAFKA_BROKERS`    | `localhost:9092`          |
| `KAFKA_CLIENT_ID`  | `catalogue-service`       |
| `RABBITMQ_URL`           | `amqp://localhost:5672`   |
| `RABBITMQ_EXCHANGE`      | `domain-events`           |
| `RABBITMQ_CONNECT_TIMEOUT_MS` | `5000`              |
| `PRODUCT_TOPIC`    | `catalogue.product`       |
| `CATEGORY_TOPIC`   | `catalogue.category`      |
| `STORAGE_BUCKET`   | `catalogue-media`         |
| `AWS_REGION`       | `us-east-1`               |
| `STORAGE_UPLOAD_URL_TTL_SECONDS` | `900`       |
| `STORAGE_PUBLIC_BASE_URL` | unset — falls back to the bucket's S3 URL |
| `OUTBOX_POLL_INTERVAL_MS` | `2000`                |
| `OUTBOX_BATCH_SIZE`       | `20`                  |

`KAFKA_*` vars are only read when `EVENT_BUS=kafka`; `RABBITMQ_*` only
when `EVENT_BUS=rabbitmq`. `PRODUCT_TOPIC`/`CATEGORY_TOPIC` are used
either way — as a Kafka topic, or as the RabbitMQ routing key.

`STORAGE_PUBLIC_BASE_URL` lets you put a CDN (e.g. CloudFront) in front of
the bucket; when unset, `getPublicUrl` returns the bucket's own S3 URL.

AWS credentials for `S3MediaStorage` are picked up from the standard AWS
SDK credential chain (env vars, shared config, instance/task role) — none
are hardcoded here.

## Events published

- `PRODUCT_TOPIC` (default `catalogue.product`): `product.created`,
  `product.deleted`, `product.image_added`
- `CATEGORY_TOPIC` (default `catalogue.category`): `category.created`, `category.deleted`

Every event is validated against a zod schema (`product.events.ts`,
`category.events.ts`) immediately before it's handed to the repository to
enqueue — a bug that would silently put a malformed event on the wire
throws instead, the same way `validateBody` catches a malformed HTTP
request before it reaches a service.

## Transactional outbox

`ProductService`/`CategoryService` never call `EventPublisher` directly.
A naive "write to Mongo, then publish" sequence has a gap: a crash (or a
broker that's briefly down) between the two either loses the event
entirely, or — if the write failed but publish still ran — puts an event
on the wire for a change that never happened. Neither write nor publish
alone is atomic with the other.

Instead, `MongoProductRepository`/`MongoCategoryRepository` write the
domain document **and** a row describing the event into MongoDB inside a
single multi-document transaction (`MongoConnection.withTransaction`, used
by `insert`/`delete`/`addImage`) — the event row lives in a separate
`outbox_events` collection (`infra/outbox/outbox-repository.ts`). Either
both commit or neither does; it's never possible to have the domain change
without a durable promise to publish its event, or vice versa.

A single `OutboxRelay` (`infra/outbox/outbox-relay.ts`, started once in
`server.ts`) polls `outbox_events` for unpublished rows
(`OUTBOX_POLL_INTERVAL_MS`, batch size `OUTBOX_BATCH_SIZE`) and is the only
remaining caller of `EventPublisher` in this service. This gets
**at-least-once** delivery, not exactly-once: if the process dies after
`publish()` but before marking the row published, the next poll
republishes it — any consumer of these events needs to be idempotent
regardless, which is already true of any realistic Kafka/RabbitMQ
consumer. What the outbox actually buys is that an event can never be
silently dropped.

The relay runs in-process (in the same container as the HTTP server),
not as a separate deployment — a deliberate, documented simplification
for this service's current scale rather than a missing feature. Splitting
it into its own worker would only matter once relay throughput needs to
scale independently of HTTP traffic.

**Requires Mongo to run as a replica set** (even a single-node one) —
multi-document transactions don't work against a standalone `mongod`.
`services/docker-compose.yml` and `k8s/10-mongo.yaml` run Mongo with
`--replSet rs0` and auto-initiate it via a healthcheck/readiness probe
(`rs.initiate()`, idempotent — a no-op once already initiated), so nothing
needs to be run by hand after `docker compose up` or applying the k8s
manifests.

## AsyncAPI

`asyncapi.yaml` documents these events the way `openapi.yaml` documents
the HTTP API — channels, messages, and payload schemas matching the zod
schemas above — and is served live at `GET /asyncapi.yaml`, so a consumer
service can discover the event contract without reading this repo's code.
Keep it in sync with `features/product/product.events.ts` /
`features/category/category.events.ts` when an event's shape changes.

## Auth

This service performs no JWT/auth validation of its own — authentication
and authorization are handled upstream by an API gateway (e.g. AWS API
Gateway) or another dedicated service before requests reach it.

## Docker

`Dockerfile` is multi-stage:

- `development` — full `node_modules`, source mounted at runtime, runs
  `npm run dev` (`ts-node-dev`, hot reload on file change)
- `build` — installs deps and compiles TypeScript to `dist/`
- `production` — copies only `dist/` and production deps into a fresh
  `node:20-alpine`, runs as the non-root `node` user, and exposes a
  `HEALTHCHECK` against `GET /health`

**Local development** (whole stack, with hot reload):

```
docker compose up
```

Run from **`services/`** (the parent of this directory), not here —
`docker-compose.yml` lives there, since cart-service needs to reach
catalogue-service and both need to share Kafka, so local dev brings up
the whole stack (Mongo, Kafka, Redis, catalogue-service, cart-service)
together rather than each service having its own isolated compose file.
It builds the `development` target with this directory bind-mounted into
the container (so edits on the host reload the running server).
`packages/event-bus` is baked into the image at build time, not
bind-mounted — editing it needs `docker compose build catalogue-service`,
not just a save. The API is at `http://localhost:3000`.

**Cloud / production image** (also run from **`services/`** — this
`Dockerfile`'s build context is that folder, since it depends on the
sibling `packages/event-bus`):

```
cd services
docker build --target production -f catalogue-service/Dockerfile -t catalogue-service .
docker run -p 3000:3000 --env-file .env catalogue-service
```

Point `MONGO_URI`, `KAFKA_BROKERS`, `STORAGE_BUCKET`, etc. (see
Configuration above) at real infrastructure via env vars — none of it is
hardcoded.
