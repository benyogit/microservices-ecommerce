import { Router } from 'express';
import { asyncHandler } from '../../utils/http/asyncHandler';
import { validateBody } from '../../utils/http/validate';
import { container } from '../../utils/di/container';
import { TYPES } from '../../utils/di/types';
import { ChatController } from './chat.controller';
import { chatRequestSchema } from './chat.schema';

export const chatRouter = Router();

const controller = container.get<ChatController>(TYPES.ChatController);

chatRouter.post('/', validateBody(chatRequestSchema), asyncHandler(controller.send));
