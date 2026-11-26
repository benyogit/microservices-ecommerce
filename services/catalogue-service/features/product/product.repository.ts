import { injectable, inject } from 'inversify';
import { Collection, Filter } from 'mongodb';
import { TYPES } from '../../utils/di/types';
import { MongoConnection } from '../../infra/db/mongo';
import { OutboxEventInput } from '../../infra/outbox/outbox-event';
import { OutboxRepository } from '../../infra/outbox/outbox-repository';
import { Product } from './product';

const COLLECTION_NAME = 'products';

export interface ProductFilter {
  categoryId?: string;
  q?: string;
  minPrice?: number;
  maxPrice?: number;
}

export interface ProductRepository {
  findById(id: string): Promise<Product | null>;
  findAll(filter?: ProductFilter): Promise<Product[]>;
  // Each write takes the OutboxEventInput describing the event it causes,
  // and enqueues it in the SAME Mongo transaction as the write itself —
  // that's the outbox pattern: the domain change and the promise to
  // publish an event about it either both commit or neither does.
  insert(product: Product, event: OutboxEventInput): Promise<void>;
  delete(id: string, event: OutboxEventInput): Promise<void>;
  addImage(id: string, key: string, event: OutboxEventInput): Promise<void>;
}

@injectable()
export class MongoProductRepository implements ProductRepository {
  private indexesEnsured: Promise<void> | null = null;

  constructor(
    @inject(TYPES.MongoConnection) private readonly mongo: MongoConnection,
    @inject(TYPES.OutboxRepository) private readonly outbox: OutboxRepository,
  ) {}

  private async getCollection(): Promise<Collection<Product>> {
    const db = await this.mongo.connect();
    const collection = db.collection<Product>(COLLECTION_NAME);
    if (!this.indexesEnsured) {
      // Serves both `categoryIds: categoryId` (equality prefix) and
      // `$text: { $search: q }` (name/description) in one index, so
      // listProducts can filter by category and search text together.
      this.indexesEnsured = collection
        .createIndex(
          { categoryIds: 1, name: 'text', description: 'text' },
          { name: 'categoryIds_text' },
        )
        .then(() => undefined);
    }
    await this.indexesEnsured;
    return collection;
  }

  async findById(id: string): Promise<Product | null> {
    const collection = await this.getCollection();
    return collection.findOne({ id });
  }

  async findAll(filter?: ProductFilter): Promise<Product[]> {
    const collection = await this.getCollection();
    const query: Filter<Product> = {};

    if (filter?.categoryId) {
      query.categoryIds = filter.categoryId;
    }
    if (filter?.q) {
      query.$text = { $search: filter.q };
    }
    if (filter?.minPrice !== undefined || filter?.maxPrice !== undefined) {
      query.price = {};
      if (filter.minPrice !== undefined) query.price.$gte = filter.minPrice;
      if (filter.maxPrice !== undefined) query.price.$lte = filter.maxPrice;
    }

    return collection.find(query).toArray();
  }

  async insert(product: Product, event: OutboxEventInput): Promise<void> {
    const collection = await this.getCollection();
    await this.mongo.withTransaction(async (session) => {
      await collection.insertOne(product, { session });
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

  async addImage(id: string, key: string, event: OutboxEventInput): Promise<void> {
    const collection = await this.getCollection();
    await this.mongo.withTransaction(async (session) => {
      await collection.updateOne({ id }, { $push: { images: key } }, { session });
      await this.outbox.enqueue(event, session);
    });
  }
}
