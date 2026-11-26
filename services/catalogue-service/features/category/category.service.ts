import { injectable, inject } from 'inversify';
import { randomUUID } from 'crypto';
import { TYPES } from '../../utils/di/types';
import { Category } from './category';
import { CategoryRepository } from './category.repository';
import { categoryCreatedEventSchema, categoryDeletedEventSchema } from './category.events';

const CATEGORY_TOPIC = process.env.CATEGORY_TOPIC ?? 'catalogue.category';

@injectable()
export class CategoryService {
  constructor(@inject(TYPES.CategoryRepository) private readonly repository: CategoryRepository) {}

  async getCategory(id: string): Promise<Category | null> {
    return this.repository.findById(id);
  }

  async listCategories(): Promise<Category[]> {
    return this.repository.findAll();
  }

  async createCategory(input: Omit<Category, 'id'>): Promise<Category> {
    const category: Category = { id: randomUUID(), ...input };
    await this.repository.insert(category, {
      topic: CATEGORY_TOPIC,
      payload: categoryCreatedEventSchema.parse({ type: 'category.created', category }),
    });
    return category;
  }

  async removeCategory(id: string): Promise<void> {
    await this.repository.delete(id, {
      topic: CATEGORY_TOPIC,
      payload: categoryDeletedEventSchema.parse({ type: 'category.deleted', categoryId: id }),
    });
  }
}
