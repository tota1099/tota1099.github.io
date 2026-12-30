---
title: "Orchestration vs. Choreography: who runs a distributed workflow"
slug: orchestration-vs-choreography
date: 2027-01-26T09:00:00-03:00
description: "The same refund written with orchestration and with choreography, in Rails: the happy path, an error midway, how to choose, and when to mix the two."
categories:
  - Architecture
tags:
  - architecture-series
  - software-architecture
  - distributed-workflow
  - orchestration
  - choreography
  - microservices
  - events
  - ruby-on-rails
---

{{< callout type="info" >}}
This post is part of a series on software architecture patterns, antipatterns, and pitfalls. [See all posts in the series](/en/tags/architecture-series/).
{{< /callout >}}

The [previous post](/en/2027/01/19/frozen-caveman/) closed the granularity section, about the size of each part of the system. Now we start on **distributed workflow**: once the parts have been separated for good reasons, how do you get them to work together on an operation that crosses several of them?

There are two basic styles of answer:

- **Orchestration:** one component knows the whole workflow and tells each service to do its part.
- **Choreography:** nobody is in command. Each service reacts to events and publishes its own, and the workflow is the result of those reactions.

Unlike in the previous posts, there's no villain here. Both are legitimate patterns, and the trouble starts when one of them is chosen out of habit. To compare them fairly, I'll write the same operation in both styles and break it at the same point.

## The scenario: a refund

I'm staying with the fictional payments platform from the [granularity post](/en/2027/01/12/microservice-all-the-things-grains-of-sand-swarm-of-gnats/), embedded in business management systems (ERPs). There, confirming a payment ended up as a single transaction inside a modular monolith. A **refund** is different, because it crosses services that have a reason to be separate:

1. **Payments** marks the charge as `refund_pending` and holds the amount in the merchant's ledger.
2. **Banking**, the bank integration service, returns the money to the payer. It's slow and may time out.
3. **Invoices** cancels the invoice. It may refuse, for example because the deadline has passed.
4. **ERP** reopens or settles the receivable, depending on the case.
5. **Notifications** tells the payer.

Step 1 is local and identical in both styles:

```ruby
class RequestRefund
  class NotRefundable < StandardError; end

  def call(charge)
    charge.with_lock do # opens a transaction and locks the charge
      next charge.refunds.last if charge.refund_pending? # the merchant clicked twice
      raise NotRefundable unless charge.paid?

      refund = Refund.create!(charge: charge, amount_cents: charge.amount_cents, status: "pending")
      charge.update!(status: "refund_pending")
      Ledger.hold( # raises if the balance is too low
        merchant_id: charge.merchant_id,
        refund_id: refund.id,
        amount_cents: refund.amount_cents
      )
      OutboxEvent.create!(
        name: "refund.requested",
        payload: { refund_id: refund.id, charge_id: charge.id, amount_cents: refund.amount_cents }
      )
      refund
    end
  end
end
```

To keep things simple, refunds are always for the full amount. The event goes out through the [outbox](/en/2026/12/15/acid-base-architecture-quantum-events-messages/), so there's never a hold without a refund under way. The difference between the styles is **who reacts to `refund.requested`, and how much they know about the rest**.

![The same refund in both styles. With orchestration, Payments sends four numbered commands: return the money to Banking, cancel the invoice to Invoices, reopen the receivable to the ERP, and notify the payer to Notifications. With choreography, Payments publishes refund.requested, Banking reacts and publishes bank_refund.completed, Payments reacts and publishes payment.refunded to a topic that Invoices, ERP, and Notifications listen to](/media/diagramas/orquestracao-coreografia-en.svg)

## Orchestration

With orchestration, the payments service itself listens to `refund.requested` and enqueues a job, which is the orchestrator:

```ruby
class RefundOrchestrationJob < ApplicationJob
  class BankStillProcessing < StandardError; end

  retry_on ClientTimeout, BankStillProcessing, wait: 5.minutes, attempts: 50 do |job, _error|
    # Running out of attempts doesn't prove it failed: the hold stays, and someone investigates
    job.arguments.first.update!(status: "needs_attention")
  end

  def perform(refund)
    return if refund.completed? || refund.rejected?

    key = "refund-#{refund.id}" # each service stores the key and returns the same result if it comes again

    bank = BankingClient.refund(
      charge_id: refund.charge_id,
      amount_cents: refund.amount_cents,
      idempotency_key: key
    )
    raise BankStillProcessing if bank.processing?
    return RejectRefund.new.call(refund, reason: bank.reason) if bank.refused?

    ConfirmRefund.new.call(refund)

    InvoicesClient.cancel(charge_id: refund.charge_id, idempotency_key: key)
    ErpClient.reopen_receivable(charge_id: refund.charge_id, idempotency_key: key)
    NotificationsClient.refund_completed(charge_id: refund.charge_id, idempotency_key: key)

    refund.update!(status: "completed")
  end
end
```

Its great virtue is in plain sight: **you can read the refund from top to bottom**. The order, the conditions, and what happens when the bank refuses are all in one file.

`ConfirmRefund` does the local part, once the money has gone back:

```ruby
class ConfirmRefund
  def call(refund)
    refund.with_lock do
      next if refund.confirmed_at? # already done in an earlier attempt

      Ledger.settle_hold(refund_id: refund.id) # the hold becomes a final debit
      refund.charge.update!(status: "refunded")
      refund.update!(status: "confirmed", confirmed_at: Time.current)
    end
  end
end
```

`RejectRefund` is its mirror image: it releases the hold, returns the charge to `paid`, and marks the refund as `rejected`, also in one transaction.

### The timeout with an unknown outcome

If `BankingClient.refund` times out, the money may or may not have been returned. The orchestrator doesn't try to guess: it raises the error, the job runs again from the start, and it repeats the call **with the same key**. If the request had already been accepted, the banking service returns the existing result instead of issuing another refund. If the bank at the far end doesn't accept idempotency keys, it's up to the banking service to check the status before resending.

This applies to every step. That's why this orchestrator can start over without knowing where it stopped: repeating is safe. It's the simplest solution that works, and it has a limit. With slow steps or human decisions along the way, it needs to record where it is, which is the subject of the next post.

The serious mistake would be to treat a timeout as a refusal and release the hold. The merchant could then withdraw money that has already gone back to the payer.

### Orchestrating doesn't mean synchronous HTTP

I used direct calls because they're easy to read. The orchestrator can also send commands through a queue and receive the replies later. What defines the style is **who decides the next step**, not the protocol.

One caution: the orchestrator isn't the place for everyone else's rules either. It knows the invoice has to be cancelled. Whether it's still within the deadline is for Invoices to know. When that rule moves up into the orchestrator, the services become tables with an API, and every change lands in the same place.

## Choreography

Now with nobody in command. The banking service listens to `refund.requested` directly:

```ruby
# Banking service
class RefundRequestedConsumer
  class StillProcessing < StandardError; end

  def handle(event)
    refund_id = event.payload.fetch("refund_id")

    result = BankGateway.refund(
      charge_id: event.payload.fetch("charge_id"),
      amount_cents: event.payload.fetch("amount_cents"),
      idempotency_key: "refund-#{refund_id}"
    )
    raise StillProcessing if result.processing? # the broker delivers it again later

    OutboxEvent.create!(
      name: result.refused? ? "bank_refund.refused" : "bank_refund.completed",
      payload: { refund_id: refund_id, reason: result.reason }
    )
  end
end
```

Payments listens for the answer:

```ruby
# Payments service
class BankRefundConsumer
  def handle(event)
    refund = Refund.find(event.payload.fetch("refund_id"))

    case event.name
    when "bank_refund.completed" then ConfirmRefund.new.call(refund)
    when "bank_refund.refused"   then RejectRefund.new.call(refund, reason: event.payload["reason"])
    end
  end
end
```

And `ConfirmRefund` now tells the world what happened, inside the same transaction:

```ruby
# Last line of the with_lock block, in ConfirmRefund
OutboxEvent.create!(
  name: "payment.refunded",
  payload: { refund_id: refund.id, charge_id: refund.charge_id, amount_cents: refund.amount_cents }
)
```

Invoices, ERP, and notifications all listen to `payment.refunded`, each on its own:

```ruby
# ERP integration service
class PaymentRefundedConsumer
  def handle(event)
    Erp.reopen_receivable(
      charge_id: event.payload.fetch("charge_id"),
      idempotency_key: "refund-#{event.payload.fetch('refund_id')}"
    )
  end
end
```

Notice that the key uses the `refund_id`, not the event id. If Banking crashes after saving the event and before acknowledging the message, it will process `refund.requested` again and publish a second `bank_refund.completed`, with a different id. The business key recognizes that it's the same refund.

The virtues here are different:

- **Whatever doesn't depend on order runs at the same time.** The payer is notified without waiting for the invoice.
- **A failure stays isolated.** If the ERP goes down, its events pile up and the others carry on.
- **Adding an interested party is easy.** If fraud detection wants to know about refunds, it subscribes to `payment.refunded`, and Payments doesn't change.

The price is that **the workflow isn't written down anywhere**. To find out what happens in a refund, you have to look up who subscribes to each event, service by service. Martin Fowler gives this warning in [What do you mean by "Event-Driven"?](https://martinfowler.com/articles/201701-event-driven.html): it's easy to build nicely decoupled systems and, without noticing, lose sight of the larger flow.

## The same error in both styles

The happy path flatters any design. So here's the error: **the money has already been returned, and Invoices refuses the cancellation because the deadline has passed**.

Retrying doesn't help, because the answer will be the same. Undoing the refund isn't reasonable either, since the payer has received the money. The business decided this: the refund goes ahead, and a task is opened for the tax team to sort out some other way.

With orchestration, the decision fits right where the step happens:

```ruby
invoice = InvoicesClient.cancel(charge_id: refund.charge_id, idempotency_key: key)
if invoice.refused?
  # unique index on refund_id: repeating the job doesn't open another task
  FiscalTask.create_or_find_by!(refund_id: refund.id) { |task| task.reason = invoice.reason }
end
```

One file, one deploy. Whoever reads the workflow sees the exception too.

With choreography, Invoices publishes a new fact, `invoice.cancellation_refused`, and someone has to listen to it:

```ruby
# Payments service
class InvoiceCancellationRefusedConsumer
  def handle(event)
    FiscalTask.create_or_find_by!(refund_id: event.payload.fetch("refund_id")) do |task|
      task.reason = event.payload.fetch("reason")
    end
  end
end
```

The code is as short as the other version. The difficulty is in what surrounds it:

- **Someone has to remember to listen.** If nobody subscribes to the event, nothing breaks and no alert fires. The invoice is just wrong.
- **Someone has to own it.** I put the task in Payments, but it could live in Invoices. In the orchestrated code, that conversation happens naturally. Here, someone has to start it.
- **Each new error can create a new connection.** If the message to the payer has to change because of the invoice, Notifications will also have to listen to this event and deal with arrival order.

Then there's the failure with no answer. If the ERP consumer runs out of attempts, the message goes to *its own* dead letter queue. Payments never finds out. "Which refunds have been stuck for more than an hour, and at which step?" is answered in the orchestrated version with a query and one job's log. In the choreographed one, it means gathering information from several services. There are ways to solve this, and they're the subject of the next post.

## And when the workflow changes?

People often say choreography is easier to change. It depends on the change:

**"Fraud detection wants to know about refunds."** Choreography wins. A new consumer comes in, and nobody else is touched. With orchestration, Payments gains one more call, one more client, and one more deploy.

**"Above a certain amount, only return the money after the invoice is cancelled."** Orchestration wins: the call moves, behind a condition. With choreography, Banking stops always reacting to `refund.requested`, Invoices starts reacting to it in some cases, and the two have to agree on the threshold. That means coordinated deploys, with refunds in flight.

In other words: **choreography makes it easy to add reactions; orchestration makes it easy to change the sequence**. In both, a change of order still has to account for refunds that started on the old version.

## The trade-offs side by side

| | Orchestration | Choreography |
|---|---|---|
| **Who knows the workflow** | The orchestrator | Nobody, not in full |
| **Typical communication** | Commands: "do this" | Events: "this happened" |
| **Direction of coupling** | The orchestrator knows the participants | Whoever reacts knows the others' events |
| **Error handling** | Centralized | Spread out, one event per exception |
| **Changing the order** | One place | Several services |
| **Adding an interested party** | The orchestrator changes | The publisher doesn't change |
| **Availability** | Orchestrator down, workflow down | Each part carries on alone, but the broker is critical |
| **Performance** | The orchestrator can become a bottleneck | Naturally parallel |
| **To operate it** | Monitor the orchestrator | Correlation id, traces, and DLQs in every service |
| **Typical risk** | Hoarding other services' rules | A workflow nobody can explain |

The coupling row deserves attention. Choreography doesn't remove coupling; it only changes its direction. If the business requires the invoice to be cancelled after the money is returned, that dependency exists in any design. *Software Architecture: The Hard Parts* calls this **semantic coupling**: the implementation can't reduce it, but it can make it worse.

## How to decide

Decide per workflow, not for the whole company. "We use events for everything here" is a habit. Five questions help:

1. **How many errors need a business decision?** This is the criterion that weighs most for me. An error fixed by a retry doesn't count. If several steps can be refused and each refusal leads down a different path, orchestrate.
2. **Does order matter?** Sequences and conditions call for orchestration. Independent reactions call for choreography.
3. **Will anyone ask "how is it going?"** If support has to answer that for a customer, having an owner for the workflow is cheaper.
4. **What changes more: the steps or the interested parties?** Steps, orchestration. Interested parties, choreography.
5. **Does volume or latency require the steps to run in parallel, with no central point?** Then choreography gains strength. But measure first: many business workflows never get close to an orchestrator's limit.

For the refund, the first three point to orchestration, at least as far as the invoice. From the ERP onward, the answer changes.

## Mixing the two

That's why the design I'd choose is a hybrid: **orchestrate the steps whose outcome changes the workflow, and publish an event for those who only need to know**.

```ruby
def perform(refund)
  return if refund.completed? || refund.rejected?

  key = "refund-#{refund.id}"

  bank = BankingClient.refund(
    charge_id: refund.charge_id,
    amount_cents: refund.amount_cents,
    idempotency_key: key
  )
  raise BankStillProcessing if bank.processing?
  return RejectRefund.new.call(refund, reason: bank.reason) if bank.refused?

  ConfirmRefund.new.call(refund) # publishes payment.refunded: ERP and notifications react

  invoice = InvoicesClient.cancel(charge_id: refund.charge_id, idempotency_key: key)
  if invoice.refused?
    FiscalTask.create_or_find_by!(refund_id: refund.id) { |task| task.reason = invoice.reason }
  end

  refund.update!(status: "completed")
end
```

ERP and notifications have left the orchestrator. The payer is told as soon as the money goes back, even if Invoices is down, and fraud detection can subscribe whenever it wants. In exchange, `completed` now means "money returned, and invoice either resolved or handed off". If the ERP fails, it's the ERP team that has to notice, with an alert on its own DLQ. Write that boundary down in the ADR, because it's the part that will be forgotten.

Another common mix follows domain boundaries: orchestration within a domain and choreography between domains. [Microsoft's documentation](https://learn.microsoft.com/en-us/azure/architecture/patterns/choreography) suggests something similar, with the caveat that it depends on complexity and team preference. It's a good starting point, but not a rule: our refund crosses domains and still needs an owner.

### Beware of the command in disguise

A bad hybrid usually starts like this: the team adopts events but still needs to give orders. Along comes `invoice.cancellation_needed`, published to a topic in the hope that Invoices will do its part. This is what Fowler describes as using an event as a passive-aggressive command. The workflow has an owner that won't admit it, and you're left with the coupling of orchestration and the visibility of choreography.

To detect it, ask: **if nobody reacts to this event, does the publisher have a problem?** If so, it's a command. Send it as a command, to a specific recipient, and handle the reply.

## How to get out of the wrong choice

**From choreography to orchestration.** The sign is needing a meeting to explain the workflow, or a script to find stuck operations. You can migrate gradually:

1. Put the same identifier (here, `refund_id`) in every event and measure how many workflows never finish.
2. Create a component that only listens and records progress. It doesn't command anything yet, but it can already answer "where did it stop?".
3. Hand it one decision at a time, starting with the one that fails most. Replace the event subscription with a command, only for new workflows, and let the old ones finish on the previous path.

During the switch, both paths may trigger the same step. The business idempotency key is what prevents a double refund.

**From orchestration to choreography.** The sign is the orchestrator changing every time someone wants to be notified. Start from the end of the workflow: publish the business event and remove, one by one, the calls whose result it ignores.

**What about adopting a tool first?** Temporal, Camunda, and AWS Step Functions take care of waiting, retries, and execution history. They're worth the investment when you have several long workflows. For a refund with two external steps, a job and a table will do, with one less platform to operate.

## Summing up

Orchestration makes the workflow explicit and concentrates responsibility. Choreography distributes responsibility and leaves the workflow implicit. The most useful question isn't "which one decouples more?" but **"when this workflow stops halfway, who will notice and who will decide?"**. If the answer has to be a specific person or service, give the workflow an owner. If each part can look after itself, let them react.

## Next post

Two loose ends remain. The first is where to keep the workflow's progress and what to do with the error nobody is waiting for: that's the next post, **[Explicit vs. Implicit Workflow State + Workflow Event](/en/2027/02/02/explicit-vs-implicit-workflow-state-workflow-event/)**. The second, undoing steps that have already been committed, comes after that, in [Compensating Updates](/en/2027/02/09/compensating-updates/).

## References

- Mark Richards, Neal Ford and Raju Gandhi, *Software Architecture Patterns, Antipatterns, and Pitfalls* (O'Reilly, 2026).
- Neal Ford, Mark Richards, Pramod Sadalage and Zhamak Dehghani, *Software Architecture: The Hard Parts* (O'Reilly, 2021), [chapter 11, on distributed workflows](https://www.oreilly.com/library/view/software-architecture-the/9781492086888/ch11.html).
- Martin Fowler, [What do you mean by "Event-Driven"?](https://martinfowler.com/articles/201701-event-driven.html), 2017.
- Bernd Rücker, [How to tame event-driven microservices](https://www.infoworld.com/article/2260429/how-to-tame-event-driven-microservices.html), InfoWorld, on balancing commands and events.
- Microsoft, [Choreography pattern](https://learn.microsoft.com/en-us/azure/architecture/patterns/choreography), Azure Architecture Center.
