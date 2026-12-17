import { ChatTurn } from '../../features/chat/chat';

export interface ChatReply {
  text: string;
}

export interface ChatClient {
  reply(history: ChatTurn[], message: string): Promise<ChatReply>;
}
