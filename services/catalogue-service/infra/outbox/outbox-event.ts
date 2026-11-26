// A row here is a promise: "this event will reach the broker eventually."
// It's only ever written in the same Mongo transaction as the domain
// write it describes (see MongoProductRepository/MongoCategoryRepository),
// so the two can never disagree — either both happen or neither does.
export interface OutboxEvent {
  id: string;
  topic: string;
  payload: Record<string, unknown>;
  createdAt: string;
  publishedAt: string | null;
}

export interface OutboxEventInput {
  topic: string;
  payload: Record<string, unknown>;
}
