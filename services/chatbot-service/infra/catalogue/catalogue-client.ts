export interface ProductSummary {
  id: string;
  name: string;
  description: string;
  price: number;
  categoryIds: string[];
}

export interface ProductSearchFilter {
  query?: string;
  categoryId?: string;
  minPrice?: number;
  maxPrice?: number;
}

export interface CatalogueClient {
  searchProducts(filter: ProductSearchFilter): Promise<ProductSummary[]>;
  getProduct(id: string): Promise<ProductSummary | null>;
}
