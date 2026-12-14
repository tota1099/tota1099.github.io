---
title: "ACID vs. BASE, architecture quantum, and events vs. messages"
slug: acid-base-architecture-quantum-events-messages
date: 2026-12-15T09:00:00-03:00
description: "Three concepts that tell a single story: how far a transaction goes, what an architecture quantum is, and how services talk. With Rails examples."
categories:
  - Architecture
tags:
  - architecture-series
  - software-architecture
  - acid
  - base
  - architecture-quantum
  - events
  - messaging
  - ruby-on-rails
---

{{< callout type="info" >}}
This post is part of a series on software architecture patterns, antipatterns, and pitfalls. [See all posts in the series](/en/tags/architecture-series/).
{{< /callout >}}

In the [previous post](/en/2026/12/11/pattern-antipattern-and-pitfall/) I got the vocabulary straight: pattern, antipattern and pitfall. Before getting into the patterns themselves, three concepts are missing that will show up in almost all of them: **ACID vs. BASE**, **architecture quantum**, and **events vs. messages**.

They look like three separate topics, but they tell a single story. I'll use the same example from start to finish.

## The scenario

An e-commerce app in Rails. When the customer pays, three things need to happen: the order becomes "paid", the payment is recorded, and the stock is decremented.

## ACID: all or nothing, right now

In a monolith with a single database, a transaction solves it:

```ruby
ActiveRecord::Base.transaction do
  order.update!(status: "paid")
  Payment.create!(order: order, amount_cents: order.total_cents)
  order.items.each { |item| item.product.decrement!(:stock, item.quantity) }
end
```

If any line raises an exception, the database undoes everything. That's ACID, the four guarantees of a transaction in a relational database:

- **Atomicity:** all or nothing. There's no paid order without a recorded payment.
- **Consistency:** the transaction takes the database from one valid state to another, respecting the rules (constraints, foreign keys).
- **Isolation:** transactions running at the same time don't see each other's intermediate state.
- **Durability:** after the commit, the data isn't lost, even if the server crashes right after.

It's comfortable: the database takes care of everything. The problem is that this guarantee only holds **inside one database**.

## When payments become another service

Now imagine payments leave the monolith and become their own service, with their own database. The code looks almost the same:

```ruby
ActiveRecord::Base.transaction do
  order.update!(status: "paid")
  PaymentsClient.charge(order_id: order.id, amount_cents: order.total_cents) # HTTP call
  order.items.each { |item| item.product.decrement!(:stock, item.quantity) }
end
```

But it isn't. If the stock update fails, Rails rolls back the order's `update!`, but the charge already happened in the other service, and your database has no way to undo it. Worse: if the HTTP call times out, you don't even know whether the customer was charged.

There's no `transaction do` that simply spans two databases. Distributed transactions exist, such as *two-phase commit*, but they're slow, fragile, and rarely used between services.

## BASE: available now, consistent in a moment

The alternative is to accept that, for a while, data will disagree across services, and to make sure it eventually converges. That's the BASE model, an acronym popularized by Dan Pritchett, from eBay, in 2008, as a counterpoint (and chemistry pun) to ACID:

- **Basically Available:** the system keeps responding, even if part of it is down.
- **Soft state:** state can change without new user input, while information propagates.
- **Eventually consistent:** if changes stop arriving, all services end up agreeing.

In our example, the order stays "awaiting payment", the payment service charges, and only then does the order become "paid" and the stock get decremented. For a few seconds, order and payment disagree, and the system needs to handle that, including undoing steps when something fails. (That "undoing" has a name and its own post in the series: compensating updates.)

| | ACID | BASE |
|---|---|---|
| **Where it applies** | Inside one database | Across services |
| **Consistency** | Immediate | Eventual |
| **If something fails** | Automatic rollback | You have to compensate |
| **Priority** | Data correctness | Staying available |
| **Cost** | Simple to code | Harder to reason about |

Neither is better; it's a trade-off. Account balances and financial reconciliation call for ACID. A like counter lives happily with BASE.

## Architecture quantum: where one piece of the system ends

That leaves the question: where can you use ACID, and where are you forced into BASE? The concept that answers it is the **architecture quantum**.

The definition appears in Fundamentals and is refined in *Software Architecture: The Hard Parts*. Simplified, a quantum is a piece of the system that:

1. **Can be deployed on its own**, together with everything it needs to run, such as its own database.
2. **Has high functional cohesion:** it owns a well-defined, complete responsibility.
3. **Has high static coupling:** the parts that need each other to start up (code, database, shared libraries) are all inside it.
4. **Has synchronous dynamic coupling:** its parts talk synchronously, waiting for each other's responses.

A naming note before the examples: the plural of *quantum* is *quanta*, from Latin, as in physics. Whenever you read "quanta", think "several independent parts of the system".

Examples make it clearer:

- **A Rails monolith with one Postgres** is one quantum. Everything deploys together, fails together, and scales together.
- **Five microservices sharing the same database** are still one quantum. The shared database ties them together: a broken migration takes down all five. Microservices in name, a monolith in practice.
- **Services with their own databases, talking through asynchronous events**, form several quanta: each service is its own quantum.
- **Two services with their own databases, where one calls the other over synchronous HTTP** on every request, behave like a single quantum during that call. If the payment service goes down, checkout goes down with it.

![Three scenarios: a monolith with one database (one quantum), two services sharing a database (still one quantum), and checkout and payments with their own databases linked by events through a broker (two quanta)](/media/diagramas/quanta-en.svg)

### Why it matters

Because architecture characteristics (scalability, availability, performance) apply **per quantum**. If checkout has to survive Black Friday and the financial report doesn't, but both live in the same quantum, you scale them together and pay for it. Splitting into separate quanta lets each part have the characteristics it needs.

And this is where the concepts meet: **inside a quantum, you have ACID. Between quanta, you have BASE.** Splitting the system into quanta buys independence, and the price is immediate consistency.

## Events vs. messages: how the parts talk

If one quantum can't wait for another's response (otherwise the two become one), the conversation between them has to be asynchronous, through a broker: RabbitMQ, Kafka, SQS, or even Sidekiq's Redis. And that brings up the last distinction: is what you're sending an event or a message?

A **message** is a directed request: "do this". It has a specific recipient, which usually reads from a queue, and the sender expects it to be done. Its name is imperative: `ChargePayment`, `SendReceipt`.

An **event** is a fact: "this happened". The publisher doesn't know, and doesn't need to know, who will react. It may be nobody, it may be ten services. Its name is in the past tense: `PaymentAuthorized`, `OrderCreated`.

In Rails, you can see both with tools you already know. An Active Job job is a message: it has a definite recipient.

```ruby
# Message: a command with a definite recipient
ChargePaymentJob.perform_later(order.id)
```

`ActiveSupport::Notifications`, on the other hand, is an in-process pub/sub that illustrates the idea of an event well:

```ruby
# Event: a fact published for anyone who wants to listen
ActiveSupport::Notifications.instrument("payment.authorized", order_id: order.id)

# Whoever is interested subscribes. The publisher knows none of them.
ActiveSupport::Notifications.subscribe("payment.authorized") do |event|
  FulfillmentJob.perform_later(event.payload[:order_id])
end

ActiveSupport::Notifications.subscribe("payment.authorized") do |event|
  ReceiptMailer.with(order_id: event.payload[:order_id]).paid.deliver_later
end
```

In a truly distributed system, the event would go to a Kafka or SNS topic, but the relationship between publisher and listeners is the same. Tomorrow, if fraud prevention also wants to know about authorized payments, it subscribes, and the code that publishes the event doesn't change.

![Message: checkout sends ChargePayment to a queue read by the payments service. Event: payments publishes PaymentAuthorized to a topic heard by invoicing, email and fraud prevention](/media/diagramas/eventos-mensagens-en.svg)

On the queue, the message has one definite recipient. On the topic, the event reaches whoever has subscribed.

| | Message | Event |
|---|---|---|
| **Means** | "Do this" | "This happened" |
| **Recipient** | One, known | Zero or many, unknown |
| **Name** | Imperative | Past tense |
| **Who decides what happens** | The sender | The receiver |
| **Typical structure** | Queue | Topic |

One technical detail: both travel through the broker the same way, as a packet of data. That's why part of the literature, such as *Enterprise Integration Patterns*, treats an event as a kind of message. The difference is intent, and intent is what changes the coupling.

### Which one to use

- Use a **message** when you need a specific thing done by a specific party and you care about the result. Example: charging the card.
- Use an **event** when you're announcing that something already happened and you don't want your service to change every time a new party gets interested. Example: payment authorized, which matters to invoicing, email, fraud prevention, and analytics.

A common mistake is the command disguised as an event: publishing `PaymentNeedsToBeCaptured` to a topic, expecting one specific service to react. If you need a specific party to do something, it's a message; call it by its name.

### Making sure the event goes out: the outbox

One question comes up right away: if the order is saved to the database and the event goes to the broker, what happens if the process crashes between the two steps? You end up with a paid order and no published event, or a published event for something that was rolled back. That's the dual-write problem: the database and the broker don't share a transaction.

The most common solution is the **outbox** pattern. The event is written to a table in the **same database**, inside the **same transaction**, and a separate process publishes that table to the broker afterwards:

```ruby
ActiveRecord::Base.transaction do
  order.update!(status: "paid")
  OutboxEvent.create!(name: "payment.authorized", payload: { order_id: order.id })
end
# later, a worker reads the outbox table and publishes each event to the broker
```

Notice that it brings together both worlds from this post: the local write is ACID (the order and the event are saved together, or neither is), and the propagation is BASE (the event reaches the other services eventually). The price is that the worker may publish the same event twice if it crashes right after sending. That's why consumers must be **idempotent**: processing the same `payment.authorized` twice can't decrement stock twice.

A tip for Rails users: if your job queue lives in the application's own database (GoodJob, or Solid Queue configured on the primary database), enqueuing a job inside the transaction already works as an outbox. With Sidekiq, which uses Redis, that guarantee doesn't exist.

## Putting it all together

- The **quantum** defines how far an ACID transaction reaches.
- **Inside** it, use ACID and enjoy it.
- **Between** quanta, consistency is eventual (BASE).
- Quanta talk asynchronously through **messages** ("do this") or **events** ("this happened"), and that choice defines how coupled they are.

Almost every pattern in the coming weeks is a variation on these choices, and the outbox is just the first one: orchestration vs. choreography, compensating updates, event contracts, CQRS, and Event Sourcing.

## Next post

The next post opens the section on "lack of architecture" antipatterns: **Architecture by Implication and Witches' Brew**.

## References

- Mark Richards and Neal Ford, *Fundamentals of Software Architecture*.
- Neal Ford, Mark Richards, Pramod Sadalage and Zhamak Dehghani, *Software Architecture: The Hard Parts* (O'Reilly, 2021).
- Dan Pritchett, "BASE: An Acid Alternative", ACM Queue, 2008.
- Gregor Hohpe, [Event-driven = Loosely coupled? Not so fast!](https://www.enterpriseintegrationpatterns.com/ramblings/eventdriven_coupling.html), Enterprise Integration Patterns.
