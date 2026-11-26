import 'reflect-metadata';
import { createApp } from './app';
import { container } from './utils/di/container';
import { TYPES } from './utils/di/types';
import { OutboxRelay } from './infra/outbox/outbox-relay';

const PORT = Number(process.env.PORT ?? 3000);

const app = createApp();

app.listen(PORT, () => {
  console.log(`catalogue-service listening on port ${PORT}`);
});

// Relays rows written by MongoProductRepository/MongoCategoryRepository to
// the broker on its own schedule — see infra/outbox/outbox-relay.ts.
container.get<OutboxRelay>(TYPES.OutboxRelay).start();
