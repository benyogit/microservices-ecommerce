import 'reflect-metadata';
import { createApp } from './app';

const PORT = Number(process.env.PORT ?? 3002);

const app = createApp();

app.listen(PORT, () => {
  console.log(`chatbot-service listening on port ${PORT}`);
});
