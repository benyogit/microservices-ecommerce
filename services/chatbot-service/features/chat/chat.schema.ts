import { z } from 'zod';

// sessionId is client-generated (e.g. a UUID the storefront keeps in
// localStorage) and becomes a Redis key — bounded length/charset so a
// malformed value can't create an unbounded number of Redis keys or
// collide with another key pattern.
export const chatRequestSchema = z.object({
  sessionId: z
    .string()
    .min(1)
    .max(128)
    .regex(/^[A-Za-z0-9_-]+$/, 'sessionId may only contain letters, numbers, "-", and "_"'),
  message: z.string().min(1).max(2000),
});

export type ChatRequestInput = z.infer<typeof chatRequestSchema>;
