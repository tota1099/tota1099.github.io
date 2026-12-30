---
title: "Frozen Caveman: when an old trauma decides the architecture"
slug: frozen-caveman
date: 2027-01-19T09:00:00-03:00
description: "The antipattern of designing against the last disaster: how fear decides the size of services, and how to assess risk with evidence, in Rails."
categories:
  - Architecture
tags:
  - architecture-series
  - software-architecture
  - antipatterns
  - granularity
  - microservices
  - risk
  - adr
  - ruby-on-rails
---

{{< callout type="info" >}}
This post is part of a series on software architecture patterns, antipatterns, and pitfalls. [See all posts in the series](/en/tags/architecture-series/).
{{< /callout >}}

The [previous post](/en/2027/01/12/microservice-all-the-things-grains-of-sand-swarm-of-gnats/) ended with a list of criteria for splitting or merging services: transactions, volatility, scale, fault tolerance. It looks like you just apply the list and the answer comes out.

But the list is applied by a person, and people have memories. Sometimes the decision is made before the first question:

- "Never again a monolith. You haven't seen what I've seen."
- "Never again microservices. We spent months looking for lost payments."

Both sentences may come from real, painful experience. The problem is the "never again", which turns an incident into a law. That's the subject of the **Frozen Caveman**.

## What it is

The term appears in *Fundamentals of Software Architecture*, by Mark Richards and Neal Ford, as a **behavioral antipattern**: the architect who always goes back to the same irrational pet concern, whatever the architecture. It's usually someone who got burned by a bad decision or an unexpected event and became overly cautious about that one point.

The book's example is a great one. On a system with a centralized architecture, every proposal raised the same question: **"but what if we lose Italy?"**. Years earlier, a rare communication problem had kept the client's headquarters from reaching its stores there. The odds of it happening again were small, but the question kept coming back.

Notice that the question, asked once, is a good one. The antipattern is asking it every time and never accepting the answer.

A warning if you look this up: some sites use the same name for something else, a team that refuses to adopt new technology. I'm using the book's meaning here. Our caveman may well love new technology, as long as it protects them from the old disaster.

### Why it's an antipattern and not a pitfall

In [this series' definitions](/en/2026/12/11/pattern-antipattern-and-pitfall/), an antipattern starts out as a good idea, and a pitfall never was one. Learning from an incident is a good idea. So is being more careful afterwards. What spoils it is the dose: the lesson loses the context it was born in and starts applying to everything.

### What this has to do with granularity

The antipattern is broader than service size: the trauma can be about a database, a vendor, or a language. Placing it next to granularity is my own reading, for a practical reason. The size of the parts is an expensive decision, hard to measure in advance and full of war stories, which makes it a perfect place for fear to pass itself off as a criterion.

## Why it looks good

- **It sounds like experience.** "I've seen this go wrong" ends discussions, especially when it comes from the most senior person in the room.
- **The asymmetry protects the fearful.** If the disaster happens, they warned you. If it doesn't, the protection seems to have worked. Nobody gets the bill for what was built for nothing.
- **The cost is spread out.** One more service doesn't take anything down on deploy day. It charges everyone a little, every week.

And sometimes the person with the trauma is right. That's why the way out can't be to ignore it. First, let's see how fear turns into code.

## The scenario

We're still on the fictional payments platform embedded in ERPs. It's a modular monolith in Rails, and confirming a payment is a single transaction:

```ruby
class ConfirmPayment
  def call(charge, paid_at:)
    charge.with_lock do
      next if charge.paid?

      fee_cents = Fees.calculate(merchant_id: charge.merchant_id, amount_cents: charge.amount_cents)
      net_cents = charge.amount_cents - fee_cents

      charge.update!(status: "paid", paid_at: paid_at)
      Ledger.credit(merchant_id: charge.merchant_id, charge_id: charge.id, amount_cents: net_cents)
      OutboxEvent.create!(
        name: "payment.confirmed",
        payload: { charge_id: charge.id, net_cents: net_cents }
      )
    end
  end
end
```

Two experienced people join the team, each with their own trauma. Both are made up, as are the numbers from here on.

## Trauma 1: "never again a monolith"

The first one saw a month-end report eat up a monolith's entire database. Payments stopped for hours. The lesson they brought along was: "the ledger has to be a separate service, with its own database".

The team agrees. And, to be fair, it does the job properly:

```ruby
class ConfirmPayment
  def call(charge, paid_at:)
    charge.with_lock do
      next if charge.paid?

      fee_cents = Fees.calculate(merchant_id: charge.merchant_id, amount_cents: charge.amount_cents)
      net_cents = charge.amount_cents - fee_cents

      charge.update!(status: "paid", paid_at: paid_at)
      PendingCredit.create!(charge: charge, amount_cents: net_cents) # was: Ledger.credit
      OutboxEvent.create!(
        name: "payment.confirmed",
        payload: { charge_id: charge.id, net_cents: net_cents }
      )
    end
  end
end

# A recurring task enqueues this job for each pending credit
class SendPendingCreditJob < ApplicationJob
  retry_on LedgerClient::Timeout, wait: 30.seconds, attempts: 10

  def perform(pending_credit_id)
    pending = PendingCredit.find(pending_credit_id)
    return if pending.sent_at?

    LedgerClient.credit( # HTTP, writes to the ledger service's database
      merchant_id: pending.charge.merchant_id,
      charge_id: pending.charge_id,
      amount_cents: pending.amount_cents,
      idempotency_key: "credit-#{pending.id}" # a timeout doesn't say whether it was saved: retrying must be safe
    )
    pending.update!(sent_at: Time.current)
  end
end
```

The code is correct: the credit is neither lost nor duplicated. That's why this antipattern is hard to spot in code review. **The problem isn't the implementation, it's the reason behind it.** Look at what came along:

- there's a window in which the charge is paid and the ledger doesn't show the money yet, and support has to be able to explain it;
- a refund may reach the ledger before the credit does, and someone has to handle that ordering;
- when the ten attempts run out, you need an alert, reconciliation, and a person to look into it;
- there's one more database, one more pipeline, and one more on-call rotation.

And the report? It reads the ledger, so it moved to the new service too. Confirmation is now isolated, which is a real gain, but the heavy query can now take down the whole ledger. **The original cause is still there, at a different address.**

### The question nobody asked

What caused that incident? It wasn't "being a monolith". It was a long, unbounded query competing with payments for resources. That cause has a much smaller answer:

```ruby
module Ledger
  class MonthlyStatement
    def self.rows(merchant_id:, period:)
      ActiveRecord::Base.connected_to(role: :reading) do # read replica
        ActiveRecord::Base.transaction do
          ActiveRecord::Base.connection.execute("SET LOCAL statement_timeout = '30s'") # PostgreSQL
          Entry.where(merchant_id: merchant_id, created_at: period)
               .order(:created_at)
               .pluck(:created_at, :charge_id, :amount_cents)
        end
      end
    end
  end
end
```

The report runs on another machine and has a deadline to finish. The payment transaction stays intact.

This isn't free either: the replica costs money, may lag behind the primary, and, in PostgreSQL, may cancel long queries that conflict with replication. For a monthly statement, those trade-offs are easy to accept. The same doesn't go for deciding whether the merchant has enough balance, which should stay on the primary.

## Trauma 2: "never again services"

The second person spent months hunting for payments lost between services. Their lesson mirrors the first: "everything in the same process and the same transaction, so nothing is ever left half done".

For charge, fee, and ledger, they're right. The fear shows when the rule reaches a place where it doesn't work, registering the charge with the issuing bank:

```ruby
class CreateCharge
  def call(merchant, amount_cents:, due_on:)
    Charge.transaction do
      charge = Charge.create!(merchant: merchant, amount_cents: amount_cents, due_on: due_on)

      # "Inside the transaction, so it can never be inconsistent"
      result = BankingClient.register(charge_id: charge.id, amount_cents: amount_cents)
      charge.update!(status: "registered", bank_reference: result.reference)
      charge
    end
  end
end
```

Our database transaction doesn't reach the bank's system. If the bank registers the charge and the response times out, the exception rolls everything back **on our side**. The result: there's a valid charge out there that doesn't exist here. The fear of inconsistency created the worst possible kind, the one that leaves no trace.

There's a side effect, too. While the bank doesn't answer, the transaction stays open and holds a connection. On a slow day, connections run out, and even operations that don't depend on any bank stop.

The way forward is to accept that there are two systems and make the gap visible:

```ruby
class CreateCharge
  def call(merchant, amount_cents:, due_on:)
    Charge.transaction do
      charge = Charge.create!(
        merchant: merchant, amount_cents: amount_cents, due_on: due_on, status: "registering"
      )
      BankRegistration.create!(charge: charge) # a job reads this table
      charge
    end
  end
end

class RegisterWithBankJob < ApplicationJob
  retry_on BankingClient::Timeout, wait: 30.seconds, attempts: 10

  def perform(charge_id)
    charge = Charge.find(charge_id)
    return unless charge.status == "registering"

    result = BankingClient.register( # outside any transaction
      charge_id: charge.id,
      amount_cents: charge.amount_cents,
      idempotency_key: "charge-#{charge.id}"
    )

    charge.with_lock do
      next unless charge.status == "registering" # another run may have finished first

      charge.update!(status: "registered", bank_reference: result.reference)
    end
  end
end
```

If it times out, the charge stays in `registering`, and the job retries with the same key. That's only safe if the bank honors the key. If it doesn't, you have to look the charge up by our identifier before sending it again. And when the attempts run out, someone has to be told.

Notice that none of this required a new service. But the "never again services" rule also blocks the next question: **should** the bank integration be a service? We'll come back to that shortly.

## How to really assess the risk

Both cases share the same flaw in reasoning: they jumped from the incident straight to the structure. The steps in between were missing.

![Decision flow starting from "what if it happens again?". First, find what caused it last time and ask whether that cause exists in this system. If not, record it and move on; if unknown, measure or test; if so, weigh probability and impact and choose between accepting and monitoring or making the smallest change that addresses the cause. Every path ends in an ADR](/media/diagramas/frozen-caveman-en.svg)

**1. Separate the cause from the scenario.** "The monolith went down" is a scenario. "An unbounded query exhausted the database" is a cause. Scenarios are scary; causes can be looked for in the current system.

**2. Look for evidence here.** Incident history, metrics, a load test. For the report, just run it in staging with a month-end volume, alongside payment confirmations, and compare the latency. An afternoon of testing is worth more than an hour of debate.

**3. Estimate probability and impact separately.** It doesn't have to be exact, and "low, medium, high" is usually enough. What matters is that fear mixes the two up: the worse the disaster, the more likely it seems.

**4. Choose the smallest change that addresses the cause.** And compare its cost with the cost of the risk, including operations, which you pay for every month.

Applied to the platform:

| Risk | Probability | Impact | Evidence | Response |
|---|---|---|---|---|
| Report takes payments down | Medium | High | Staging test doubled confirmation latency | Replica and a time limit |
| Credit lost between charge and ledger | Very low, as long as it's one transaction | High | Reconciliation shows no mismatches | Don't split the two |
| A bank change breaks something else | High | Medium | 26 of the last 40 deploys were bank integration changes, 3 rolled back | Extract the bank integration |
| Losing the entire cloud region | Very low | Very high | No cases on record, which proves little | Backup in another region, with tested restores |

The last row deserves care. **Multiplying probability by impact works badly for rare, catastrophic events**: a tiny number times a huge one gives you anything, depending on the guess. And having no cases on record doesn't prove it won't happen. In those situations, I change the question: "if it happens, does the company survive?". If the answer is no, a minimum level of protection is worth paying for, even at low probability. That isn't Frozen Caveman, because the decision was assessed, has a proportionate cost, and can be revisited.

### The third row of the table

Here both people lose. The "split everything" rule would have pulled out the ledger, which has to stay. The "split nothing" rule would have kept the bank integration, which has a reason to leave: it changes every week, while the rest barely changes. That's the volatility criterion from the previous post, now with numbers next to it.

Notice that the spike of notifications on due dates might not be enough on its own. Receiving the notification, saving it to a table, and processing it from a queue already solves much of it, with no new service. Every reason has to face the question "is there a smaller way out?".

And the extraction doesn't touch the transaction that matters. The banking service translates and delivers the notification; `ConfirmPayment` stays whole in the monolith, and `next if charge.paid?` covers repeated deliveries.

## Record the decision, and what would change it

Without a record, the discussion comes back every six months. An **ADR** (Architecture Decision Record) is a short text that captures one decision, with its context and consequences. For the ledger, it would look like this:

```markdown
# ADR 14: keep the ledger in the monolith

Status: accepted

## Context
There is concern that the monthly report could stop payments, as happened
in another system. The cause there was an unbounded query on the primary.
Here, the staging test doubled confirmation latency.

## Decision
Run the report on the replica, with a 30-second limit.
Don't extract the ledger: it shares a transaction with the charge.

## Consequences
+ The credit stays atomic with the confirmation.
- The report may show data that is a few seconds old.
- Ledger and payments keep scaling together.

## Revisit when
- ledger writes exceed 40% of the load on the primary; or
- a separate team takes over the ledger.
```

The "Revisit when" section is my addition to the most common format, and it's the one that thaws the caveman. It replaces "what if?" with a condition you can monitor. The person with the concern no longer has to repeat it in every meeting, because an alert is looking after it.

The ADR also solves a worse version of the problem: the person leaves the company and the rule stays. Nobody knows why "we don't use queues here", but nobody dares to change it. The [Michael Nygard article](https://www.cognitect.com/blog/2011/11/15/documenting-architecture-decisions) that popularized ADRs describes this situation: without knowing the reason, a newcomer can only accept blindly or change blindly. It's a relative of [Lava Flow](/en/2026/12/29/architecture-sinkhole-lava-flow/), only with rules instead of code.

## How to handle this in a conversation

Telling someone "that's Frozen Caveman" doesn't help. It's a label on the person, and they have a real incident to show for it. Investigating together works better:

1. **"What happened, exactly?"** The cause often turns up in the story itself.
2. **"What would have to be true for it to happen here?"** This turns the fear into a hypothesis.
3. **"What result would change your mind?"** Agree on it before the test. If nothing would, the conversation isn't about technical risk.

The third one works on the mirror, too. The more experience we have, the more scars, and our own always look like common sense. One warning sign: **if I recommend the same structure for different problems, I may be answering my past instead of the problem.**

Beware of the opposite extreme as well. Dismissing a warning because "it's trauma" is as lazy as obeying it without asking. If the cause exists here, that person has just spared you an incident.

## Side by side

| | Frozen Caveman | Experience used well | Ignoring the past |
|---|---|---|---|
| **The old incident becomes** | A law | A hypothesis | An anecdote |
| **Typical phrase** | "Never again" | "Can this happen here?" | "We're different" |
| **Evidence** | One story | Measurements of the current system | None |
| **Response** | A whole structure | The smallest change that addresses the cause | Nothing |
| **Typical cost** | Permanent complexity | Some time investigating | Repeating the incident |
| **When it's revisited** | Never | When the ADR's condition is met | After the disaster |

## Closing the granularity section

That makes four problems in two posts. Microservice All the Things splits out of fashion, Grains of Sand splits too much, Swarm of Gnats overdoes the events, and Frozen Caveman decides out of fear. In all of them, the answer came before the question.

What stays from the whole section fits in one sentence: **the size of a service needs a written reason, with evidence from this system and a condition for changing your mind.**

## Next post

Our platform now has services that were split for good reasons, such as the bank integration. But a refund has to go through several of them. Who coordinates it? The next post opens the distributed workflow section with [**Orchestration vs. Choreography**](/en/2027/01/26/orchestration-vs-choreography/).

## References

- Mark Richards, Neal Ford and Raju Gandhi, *Software Architecture Patterns, Antipatterns, and Pitfalls* (O'Reilly, 2026).
- Mark Richards and Neal Ford, *Fundamentals of Software Architecture*, chapter on architectural thinking.
- Mark Richards, [Lesson 130: The Frozen Caveman AntiPattern](https://www.developertoarchitect.com/lessons/lesson130.html).
- Michael Nygard, [Documenting Architecture Decisions](https://www.cognitect.com/blog/2011/11/15/documenting-architecture-decisions).
- Neal Ford, Mark Richards, Pramod Sadalage and Zhamak Dehghani, *Software Architecture: The Hard Parts* (O'Reilly, 2021), [chapter 7, on granularity](https://www.thoughtworks.com/content/dam/thoughtworks/documents/books/bk_software_architecture_hard_parts_ch7_en.pdf).
