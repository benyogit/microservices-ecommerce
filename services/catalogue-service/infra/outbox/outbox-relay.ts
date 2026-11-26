import { injectable, inject } from 'inversify';
import { EventPublisher } from '@microservices-ecommerce/event-bus';
import { TYPES } from '../../utils/di/types';
import { OutboxRepository } from './outbox-repository';

const OUTBOX_POLL_INTERVAL_MS = Number(process.env.OUTBOX_POLL_INTERVAL_MS ?? 2000);
const OUTBOX_BATCH_SIZE = Number(process.env.OUTBOX_BATCH_SIZE ?? 20);

// The only thing in this service that calls EventPublisher directly.
// Services write the domain change + the outbox row in one transaction
// and are done — this is what actually gets the event to the broker,
// on its own schedule, decoupled from the HTTP request that caused it.
@injectable()
export class OutboxRelay {
  private timer: NodeJS.Timeout | null = null;
  private polling = false;

  constructor(
    @inject(TYPES.OutboxRepository) private readonly outbox: OutboxRepository,
    @inject(TYPES.EventPublisher) private readonly eventPublisher: EventPublisher,
  ) {}

  start(): void {
    if (this.timer) return;
    this.timer = setInterval(() => {
      this.pollOnce().catch((err) => console.error('Outbox relay poll failed', err));
    }, OUTBOX_POLL_INTERVAL_MS);
  }

  stop(): void {
    if (this.timer) clearInterval(this.timer);
    this.timer = null;
  }

  private async pollOnce(): Promise<void> {
    // setInterval doesn't wait for a slow previous run to finish — this
    // guard is what actually prevents overlapping polls.
    if (this.polling) return;
    this.polling = true;
    try {
      const events = await this.outbox.findUnpublished(OUTBOX_BATCH_SIZE);
      for (const event of events) {
        // At-least-once, not exactly-once: if the process dies after
        // publish() but before markPublished(), the next poll republishes
        // it. Consumers of these events need to be idempotent regardless
        // — true of any Kafka/RabbitMQ consumer anyway. What the outbox
        // actually buys is that an event can never be silently lost.
        await this.eventPublisher.publish(event.topic, event.payload);
        await this.outbox.markPublished(event.id);
      }
    } finally {
      this.polling = false;
    }
  }
}
