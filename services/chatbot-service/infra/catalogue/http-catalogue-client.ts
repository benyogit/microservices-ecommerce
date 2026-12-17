import { injectable } from 'inversify';
import { CatalogueClient, ProductSearchFilter, ProductSummary } from './catalogue-client';

const CATALOGUE_SERVICE_URL = process.env.CATALOGUE_SERVICE_URL ?? 'http://localhost:3000';
const CATALOGUE_REQUEST_TIMEOUT_MS = Number(process.env.CATALOGUE_REQUEST_TIMEOUT_MS ?? 5000);
// Caps what a search_products tool call can feed back to the model —
// catalogue-service itself has no result limit on GET /products, and
// returning everything it matches would blow up token usage for no
// benefit (the model only ever needs a handful of candidates per turn).
const MAX_SEARCH_RESULTS = 10;

interface CatalogueProductResponse {
  id: string;
  name: string;
  description: string;
  price: number;
  categoryIds: string[];
}

@injectable()
export class HttpCatalogueClient implements CatalogueClient {
  private async fetchJson<T>(path: string): Promise<T | null> {
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), CATALOGUE_REQUEST_TIMEOUT_MS);

    try {
      const response = await fetch(`${CATALOGUE_SERVICE_URL}${path}`, { signal: controller.signal });

      if (response.status === 404) return null;
      if (!response.ok) {
        throw new Error(`catalogue-service returned ${response.status} for ${path}`);
      }

      return (await response.json()) as T;
    } finally {
      clearTimeout(timeout);
    }
  }

  async searchProducts(filter: ProductSearchFilter): Promise<ProductSummary[]> {
    const params = new URLSearchParams();
    if (filter.query) params.set('q', filter.query);
    if (filter.categoryId) params.set('categoryId', filter.categoryId);
    if (filter.minPrice !== undefined) params.set('minPrice', String(filter.minPrice));
    if (filter.maxPrice !== undefined) params.set('maxPrice', String(filter.maxPrice));

    const products = await this.fetchJson<CatalogueProductResponse[]>(`/products?${params.toString()}`);
    return (products ?? []).slice(0, MAX_SEARCH_RESULTS).map(toSummary);
  }

  async getProduct(id: string): Promise<ProductSummary | null> {
    const product = await this.fetchJson<CatalogueProductResponse>(`/products/${encodeURIComponent(id)}`);
    return product ? toSummary(product) : null;
  }
}

function toSummary(product: CatalogueProductResponse): ProductSummary {
  return {
    id: product.id,
    name: product.name,
    description: product.description,
    price: product.price,
    categoryIds: product.categoryIds,
  };
}
