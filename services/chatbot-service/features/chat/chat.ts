// One turn of stored history. Deliberately just role + text — tool_use/
// tool_result blocks from a past turn are never replayed; each new
// message gets a fresh tool-use loop and can re-search if it needs to.
// Simpler than reconstructing full content-block history, and nothing
// here depends on a past turn's exact tool calls.
export interface ChatTurn {
  role: 'user' | 'assistant';
  text: string;
}

export interface ChatRequest {
  sessionId: string;
  message: string;
}

export interface ChatResponse {
  sessionId: string;
  reply: string;
}
