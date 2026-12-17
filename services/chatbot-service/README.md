# Chatbot Service

A storefront shopping assistant — answers product questions and searches
the catalogue, using Claude's tool use against catalogue-service's
existing HTTP API rather than duplicating product logic into the bot.

## Scope: read-only, on purpose

This service cannot add to a cart, place an order, or change anything —
it only ever calls catalogue-service's `GET` endpoints. That's a
deliberate first step, not an oversight: giving an LLM tool access to
*mutate* a customer's cart is a meaningfully bigger trust/safety
decision (a wrong or hallucinated tool call now has a real consequence,
not just a wrong answer), and belongs in its own follow-up once this is
solid, not bundled in from the start.

## Structure

- `features/chat/` — `chat.schema.ts` (zod request validation),
  `chat.service.ts` (orchestrates history + the model), `chat.controller.ts`,
  `chat.routes.ts`, `chat-history.repository.ts` (Redis-backed
  conversation history)
- `infra/claude/` — `ChatClient` interface + `AnthropicChatClient`, the
  only place this service calls the Anthropic API. Owns the tool
  definitions (`search_products`, `get_product`) and the tool-use loop
  (via the SDK's tool runner), so `ChatService` just asks for a reply —
  it doesn't know an LLM is involved
- `infra/catalogue/` — `CatalogueClient` interface + `HttpCatalogueClient`,
  the same sync-HTTP-call pattern cart-service already uses to reach
  catalogue-service, extended with a search method
- `infra/db/redis.ts` — injectable `RedisConnection`, same shape as
  cart-service's
- `utils/` — DI wiring and HTTP middleware, same pattern as the other
  services
- No `packages/event-bus` dependency, and no AsyncAPI spec — this
  service publishes no events; it only ever makes outbound read calls
  (to catalogue-service and to Claude) in response to an inbound HTTP
  request

## How a reply actually gets made

`POST /chat` with `{ sessionId, message }`:

1. Load this session's past turns from Redis (`chat:<sessionId>`, just
   `{role, text}` pairs — no raw tool-call content blocks are replayed;
   each new message gets a fresh tool-use loop and can re-search if it
   needs to, which is simpler than reconstructing exact prior tool
   state).
2. Hand the history + new message to `AnthropicChatClient`, which runs
   Claude's tool-use loop (`client.beta.messages.toolRunner`) with two
   tools, `search_products` and `get_product`, both backed by
   `HttpCatalogueClient` calls to catalogue-service — never fabricated.
3. Append the user message and the assistant's final reply back into
   Redis (`CHAT_SESSION_TTL_SECONDS`, default 30 min — a chat session is
   short-lived by nature, unlike a cart) and return `{ sessionId, reply }`.

## HTTP API

| Method | Path    | Description |
| ------ | ------- | ----------- |
| GET    | `/health` | Liveness check |
| POST   | `/chat`   | Send a message, get the assistant's reply — see `openapi.yaml` |
| GET    | `/openapi.yaml` | The OpenAPI 3.0 spec for this API |

Run with `npm run dev` (or `npm run build && npm start`). Listens on
`PORT` (default `3002`).

## Configuration

| Env var                   | Default                      |
| -------------------------- | ----------------------------- |
| `PORT`                      | `3002`                        |
| `ANTHROPIC_API_KEY`         | none — required, no local mock exists |
| `REDIS_URL`                 | `redis://localhost:6379`      |
| `REDIS_CONNECT_TIMEOUT_MS`  | `5000`                        |
| `REDIS_MAX_CONNECT_RETRIES` | `3`                           |
| `CHAT_SESSION_TTL_SECONDS`  | `1800` (30 min)               |
| `CHAT_MAX_HISTORY_TURNS`    | `20`                          |
| `CATALOGUE_SERVICE_URL`     | `http://localhost:3000`       |
| `CATALOGUE_REQUEST_TIMEOUT_MS` | `5000`                     |

`CHAT_MAX_HISTORY_TURNS` bounds how much a single session's history can
grow — older turns age out rather than one long-running conversation's
input tokens (and cost) growing without limit.

Authenticating to Claude follows the SDK's normal credential resolution
— set `ANTHROPIC_API_KEY`, or anything else `new Anthropic()` picks up
from the environment (see the Anthropic SDK docs). There's no fallback
for local dev the way catalogue-service's S3 credentials have a fake
placeholder — a real key is required even to run this locally.

## Model and cost

Uses `claude-opus-5-5` with `output_config: { effort: "low" }` —
chat/Q&A is a workload that does well at low effort, and this tunes
effort within the model rather than swapping to a cheaper one.
`max_tokens` is deliberately small (1024): a chat reply is meant to be
short, not a long-form answer. Every message still costs one or more
model calls (a search tool call plus the reply, typically), so this is
the one service in this repo whose running cost scales directly with
how much it's actually used — worth knowing if this is left up on a
public demo.

## What's deliberately not here yet

- **Mutating tools** (add to cart, start checkout) — see "Scope" above.
- **Rate limiting** — a public, unauthenticated `POST /chat` calling a
  paid external API per message has real abuse potential (someone
  scripting requests runs up the bill) with nothing here to stop it.
  Belongs at the gateway or here before this is exposed beyond a demo.
- **Streaming responses** — replies are returned as one JSON object,
  not SSE/chunked, matching this project's plain-REST style elsewhere.
  Fine for short replies; would need revisiting for a much chattier
  assistant.
- **An IRSA-style credential for `ANTHROPIC_API_KEY`** — it's a plain
  env var today, same category of gap as catalogue-service's S3
  credentials (see `terraform/README.md`'s "not yet built" list) —
  AWS Secrets Manager + an init step, or similar, would be the next
  step before this runs anywhere but a demo.
