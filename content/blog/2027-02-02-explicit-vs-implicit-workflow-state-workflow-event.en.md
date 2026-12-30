---
title: "Explicit vs. Implicit Workflow State and Workflow Event: where is my refund?"
slug: explicit-vs-implicit-workflow-state-workflow-event
date: 2027-02-02T09:00:00-03:00
description: "Where to keep the state of a distributed workflow and who handles asynchronous errors, with Rails examples of a refund that crosses five services."
categories:
  - Architecture
tags:
  - architecture-series
  - software-architecture
  - distributed-workflow
  - choreography
  - state-machine
  - events
  - error-handling
  - ruby-on-rails
---

{{< callout type="info" >}}
This post is part of a series on software architecture patterns, antipatterns, and pitfalls. [See all posts in the series](/en/tags/architecture-series/).
{{< /callout >}}

The [previous post](/en/2027/01/26/orchestration-vs-choreography/) was about who coordinates a distributed workflow: an orchestrator, or the services themselves, reacting to events. Today brings two questions that show up as soon as that workflow reaches production:

- **Which step is it at?** That's the choice between **explicit** and **implicit** state.
- **Who takes care of it when a step fails?** That's the problem the **Workflow Event** pattern solves.

## The scenario

We're still on the fictional payments platform embedded in ERPs, with the choreographed version of the **refund** from the previous post:

| Service | Reacts to | What it does | Publishes |
|---|---|---|---|
| **Payments** | The merchant's request | Marks the charge as `refund_pending` and holds the amount | `refund.requested` |
| **Banking** | `refund.requested` | Returns the money | `bank_refund.completed` or `bank_refund.refused` |
| **Payments** | `bank_refund.completed` | Confirms the refund | `payment.refunded` |
| **Invoices** | `payment.refunded` | Cancels the invoice | `invoice.settled` |
| **ERP** | `payment.refunded` | Updates the receivable | `receivable.updated` |
| **Notifications** | `payment.refunded` | Notifies the payer | nothing |

The `invoice.settled` and `receivable.updated` events are new, and the reason will show up shortly. Without them, Payments knows the money went back and nothing else. Then support asks: "the merchant wants to know about refund 4812. Is it done yet?".

## Implicit state

State is **implicit** when nobody keeps it: it has to be deduced from other data. The facts exist, scattered across the services, and whoever wants the answer puts the puzzle together:

```ruby
class RefundStatus
  def call(refund)
    return refund.status unless refund.confirmed?

    missing = []
    missing << "invoice" unless InvoicesClient.settled?(charge_id: refund.charge_id)         # HTTP
    missing << "erp"     unless ErpClient.receivable_updated?(charge_id: refund.charge_id)   # HTTP
    missing.empty? ? "completed" : "waiting for #{missing.join(', ')}"
  end
end
```

### When it works

It isn't a mistake by definition. Implicit state needs no table, has no owner, and has no copy that can go stale. It's enough when the workflow is short, the steps are independent, and nobody asks about the whole. The email that reacts to `payment.confirmed` is like that: if it fails, only the email has a problem.

### Where it breaks

- **Absence explains nothing.** `"waiting for invoice"` may mean the cancellation is queued, that it raised an error, that it was refused, or that the event never arrived. The answer is the same in all four cases.
- **The answer depends on everyone.** With Invoices down, support can't even find out what happened in the ERP.
- **It isn't a snapshot.** The queries run at different moments, and the workflow moves between one and the next.
- **You can't list it.** "Which refunds have been stuck for more than a day?" means asking several services about each refund.
- **The rule gets copied.** The support screen, the report, and the alert each deduce it in their own way and, one day, disagree.

This also happens inside a single database. A table with `sent_at`, `settled_at`, and `failed_at`, where each screen combines the columns its own way, has implicit state.

## Explicit state

State is **explicit** when there's a record that says which step the workflow is at, with an owner and transition rules. It's a persisted state machine:

```ruby
class Refund < ApplicationRecord
  class InvalidTransition < StandardError; end

  TRANSITIONS = { "pending" => %w[confirmed rejected], "confirmed" => %w[completed] }.freeze
  STEPS = %w[invoice erp].freeze # they run in parallel after the confirmation

  belongs_to :charge
  has_many :steps, class_name: "RefundStep" # status: waiting, blocked, or done

  def transition_to!(new_status)
    allowed = TRANSITIONS.fetch(status, []).include?(new_status)
    raise InvalidTransition, "#{status} -> #{new_status}" unless allowed

    update!(status: new_status)
  end

  def finish_step!(name)
    with_lock do # without the lock, two simultaneous steps might not see each other finish
      step = steps.find_by!(name: name)
      next if step.status == "done" # repeated event

      step.update!(status: "done", reason: nil)
      transition_to!("completed") if steps.where.not(status: "done").none?
    end
  end

  def block_step!(name, reason:)
    with_lock do
      step = steps.find_by!(name: name)
      step.update!(status: "blocked", reason: reason) unless step.status == "done"
    end
  end
end
```

The previous post's `ConfirmRefund` now uses the transition and opens the steps, in the same transaction that publishes the event:

```ruby
# Inside with_lock, in ConfirmRefund
refund.transition_to!("confirmed")
refund.update!(confirmed_at: Time.current)
Refund::STEPS.each { |name| refund.steps.create!(name: name, status: "waiting") }
OutboxEvent.create!(
  name: "payment.refunded",
  payload: { refund_id: refund.id, charge_id: refund.charge_id, amount_cents: refund.amount_cents }
)
```

Four decisions deserve attention:

- **The status is a confirmed fact**, not an intention. `confirmed` means the bank confirmed it.
- **Repeated and impossible are different cases.** A repeated event is ignored. A bank confirmation for a `rejected` refund, on the other hand, raises an error: the money left after the hold was released, and someone needs to know.
- **Parallel work doesn't fit in a single status.** With the invoice and the ERP moving together, you'd need one status for each combination. One row per step solves it, and also shows which one is blocked and why.
- **"Done" became a definition.** Here it requires the invoice and the ERP, but not the message to the payer. With implicit state, each reader would pick their own.

And the question the previous post left hanging, "which refunds have been stuck for more than an hour, and at which step?", becomes two queries:

```ruby
Refund.where(status: "pending").where("created_at < ?", 1.hour.ago).count
RefundStep.where.not(status: "done").where("created_at < ?", 1.hour.ago).group(:name, :status).count
```

Notice that this finds even the workflow where **no error happened**, only silence. That's the case an exception alert never catches.

### What it costs

Explicit state is a **copy**. It says what the owner has heard, not necessarily what happened: the invoice may have been cancelled two seconds ago. The truth about it still lives in Invoices, and you still need a periodic reconciliation between the two.

There's also the coupling. Whoever keeps the state knows the list of steps, and a new step means changing the owner and deciding what to do with the refunds under way.

## Where to keep the state

With an **orchestrator**, the answer is natural: it already knows the steps and keeps the state. In **choreography** there's no such obvious place. *Software Architecture: The Hard Parts* discusses three alternatives, according to [this summary of chapter 11](https://danlebrero.com/2022/03/30/software-architecture-the-hard-parts-book-summary/).

### 1. Front controller

The **first service called** owns the state. The name is confusing: this isn't the front controller from web frameworks, the one that receives every request. In our case it's Payments, which already creates the refund. All that's missing is listening to the others' results:

```ruby
class RefundProgressConsumer
  STEP_FOR = { "invoice.settled" => "invoice", "receivable.updated" => "erp" }.freeze

  def handle(event)
    Refund.find(event.payload.fetch("refund_id")).finish_step!(STEP_FOR.fetch(event.name))
  end
end
```

That's what the two new events are for. Payments **observes** the workflow, but doesn't tell anyone to do anything. In the summary's version, the other services query and update the state in its owner; here they only publish events, so they don't depend on the Payments API.

The risk is drift. The day `RefundProgressConsumer` gains an `if` that decides the next step, it has become an orchestrator without anyone having chosen that.

### 2. Stateless

Nobody keeps the state, and whoever needs it queries the services. It's the `RefundStatus` from the start of the post: implicit state as a conscious decision.

### 3. Stamp coupling

The state **travels inside the message**, and each service stamps its part:

```ruby
# In the Invoices service, in the same transaction that saves the cancellation
workflow = event.payload.fetch("workflow").merge("invoice" => "settled")

OutboxEvent.create!(
  name: "invoice.settled",
  payload: event.payload.merge("workflow" => workflow)
)
```

Whoever receives the event knows everything that came before, without querying anyone. But support still has no answer, because **you can't query a message in transit**. Our workflow has another problem: Invoices and the ERP work in parallel, so each one stamps a different copy, and someone has to merge them. And everyone comes to depend on a contract with fields they don't use, which is what the name *stamp coupling* describes.

### Side by side

| | Orchestrator | Front controller | Stateless | Stamp coupling |
|---|---|---|---|---|
| **Where the state lives** | In the coordinator | In the first service | Nowhere | In the message |
| **Kind** | Explicit | Explicit | Implicit | Explicit, but only for the receiver |
| **"Where is 4812?"** | One query | One query | Several queries | No direct answer |
| **Finding the stuck ones** | Easy | Easy | Hard | Hard |
| **Main cost** | A central service in the path | The owner listens to every event | Each reader deduces it | A larger, shared contract |
| **Best for** | Many errors and branches | A simple workflow that needs tracking | A short workflow nobody asks about | A linear chain where the next step needs the history |

## Workflow Event

Knowing that refund 4812 stopped at the invoice is half the job. The other half is getting it moving again.

### The problem

In a synchronous call, the error goes back to the caller. In an asynchronous workflow, whoever published the event has already moved on. When Invoices fails, there are two common ways out:

- **Retrying forever.** This handles instability, but not bad data. If the queue preserves order, one bad message holds up all the ones behind it.
- **Sending it to the dead letter queue (DLQ).** This frees the queue, but the DLQ is only a storage place. Someone has to open it, understand it, and resubmit, and that someone usually shows up after the customer complains.

In the previous post, a refusal because of a missed deadline got its own event and its own consumer. For one error, that's great. For ten kinds of error across four services, a single mechanism is worth having.

### The pattern

Mark Richards presents the [Workflow Event Pattern](https://developertoarchitect.com/lessons/lesson81.html) as a way to repair errors programmatically in asynchronous workflows. It works like this: the consumer that fails **delegates the error and moves on to the next message**. A **workflow processor** receives the error, tries to repair it, and resubmits the event. If it can't repair it, it passes it on to a person. The [Azure architecture documentation](https://learn.microsoft.com/en-us/azure/architecture/guide/architecture-styles/event-driven) describes an equivalent mechanism, called an *error-handler processor*.

![Payments keeps the refund state and publishes payment.refunded to Invoices and the ERP, which answer with invoice.settled and receivable.updated. When Invoices fails, it publishes refund.step_failed to the workflow processor, which repairs and resubmits or passes it on to a person, who decides and resubmits](/media/diagramas/workflow-state-en.svg)

### The consumer delegates

```ruby
class CancelInvoiceConsumer
  def handle(event)
    # Idempotent by refund_id. Saves the cancellation and invoice.settled together.
    CancelInvoice.call(event.payload)
  rescue CancelInvoice::Error => e
    # If this write fails, the exception propagates and the broker redelivers the event
    OutboxEvent.create!(
      name: "refund.step_failed",
      payload: {
        refund_id: event.payload.fetch("refund_id"),
        step: "invoice",
        consumer: "invoices",
        error_code: e.code,
        attempt: event.attempt,
        original_event: { id: event.id, name: event.name, payload: event.payload }
      }
    )
  end
end
```

The error carries **the original event and a code**, not just a text message. Without them, the processor couldn't decide anything and wouldn't know what to resubmit. And the `rescue` only catches known errors: a `NoMethodError` is a bug, and should go on to the DLQ with an alert.

### The processor decides

It lives in Payments, next to the refund state:

```ruby
class RefundWorkflowProcessor
  MAX_ATTEMPTS = 5

  def handle(event)
    WorkflowFailure.transaction do
      # Unique index on (original_event_id, consumer, attempt)
      failure = WorkflowFailure.record!(event.payload)
      payload = repair(failure)

      if payload && failure.attempt < MAX_ATTEMPTS
        ResubmitEvent.call(failure, payload: payload)
      else
        failure.update!(status: "waiting_for_person")
        Refund.find(failure.refund_id).block_step!(failure.step, reason: failure.error_code)
      end
    end
  rescue ActiveRecord::RecordNotUnique
    # The same error was delivered twice, and the first delivery already handled it
  end

  private

  # Returns the payload to resubmit, or nil when the decision belongs to a person
  def repair(failure)
    payload = failure.original_event.fetch("payload")

    case failure.error_code
    when "tax_service_unavailable"
      payload
    when "invoice_not_found" # old invoices don't have the charge_id, only the number
      number = Charge.find(payload.fetch("charge_id")).invoice_number
      number && payload.merge("invoice_number" => number)
    end
  end
end
```

There are three destinations: a **temporary** error is resubmitted as is, a **repairable** one is resubmitted with the missing data, and the rest goes to a person. "Cancellation deadline missed" falls in the last group, because resubmitting a thousand times won't change the deadline.

Resubmitting has more details than it seems:

```ruby
class ResubmitEvent
  def self.call(failure, payload:)
    failure.update!(status: "resubmitted")
    OutboxEvent.create!(
      event_id: failure.original_event.fetch("id"), # keeps the event's identity
      name: failure.original_event.fetch("name"),
      payload: payload,
      attempt: failure.attempt + 1,
      target: failure.consumer,                     # only to the one that failed
      publish_at: (2**failure.attempt).minutes.from_now
    )
  end
end
```

- **`target`:** publishing to the topic again would deliver the event to every subscriber, including those that already processed it. The resubmission goes straight to the queue of the one that failed.
- **`event_id`:** keeps the trail. In exchange, whoever discards repeated events by id can only mark the id as processed **after success**, or it will discard the resubmission.
- **`publish_at`:** the wait grows with each attempt, to avoid hammering a service that's trying to come back.

### The person is part of the workflow too

The support screen lists the failures in `waiting_for_person`, and its action goes down the same path:

```ruby
class ResolveFailureManually
  def call(failure, payload:, user:)
    failure.with_lock do
      next unless failure.status == "waiting_for_person" # two agents, one click each

      failure.update!(resolved_by: user.id)
      ResubmitEvent.call(failure, payload: payload)
    end
  end
end
```

This is better than an `UPDATE` in the console: it has an author, a history, and the same validations. With the missed deadline, though, there's nothing to resubmit. The person settles the invoice in whatever way the tax rules allow and records it in Invoices, and that's the service that publishes `invoice.settled`. That's why the event isn't called `invoice.cancelled`: the invoice was settled, one way or another.

### What to watch for

- **A timeout isn't a failure, it's a doubt.** If Banking got no response, the money may have left. Resubmitting is only safe if the consumer uses the same idempotency key or checks with the bank before trying.
- **Order is lost.** The resubmitted event arrives after newer ones. If order matters for a given charge, you have to hold the next events *for that charge* until the repair is done.
- **Frequent repairs hide a bug.** If `invoice_not_found` is repaired 300 times a day, the right fix is to include the number in `payment.refunded`. Measure repairs by error code.
- **The processor fails too.** It needs its own DLQ and alert. The age of the oldest unresolved failure is a good metric.

### When not to use it

If the workflow is synchronous, return the error to the caller. If the volume is low and almost every failure is instability, Sidekiq retries and someone watching the dead jobs list are enough. The processor pays off when there are **repetitive errors with a known repair**, or when a stuck message is expensive.

And there are errors no resubmission can fix. If the workflow can't move forward, what's left is undoing what was already done, which is the subject of the next post.

## How to decide

1. **Does anyone ask which step the workflow is at?** If support, customers, or auditors do, the state should be explicit.
2. **Does a silently stuck workflow cost money?** If so, same answer. You can only alert on what you can list.
3. **How many branches are there?** With few, the front controller is enough. If the state owner already has to decide paths, own up to it and use an orchestrator.
4. **Do the failures have a known repair?** If so, consider the Workflow Event. If not, start with a DLQ, an alert, and a person.

For the refund, the answers lead to explicit state in Payments and a processor for the failures. For the payment confirmation email, none of this is worth it.

### Leaving implicit state step by step

1. Make sure every event carries the `refund_id` and every step publishes its completion. Without that, there's nothing to observe.
2. Create the table and the consumer that **only observes**. The order and the decisions in the workflow don't change, so the risk is low.
3. Backfill the old refunds using the deduction in `RefundStatus`, one last time. Write the steps and the status directly, **without going through `ConfirmRefund`**: it would publish `payment.refunded` again and notify customers about last year's refunds.
4. Compare the two for a few days, then point screens and alerts at the new record.
5. Delete the old deductions.

The two subjects complete each other: explicit state shows **where** the workflow stopped, and the Workflow Event makes sure **someone** is taking care of it.

## Next post

The next post closes the distributed workflow section with **[Compensating Updates](/en/2027/02/09/compensating-updates/)**: how to undo steps that have already been confirmed.

## References

- Mark Richards, Neal Ford and Raju Gandhi, *Software Architecture Patterns, Antipatterns, and Pitfalls* (O'Reilly, 2026).
- Neal Ford, Mark Richards, Pramod Sadalage and Zhamak Dehghani, *Software Architecture: The Hard Parts* (O'Reilly, 2021), chapter 11, on distributed workflows.
- Daniel Lebrero, [summary of *Software Architecture: The Hard Parts*](https://danlebrero.com/2022/03/30/software-architecture-the-hard-parts-book-summary/).
- Mark Richards, [Lesson 81: Workflow Event Pattern](https://developertoarchitect.com/lessons/lesson81.html).
- Microsoft, [Event-driven architecture style](https://learn.microsoft.com/en-us/azure/architecture/guide/architecture-styles/event-driven), Azure Architecture Center.
