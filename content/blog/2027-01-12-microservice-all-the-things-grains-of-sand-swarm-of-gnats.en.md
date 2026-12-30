---
title: "Microservice All the Things, Grains of Sand, and Swarm of Gnats: getting the size of the parts right"
slug: microservice-all-the-things-grains-of-sand-swarm-of-gnats
date: 2027-01-12T09:00:00-03:00
description: "Splitting for no reason, splitting too much, and firing too many events: three granularity problems, with Rails examples from a payments platform."
categories:
  - Architecture
tags:
  - architecture-series
  - software-architecture
  - antipatterns
  - pitfalls
  - granularity
  - microservices
  - events
  - ruby-on-rails
---

{{< callout type="info" >}}
This post is part of a series on software architecture patterns, antipatterns, and pitfalls. [See all posts in the series](/en/tags/architecture-series/).
{{< /callout >}}

The [previous post](/en/2027/01/05/stovepipe-vendor-king-overcentralization/) closed the "lack of architecture" section. Now we start on **granularity**, which deals with a single question: what's the right size for each part of the system?

Today's three problems are three ways to get that answer wrong:

- **Microservice All the Things:** splitting into services without a reason.
- **Grains of Sand:** splitting into services that are too small.
- **Swarm of Gnats:** firing too many events that are too detailed.

I'll tell all three as one continuous story, where each problem comes from trying to solve the previous one.

## The scenario

Picture a payments platform embedded in business management systems (ERPs). A merchant issues a charge from the ERP, their customer pays, and the platform has to **confirm the payment**: calculate the fee, mark the charge as paid, credit the net amount to the merchant's ledger, and notify the ERP, which settles the receivable.

The platform is fictional. It starts as a Rails monolith, with six devs:

```ruby
class ConfirmPayment
  def call(charge, paid_at:)
    charge.with_lock do      # opens a transaction and locks the charge
      next if charge.paid?   # the bank may report the same payment twice

      fee_cents = FeePolicy.for(charge.merchant).calculate(charge.amount_cents)

      charge.update!(status: "paid", paid_at: paid_at)
      LedgerEntry.create!(
        merchant: charge.merchant,
        charge: charge,
        amount_cents: charge.amount_cents - fee_cents
      )
      ErpNotification.create!(charge: charge) # a job reads this table and notifies the ERP
    end
  end
end
```

If any line fails, nothing is saved. There's no such thing as a paid charge without a ledger credit. Keep this code in mind, because the rest of the post is about what happens to that guarantee.

![The same payment confirmation at three moments. In the monolith, one application with one database. With three services, charges calls fees and ledger over HTTP, each with its own database. With grains of sand, a confirmation service calls five services over HTTP](/media/diagramas/granularidade-en.svg)

## Microservice All the Things

### What it is

It's assuming that microservices are always the right choice. The question "why split?" is never asked, because the answer came ready-made: "it's the modern way".

It already showed up in the [first post](/en/2026/12/11/pattern-antipattern-and-pitfall/) as an example of a **pitfall**, something that was never a good idea, not even at the start. The mistake isn't using microservices. It's treating them as the starting point, without a problem for them to solve.

### Why it's attractive

- Companies we admire use them, and talk about it at conferences.
- The monolith is messy, and splitting it looks like a way to clean up.
- Every team wants the autonomy to deploy whenever it likes.

The second argument is the most dangerous one. If the team can't keep clear boundaries inside a monolith, where moving code costs a refactoring, it's unlikely to manage with a network in the middle, where moving code costs a migration.

### How it shows up

The team splits the platform into three services: charges, fees, and ledger. Each has its own repository, database, and deploy. Confirmation now looks like this:

```ruby
class ConfirmPayment
  def call(charge, paid_at:)
    fee_cents = FeesClient.calculate( # HTTP
      merchant_id: charge.merchant_id,
      amount_cents: charge.amount_cents
    )

    charge.update!(status: "paid", paid_at: paid_at) # charges database

    LedgerClient.credit( # HTTP, writes to another database
      merchant_id: charge.merchant_id,
      charge_id: charge.id,
      amount_cents: charge.amount_cents - fee_cents
    )
  end
end
```

The code barely changed, but the guarantee is gone. If the last call times out, the charge is paid and **nobody knows whether the merchant got the credit**. Retrying may credit twice; not retrying may leave the merchant without the money.

This is the problem of leaving ACID that we saw in [post 2](/en/2026/12/15/acid-base-architecture-quantum-events-messages/). It can be solved, but the bill now includes:

- an idempotency key on the credit, so the call can be repeated;
- retries and a reconciliation routine between charges and ledger;
- distributed tracing to find out where a payment got stuck;
- three pipelines, three databases, and three on-call rotations, for the same six devs.

None of this improved the product. The team is paying to recover something it already had.

### The way out

**Start with the boundary, not the network.** The benefit the team was after, code organized by subject, doesn't require separate services. A **modular monolith** delivers it in a single deploy, where each module exposes a public interface and hides the rest:

```ruby
module Ledger
  # The only way in: nobody outside uses Ledger::Entry directly
  def self.credit(merchant_id:, charge_id:, amount_cents:)
    Entry.create!(merchant_id: merchant_id, charge_id: charge_id, amount_cents: amount_cents)
  end
end

class ConfirmPayment
  def call(charge, paid_at:)
    charge.with_lock do
      next if charge.paid?

      fee_cents = Fees.calculate(merchant_id: charge.merchant_id, amount_cents: charge.amount_cents)
      charge.update!(status: "paid", paid_at: paid_at)
      Ledger.credit(
        merchant_id: charge.merchant_id,
        charge_id: charge.id,
        amount_cents: charge.amount_cents - fee_cents
      )
      ErpNotification.create!(charge: charge)
    end
  end
end
```

Nothing in Ruby stops someone from calling `Ledger::Entry` from outside, so the boundary needs enforcement. [Packwerk](https://github.com/Shopify/packwerk), created by Shopify, helps you do that in CI.

**Extract a service when there's a reason you can write down.** "Payment notifications from banks arrive in spikes that take down the rest of the application" is a reason. "Microservices scale better" isn't.

A warning if you plan to start modular and extract later: the module's interface may stay the same, but **the semantics change**. Today, `Ledger.credit` takes part in the caller's transaction. The day it becomes a network call, it no longer does. So, when designing the modules, write down which calls depend on the same transaction. Those are the most expensive boundaries to split.

## Grains of Sand

### What it is

Here the decision to use services has already been made, but they're **too small**, like grains of sand. Mark Richards classifies it as a pitfall in his *Microservices AntiPatterns and Pitfalls* report.

The confusion often comes from the name. The "micro" in microservice gets read as a size, and the team applies to a service the yardstick it would use for a class: "it should do just one thing".

### How it shows up

On the platform, the splitting goes on. Working out which charge a payment belongs to becomes a service. Issuing the receipt becomes another. Now confirming a payment looks like this:

```ruby
class ConfirmPayment
  def call(notification)
    charge    = MatchingClient.find_charge(notification) # which charge is this payment for?
    fee_cents = FeesClient.calculate(merchant_id: charge.merchant_id, amount_cents: charge.amount_cents)

    ChargesClient.mark_as_paid(charge.id, paid_at: notification.paid_at)
    LedgerClient.credit(
      merchant_id: charge.merchant_id,
      charge_id: charge.id,
      amount_cents: charge.amount_cents - fee_cents
    )
    ReceiptsClient.issue(charge_id: charge.id)
  end
end
```

That's five network calls in a row for a single business operation. The price shows up in three places:

- **Availability.** If each service is up 99.9% of the time and failures are independent, the five together are at 0.999⁵, or about 99.5%. In a 30-day month, expected downtime goes from 43 minutes to about three and a half hours.
- **Latency.** The times of the five calls add up, and a single slow one delays everything.
- **Change.** "Accept partial payments" sounds like one rule, but it touches matching, fees, charges, ledger, and receipts. That's five PRs and five deploys in the right order.

The third one is the best symptom. **If the services almost always change together, they're a single service** with a network in the middle.

### The way out

The way out is to **put them back together**, which many people avoid because it feels like a step backwards. It isn't: granularity gets adjusted in both directions.

A service should match a **complete business capability**, not a step of one. "Confirming payments" is a capability. "Calculating the fee" is a step.

You can merge gradually, one service at a time:

1. Bring the code into the service that will stay, as a module with the same interface as the HTTP client.
2. Swap the network call for the local one, behind a feature flag with a removal date (so you don't create a [Lava Flow](/en/2026/12/29/architecture-sinkhole-lava-flow/)).
3. Migrate the data, and only then put the writes in one transaction.
4. Shut down the old service.

Step 3 takes the most work and brings the biggest gain, because it's the one that restores the guarantee from the start of the post.

## When to split and when to merge

"Not too big, not too small" doesn't help anyone in a meeting. *Software Architecture: The Hard Parts* offers something more useful: treating granularity as a balance between two forces. **Disintegrators** are reasons to split, and **integrators** are reasons to merge.

**Reasons to split:**

| Criterion | Question | On the payments platform |
|---|---|---|
| **Scope and function** | Do the parts do unrelated things? | Confirming payments and generating management reports |
| **Volatility** | Does one part change much more than the rest? | Bank integrations change every week; the ledger, almost never |
| **Scalability** | Does one part get a very different load? | Payment notifications spiking on due dates |
| **Fault tolerance** | Is there a part whose failure shouldn't take down the others? | Sending emails can't take down confirmation |
| **Security** | Does one part need stronger protection? | Card data, to reduce PCI DSS scope |
| **Extensibility** | Will one part gain new variations? | New payment methods |

**Reasons to merge:**

| Criterion | Question | On the payments platform |
|---|---|---|
| **Transaction** | Do the parts need to save all or nothing? | Marking as paid and crediting the ledger |
| **Workflow** | Do the parts talk too much to complete one operation? | The five calls in the confirmation |
| **Shared code** | Do the parts depend on the same domain code? | Fee rules used in charges and refunds |
| **Data** | Do the parts constantly need each other's data? | Charges and payment matching |

The criteria aren't votes to add up. There are usually several at once, on both sides, and the job is to make the trade-off explicit. For example: "splitting out the ledger would let us scale it on its own, but we'd lose the transaction with the charge. For us, a lost credit is worse than scaling both together." That sentence, in that format, is what's worth recording in the ADR.

## Swarm of Gnats

### What it is

A swarm of gnats is a cloud of tiny insects. Each one is harmless, but together they keep you from seeing anything. In [Mark Richards' definition](https://developertoarchitect.com/lessons/lesson198.html), it's when a service triggers **too many fine-grained, detailed derived events**. The system gets overwhelmed, and nobody understands the overall flow anymore.

It's the same mistake as Grains of Sand, only in the events instead of the services. Unlike the other two, this one is an **antipattern**: publishing events was a good decision, and what spoiled it was the dose.

### Why it looks like a good idea

Back to the platform. Instead of merging the services, the team decided to replace the HTTP calls with events, to decouple them. And since there's no way to know what each consumer will want in the future, it decided to publish everything:

```ruby
publish("charge.matched",        charge_id: charge.id)
publish("fee.calculated",        charge_id: charge.id, fee_cents: fee_cents)
publish("charge.status_changed", charge_id: charge.id, status: "paid")
publish("ledger.entry_created",  charge_id: charge.id, amount_cents: net_cents)
publish("receipt.issued",        charge_id: charge.id, url: receipt.url)
```

In Rails, the most common version of this is a generic `after_commit` that publishes an event for every change to every model. What goes to the broker is no longer what happened in the business but what happened in the tables.

### How it shows up

Look at the consumer. The ERP integration only wants to know one thing: "was the payment confirmed, and what was the net amount?". No single event answers that, so it has to assemble the answer:

```ruby
class ErpSettlementConsumer
  REQUIRED = %w[fee.calculated charge.status_changed ledger.entry_created]

  def handle(event)
    ReceivedEvent.create!(charge_id: event.charge_id, name: event.name, payload: event.payload)

    received = ReceivedEvent.where(charge_id: event.charge_id).pluck(:name)
    return if (REQUIRED - received).any? # something is still missing

    Erp.settle_invoice(event.charge_id)
  end
end
```

This code has several problems:

- **It knows the inside of the other service.** It knows that confirmation goes through fee, status, and ledger. If the flow changes, it breaks. The coupling that events were supposed to remove is still there, now hidden.
- **It has a race condition.** If the last two events are processed at the same time, the settlement may happen twice or not at all.
- **It may wait forever.** If an event gets lost, the charge stays pending and nobody is told.
- **It will be copied.** Email and fraud detection need the same answer, and each will put together its own puzzle.

Then there's the volume: 100,000 payments a day become 500,000 events, multiplied by the number of consumers.

### The way out

Publish **the business fact**, once, when it's complete, with the data needed to understand it:

```ruby
# Inside the transaction that confirms the payment
OutboxEvent.create!(
  name: "payment.confirmed",
  payload: {
    charge_id: charge.id,
    merchant_id: charge.merchant_id,
    amount_cents: charge.amount_cents,
    fee_cents: fee_cents,
    net_cents: charge.amount_cents - fee_cents,
    paid_at: paid_at.iso8601
  }
)
```

`OutboxEvent` is the outbox pattern from [post 2](/en/2026/12/15/acid-base-architecture-quantum-events-messages/), which saves the event in the same transaction as the data. And the consumer becomes this:

```ruby
class ErpSettlementConsumer
  def handle(event)
    Erp.settle_invoice(
      event.payload.fetch("charge_id"),
      net_cents: event.payload.fetch("net_cents"),
      idempotency_key: event.id # the same event may arrive twice
    )
  end
end
```

Two questions help decide whether an event deserves to exist:

1. **Would someone from the business recognize this fact?** "Payment confirmed", yes. "Charge status changed", no.
2. **Can any consumer act on it alone?** If they all have to wait for other events, it's a fragment, not a fact.

### Beware of the opposite extreme

A single `charge.updated` event for everything is bad too: every consumer receives every change and has to work out whether it matters. `payment.confirmed`, `payment.refunded`, and `payment.failed` are different facts and deserve different events.

The same goes for the content. Putting everything that exists about the charge in the payload makes consumers depend on fields you never meant to promise. The event is a contract, a topic that comes back later in the series.

And the detailed steps are still useful for debugging and auditing. They just belong in logs and traces, not in the broker.

## The three side by side

| | Microservice All the Things | Grains of Sand | Swarm of Gnats |
|---|---|---|---|
| **What it is** | Splitting for no reason | Services that are too small | Too many events, too detailed |
| **Classification** | Pitfall | Pitfall | Antipattern |
| **Why it's attractive** | It's the modern way | "Each service does just one thing" | "Someone may need this event" |
| **Symptom** | Lots of infrastructure, no gain in the product | One change requires several deploys | The consumer combines several events to understand one fact |
| **Way out** | Modular monolith until there's a reason | Merge by business capability | One event per business fact |

In all three, the right unit is the same: **the business**. One service per business capability, one event per business fact. When the split follows the technical steps, the complexity doesn't go away; it moves to the network, which is the hardest place to debug.

## Next post

The next post stays in the granularity section, with the **Frozen Caveman**.

## References

- Mark Richards, Neal Ford and Raju Gandhi, *Software Architecture Patterns, Antipatterns, and Pitfalls* (O'Reilly, 2026).
- Mark Richards, [*Microservices AntiPatterns and Pitfalls*](https://www.oreilly.com/library/view/microservices-antipatterns-and/9781492042716/) (O'Reilly), chapter on Grains of Sand.
- Neal Ford, Mark Richards, Pramod Sadalage and Zhamak Dehghani, *Software Architecture: The Hard Parts* (O'Reilly, 2021), [chapter 7, on granularity](https://www.thoughtworks.com/content/dam/thoughtworks/documents/books/bk_software_architecture_hard_parts_ch7_en.pdf).
- Mark Richards and Neal Ford, *Fundamentals of Software Architecture*, 2nd edition, chapter on event-driven architecture.
- Mark Richards, [Lesson 198: The Swarm of Gnats Event AntiPattern](https://developertoarchitect.com/lessons/lesson198.html).
- [Packwerk](https://github.com/Shopify/packwerk), module boundaries in Rails applications.
