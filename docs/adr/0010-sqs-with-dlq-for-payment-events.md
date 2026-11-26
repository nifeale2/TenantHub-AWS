# ADR 0010: Build the payment event path on EventBridge, SNS and SQS with a dead-letter queue

**Status:** Accepted
**Date:** 2026-10-13 (recorded retrospectively against the as-built deployment)
**Related:** Diagram 5 (event-driven architecture), ADR 0003 (DynamoDB over RDS), `production-readiness.md`

## Context

A successful payment has consequences beyond recording the transaction: notifying the tenant, updating a project's state, and whatever a later feature wants to do on the same signal. Doing that work inside the HTTP request that confirms the payment couples unrelated failures together, so a failed notification surfaces as an error for a payment that actually succeeded.

The current application handles payments synchronously through Paystack's initialize and verify API calls, and acts on the verify response. That is appropriate for what the application does today.

The event path was therefore built **as infrastructure ahead of the application rather than as a refactor of it**, and that sequencing is deliberate. The asynchronous expansion of a payment flow is a design problem worth solving before it is needed, because the decisions that are expensive to change later, how events are routed, who may subscribe, and what happens to work that cannot be completed, are all made when the plumbing is laid rather than when the first consumer is written. Building the path first means a future consumer attaches to a chain whose failure semantics are already settled.

Three services were available, and they are layers with different jobs rather than competing options:

- **EventBridge** routes by content. A rule matches on the event's shape and delivers to targets, configured entirely on the EventBridge side.
- **SNS** fans out to subscribers. It maintains its own subscription registry, and every subscriber receives every message.
- **SQS** buffers and decouples. A consumer polls at its own pace, and a message stays until it is explicitly deleted.

## Decision

Build the chain as **EventBridge, then SNS, then SQS**, with a dead-letter queue behind the queue:

1. A custom event bus `tenanthub-events` receives `payment.success` events with source `tenanthub`.
2. A rule `tenanthub-payment-success` matches that pattern and targets the SNS topic `tenanthub-events`.
3. The topic carries two subscriptions: an email endpoint for human visibility, and the SQS queue `tenanthub-payment-events` for machine processing.
4. The queue has a redrive policy sending messages to `tenanthub-payments-dlq` after **`maxReceiveCount` 3**.
5. **Raw message delivery is enabled** on the SQS subscription, so the queue receives the event payload rather than the payload wrapped in SNS envelope JSON.

A separate scheduled rule `tenanthub-hourly-healthcheck` sits on the default bus, because **EventBridge scheduled rules cannot be attached to a custom bus**. That is a hard AWS constraint rather than a configuration choice, and it is why the scheduled rule and the routing rule live on different buses.

**Scope.** This ADR covers the event infrastructure and its failure semantics. Connecting the application's payment flow to it is deliberately out of scope and deferred: the synchronous Paystack path works, and rewriting a working payment flow to prove a pattern that is already demonstrated would be change for its own sake. The chain is verified end to end by publishing events directly, which exercises every routing and delivery decision this ADR makes.

Each layer earns its place. EventBridge decides what is interesting, SNS decides who hears about it, SQS decides when the work gets done. Collapsing them would mean giving up either content-based routing or the independence of consumer availability from producer availability.

The dead-letter queue is the part worth explaining, because it is the decision most event-driven designs leave undefined. SQS redelivers a message that is received but not deleted, on the assumption that a consumer which crashed mid-processing deserves another attempt. Unbounded, that means a message the consumer can never process, malformed, or referencing a tenant that no longer exists, is redelivered forever and occupies the consumer indefinitely. `maxReceiveCount` 3 bounds the retries, after which SQS moves the message to the DLQ where it can be inspected without blocking anything behind it. Three is a judgement: enough to ride out a transient fault, few enough that a genuinely bad message is set aside quickly.

## Alternatives Considered

### SNS to a Lambda subscription, no queue

Fan out from SNS straight to a Lambda function and rely on Lambda's own retry behaviour and failure destination.

Rejected because it couples delivery to processing. SNS retries on its own schedule and then discards, so a consumer unavailable for longer than the retry window loses messages outright. A queue holds messages until something collects them, which is the property that makes consumer availability independent of producer availability.

### EventBridge directly to SQS, no SNS

Simpler by one hop: the rule targets the queue, and the queue is the only consumer.

Rejected because the email subscription would have nowhere to attach. SNS is in this chain to fan out to more than one kind of subscriber, machine and human, from a single event. With one consumer and no notification requirement, this would be the better design.

### No DLQ, relying on the queue's retention period

Messages that cannot be processed would age out after the retention period with no further handling.

Rejected because it converts a processing failure into silent data loss on a delay, and because a poison message continues being redelivered for the whole retention window, occupying the consumer repeatedly. A DLQ turns an invisible failure into an inspectable one.

## Consequences

### Positive

- **The routing and delivery chain is verified working.** Publishing a test event with `put-events` returned `FailedEntryCount` 0, delivered the email notification, and left a correctly formatted raw message in the queue, confirmed by `receive-message`. Every link, pattern match, fan-out, raw delivery, and enqueue, has been exercised.
- **Failure handling is defined before there is anything to fail.** The question of what happens to work that cannot be completed is answered in the infrastructure, so a future consumer inherits a bounded retry policy and an inspection point rather than having to design one.
- **A consumer can be absent without losing events.** Messages accumulate in the queue, which is the practical difference between a queue and a notification.
- **Raw message delivery keeps future consumers simple.** Without it, every consumer would unwrap SNS envelope JSON before reaching the payload. A small decision that removes a parsing step from every consumer ever written against this queue.
- **Subscribers can be added without touching the producer.** A new queue or a second email endpoint attaches to the topic with no change to the EventBridge rule or anything upstream.
- **The expansion path is short.** Connecting the application means publishing one event from the payment handler and writing a consumer that polls the queue. The routing, the fan-out and the failure semantics are already settled and tested.

### Negative and current limits

- **The DLQ path is configured but cannot be exercised yet.** A DLQ receives messages only when a consumer takes delivery and fails to delete three times. With no consumer polling, `maxReceiveCount` never increments and messages rest in the main queue until retention expires. The redrive policy is correct and untested, and it stays untested until the first consumer exists. Worth stating precisely rather than describing the queue as having working dead-letter handling.
- **The chain is driven by hand, not by the application.** Events are published with `put-events` rather than by the payment handler. This is the deferred scope described above rather than a gap discovered after the fact, but a reader should not assume a live payment produces an event today.
- **The EventBridge target has no dead-letter queue of its own.** The rule's target configuration shows none, so an event EventBridge cannot deliver to SNS after its retries is lost before reaching any queue. Failure handling covers the SQS leg and leaves the EventBridge leg uncovered, which is an asymmetry worth closing when the path goes live.
- **The scheduled rule has no target.** `tenanthub-hourly-healthcheck` exists to establish scheduled triggering and to document the custom-bus constraint, and nothing is attached to act on it. It is the placeholder for a periodic health or reconciliation job, and it does nothing until one is written.
- **Ordering is not guaranteed.** Standard SQS rather than FIFO, so messages may arrive out of order and may be delivered more than once. Correct for this workload on the condition that any consumer is written to be idempotent, which is a requirement the first consumer inherits.
- **A DLQ with nothing watching it is a silent failure mode in waiting.** A CloudWatch alarm on the DLQ's `ApproximateNumberOfMessagesVisible` belongs with the first consumer, otherwise a message landing there would go unnoticed.
