import { injectable, inject } from 'inversify';
import { TYPES } from '../../utils/di/types';
import { ChatHistoryRepository } from './chat-history.repository';
import { ChatClient } from '../../infra/claude/chat-client';
import { ChatResponse } from './chat';

@injectable()
export class ChatService {
  constructor(
    @inject(TYPES.ChatHistoryRepository) private readonly history: ChatHistoryRepository,
    @inject(TYPES.ChatClient) private readonly chatClient: ChatClient,
  ) {}

  async sendMessage(sessionId: string, message: string): Promise<ChatResponse> {
    const pastTurns = await this.history.getHistory(sessionId);
    const { text } = await this.chatClient.reply(pastTurns, message);

    await this.history.appendTurns(sessionId, [
      { role: 'user', text: message },
      { role: 'assistant', text },
    ]);

    return { sessionId, reply: text };
  }
}
