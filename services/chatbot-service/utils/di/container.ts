import 'reflect-metadata';
import { Container } from 'inversify';
import { TYPES } from './types';
import { RedisConnection } from '../../infra/db/redis';
import { CatalogueClient } from '../../infra/catalogue/catalogue-client';
import { HttpCatalogueClient } from '../../infra/catalogue/http-catalogue-client';
import { ChatClient } from '../../infra/claude/chat-client';
import { AnthropicChatClient } from '../../infra/claude/anthropic-chat-client';
import {
  ChatHistoryRepository,
  RedisChatHistoryRepository,
} from '../../features/chat/chat-history.repository';
import { ChatService } from '../../features/chat/chat.service';
import { ChatController } from '../../features/chat/chat.controller';

const container = new Container();

container.bind<RedisConnection>(TYPES.RedisConnection).to(RedisConnection).inSingletonScope();
container
  .bind<CatalogueClient>(TYPES.CatalogueClient)
  .to(HttpCatalogueClient)
  .inSingletonScope();
container.bind<ChatClient>(TYPES.ChatClient).to(AnthropicChatClient).inSingletonScope();

container
  .bind<ChatHistoryRepository>(TYPES.ChatHistoryRepository)
  .to(RedisChatHistoryRepository)
  .inSingletonScope();
container.bind<ChatService>(TYPES.ChatService).to(ChatService).inSingletonScope();
container.bind<ChatController>(TYPES.ChatController).to(ChatController).inSingletonScope();

export { container };
