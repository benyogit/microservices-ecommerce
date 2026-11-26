import { injectable, inject } from 'inversify';
import { ClientSession, Collection } from 'mongodb';
import { randomUUID } from 'crypto';
import { TYPES } from '../../utils/di/types';
import { MongoConnection } from '../db/mongo';
import { OutboxEvent, OutboxEventInput } from './outbox-event';

const COLLECTION_NAME = 'outbox_events';

export interface OutboxRepository {
  // Must be called with a session that's part of the same transaction as
  // the domain write this event describes — that's what makes this an
  // outbox rather than just another place to lose events.
  enqueue(event: OutboxEventInput, session: ClientSession): Promise<void>;
  findUnpublished(limit: number): Promise<OutboxEvent[]>;
  markPublished(id: string): Promise<void>;
}

@injectable()
export class MongoOutboxRepository implements OutboxRepository {
  constructor(@inject(TYPES.MongoConnection) private readonly mongo: MongoConnection) {}

  private async getCollection(): Promise<Collection<OutboxEvent>> {
    const db = await this.mongo.connect();
    return db.collection<OutboxEvent>(COLLECTION_NAME);
  }

  async enqueue(event: OutboxEventInput, session: ClientSession): Promise<void> {
    const collection = await this.getCollection();
    const row: OutboxEvent = {
      id: randomUUID(),
      topic: event.topic,
      payload: event.payload,
      createdAt: new Date().toISOString(),
      publishedAt: null,
    };
    await collection.insertOne(row, { session });
  }

  async findUnpublished(limit: number): Promise<OutboxEvent[]> {
    const collection = await this.getCollection();
    return collection.find({ publishedAt: null }).sort({ createdAt: 1 }).limit(limit).toArray();
  }

  async markPublished(id: string): Promise<void> {
    const collection = await this.getCollection();
    await collection.updateOne({ id }, { $set: { publishedAt: new Date().toISOString() } });
  }
}
