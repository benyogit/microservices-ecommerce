import { injectable } from 'inversify';
import { ClientSession, Db, MongoClient } from 'mongodb';

const MONGO_URI = process.env.MONGO_URI ?? 'mongodb://localhost:27017';
const MONGO_DB_NAME = process.env.MONGO_DB_NAME ?? 'catalogue';

@injectable()
export class MongoConnection {
  private client: MongoClient | null = null;
  private db: Db | null = null;

  async connect(): Promise<Db> {
    if (this.db) return this.db;
    this.client = new MongoClient(MONGO_URI);
    await this.client.connect();
    this.db = this.client.db(MONGO_DB_NAME);
    return this.db;
  }

  // Multi-document transactions require Mongo to be a replica set (even a
  // single-node one) — a standalone mongod rejects startTransaction with a
  // clear error. See docker-compose.yml / k8s/10-mongo.yaml for how the
  // replica set gets initiated.
  async withTransaction<T>(fn: (session: ClientSession) => Promise<T>): Promise<T> {
    await this.connect();
    const session = this.client!.startSession();
    try {
      let result: T | undefined;
      await session.withTransaction(async () => {
        result = await fn(session);
      });
      return result as T;
    } finally {
      await session.endSession();
    }
  }

  async disconnect(): Promise<void> {
    await this.client?.close();
    this.client = null;
    this.db = null;
  }
}
