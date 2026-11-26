import { injectable, inject } from 'inversify';
import { Collection } from 'mongodb';
import { TYPES } from '../../utils/di/types';
import { MongoConnection } from '../../infra/db/mongo';
import { OutboxEventInput } from '../../infra/outbox/outbox-event';
import { OutboxRepository } from '../../infra/outbox/outbox-repository';
import { Category } from './category';

const COLLECTION_NAME = 'categories';

export interface CategoryRepository {
  findById(id: string): Promise<Category | null>;
  findAll(): Promise<Category[]>;
  insert(category: Category, event: OutboxEventInput): Promise<void>;
  delete(id: string, event: OutboxEventInput): Promise<void>;
}

@injectable()
export class MongoCategoryRepository implements CategoryRepository {
  constructor(
    @inject(TYPES.MongoConnection) private readonly mongo: MongoConnection,
    @inject(TYPES.OutboxRepository) private readonly outbox: OutboxRepository,
  ) {}

  private async getCollection(): Promise<Collection<Category>> {
    const db = await this.mongo.connect();
    return db.collection<Category>(COLLECTION_NAME);
  }

  async findById(id: string): Promise<Category | null> {
    const collection = await this.getCollection();
    return collection.findOne({ id });
  }

  async findAll(): Promise<Category[]> {
    const collection = await this.getCollection();
    return collection.find().toArray();
  }

  async insert(category: Category, event: OutboxEventInput): Promise<void> {
    const collection = await this.getCollection();
    await this.mongo.withTransaction(async (session) => {
      await collection.insertOne(category, { session });
      await this.outbox.enqueue(event, session);
    });
  }

  async delete(id: string, event: OutboxEventInput): Promise<void> {
    const collection = await this.getCollection();
    await this.mongo.withTransaction(async (session) => {
      await collection.deleteOne({ id }, { session });
      await this.outbox.enqueue(event, session);
    });
  }
}
