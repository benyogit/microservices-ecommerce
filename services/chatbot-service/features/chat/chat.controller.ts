import { injectable, inject } from 'inversify';
import { Request, Response } from 'express';
import { TYPES } from '../../utils/di/types';
import { ChatService } from './chat.service';
import { ChatRequestInput } from './chat.schema';

@injectable()
export class ChatController {
  constructor(@inject(TYPES.ChatService) private readonly service: ChatService) {}

  send = async (req: Request, res: Response): Promise<void> => {
    const { sessionId, message } = req.body as ChatRequestInput;
    const response = await this.service.sendMessage(sessionId, message);
    res.json(response);
  };
}
