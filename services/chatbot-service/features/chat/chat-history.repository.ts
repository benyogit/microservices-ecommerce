import { injectable, inject } from 'inversify';
import { TYPES } from '../../utils/di/types';
import { RedisConnection } from '../../infra/db/redis';
import { ChatTurn } from './chat';

// 30 minutes of inactivity — a storefront chat session is short-lived
// by nature (unlike a cart, which deliberately survives weeks of
// browsing gaps); letting it expire quickly keeps Redis from
// accumulating abandoned sessions.
const CHAT_SESSION_TTL_SECONDS = Number(process.env.CHAT_SESSION_TTL_SECONDS ?? 60 * 30);
// Bounds how much history (and therefore how many input tokens) one
// session can accumulate — older turns age out rather than the
// request growing without limit.
const MAX_HISTORY_TURNS = Number(process.env.CHAT_MAX_HISTORY_TURNS ?? 20);

export interface ChatHistoryRepository {
  getHistory(sessionId: string): Promise<ChatTurn[]>;
  appendTurns(sessionId: string, turns: ChatTurn[]): Promise<void>;
}

@injectable()
export class RedisChatHistoryRepository implements ChatHistoryRepository {
  constructor(@inject(TYPES.RedisConnection) private readonly redis: RedisConnection) {}

  private key(sessionId: string): string {
    return `chat:${sessionId}`;
  }

  async getHistory(sessionId: string): Promise<ChatTurn[]> {
    const client = await this.redis.connect();
    const raw = await client.get(this.key(sessionId));
    return raw ? (JSON.parse(raw) as ChatTurn[]) : [];
  }

  async appendTurns(sessionId: string, turns: ChatTurn[]): Promise<void> {
    const client = await this.redis.connect();
    const existing = await this.getHistory(sessionId);
    const updated = [...existing, ...turns].slice(-MAX_HISTORY_TURNS);
    await client.set(this.key(sessionId), JSON.stringify(updated), { EX: CHAT_SESSION_TTL_SECONDS });
  }
}
