---
title: "Compensating Updates: undoing what has already been committed"
slug: compensating-updates
date: 2027-02-09T09:00:00-03:00
description: "Compensating isn't rolling back. Why undoing a distributed workflow is hard, what the pivot is, and how step order avoids compensations, in Rails."
categories:
  - Architecture
tags:
  - architecture-series
  - software-architecture
  - distributed-workflow
  - compensating-updates
  - saga
  - idempotency
  - microservices
  - ruby-on-rails
---

{{< callout type="info" >}}
This post is part of a series on software architecture patterns, antipatterns, and pitfalls. [See all posts in the series](/en/tags/architecture-series/).
{{< /callout >}}

The last two posts covered [who coordinates a distributed workflow](/en/2027/01/26/orchestration-vs-choreography/) and [where its state lives](/en/2027/02/02/explicit-vs-implicit-workflow-state-workflow-event/). One question is left to close this part of the series: when a step fails halfway through, what do we do with the steps that have **already been committed**?

The best-known answer is the **compensating update**: a new operation that cancels out the effect of one that has already finished. You'll also see it called a *compensating transaction*. The idea is simple to explain and easy to underestimate, because it looks like a rollback and isn't one.

## The scenario

It's the same fictional payments platform embedded in ERPs, and the same **refund** workflow:

1. **Payments** marks the charge as `refund_pending` and reserves the amount in the merchant's ledger.
2. **Banking** returns the money to the payer. It's a slow external call that can time out.
3. **Invoices** cancels the invoice, and may decline, for example because the deadline has passed.
4. **ERP** updates the merchant's receivable.
5. **Notifications** tells the payer.

Now suppose step 3 is declined. The money is already gone, and the invoice is still valid. In the [post on orchestration](/en/2027/01/26/orchestration-vs-choreography/), the business agreed to carry on and open a task for the tax team. Today the rule is stricter: **there can be no refund with a valid invoice**. The code is also a new version, simplified to focus on compensation.

## The first attempt: a handmade rollback

If you're used to `transaction do`, the reflex is to write a `rescue` that undoes everything:

```ruby
class RefundPayment
  def call(refund)
    Ledger.reserve(refund)
    BankingClient.refund(charge_id: refund.charge_id, amount_cents: refund.amount_cents)
    InvoicesClient.cancel(invoice_id: refund.invoice_id)
    ErpClient.update_receivable(charge_id: refund.charge_id, status: "refunded")
    NotificationsClient.refund_completed(charge_id: refund.charge_id)
  rescue StandardError
    BankingClient.charge_again(charge_id: refund.charge_id) # does this even exist?
    Ledger.release(refund)
    raise
  end
end
```

This code has four problems, and one more `rescue` won't fix any of them:

- **It doesn't know what happened.** The `rescue` is the same whether step 2 or step 5 failed.
- **It treats a timeout as a failure.** If the bank didn't answer, the money may have been returned. Releasing the reserve in that case gives the same money away twice: to the payer and to the merchant.
- **It lives only in memory.** If the process dies after step 2, the `rescue` never runs, and nobody finds out.
- **It assumes everything can be reversed.** You can't pull money back from someone. That would be a new charge, which the payer has to agree to.

## Why compensating isn't rolling back

A rollback happens **before** the commit: to other transactions, under a relational database's normal isolation, it's as if nothing ever existed. A compensation happens **after** the commit, when the effect is already real.

The distinction is an old one. In the 1987 paper [*Sagas*](https://www.cs.cornell.edu/andru/cs711/2002fa/reading/sagas.pdf), Hector Garcia-Molina and Kenneth Salem propose splitting a long transaction into a sequence of smaller ones, each with its own compensation. They already warn that a compensation undoes the action **from a semantic point of view**, without necessarily returning the database to its previous state, and that other transactions may have seen the partial result.

In practice, this has four consequences.

### 1. The effect has already been seen

While the amount was reserved, the merchant saw a lower balance. Maybe a withdrawal was declined because of it. Releasing the reserve fixes the balance, but it doesn't bring the withdrawal back.

### 2. There is no isolation

Between a step and its compensation, the world keeps moving. That's why restoring the old value is wrong:

```ruby
# Wrong: wipes out everything that happened to the balance in the meantime
account.update!(balance_cents: balance_before_refund)
```

The compensation has to apply the **opposite effect** to the current state. In a ledger, that means a new entry. You never edit or delete the original:

```ruby
module Ledger
  # Unique index on (refund_id, kind): each entry exists at most once
  def self.reserve(refund)
    Account.lock.find_by!(merchant_id: refund.merchant_id) # one debit at a time
    balance = Entry.where(merchant_id: refund.merchant_id).sum(:amount_cents)
    raise InsufficientBalance if balance < refund.amount_cents

    Entry.create!(refund_id: refund.id, kind: "refund_reserved",
                  merchant_id: refund.merchant_id, amount_cents: -refund.amount_cents)
  end

  def self.release(refund)
    Entry.create_or_find_by!(refund_id: refund.id, kind: "refund_released") do |entry|
      entry.merchant_id  = refund.merchant_id
      entry.amount_cents = refund.amount_cents
    end
  end
end
```

Here the reserve is already the debit: if the refund succeeds, it stays as it is. If not, the ledger shows both the reserve and the release. For the merchant and for auditors, that's the truth: a refund was attempted, and it didn't go through. The unique index guarantees that repeating `release` won't credit twice.

### 3. Compensations fail too

A compensation is one more network call, open to the same timeouts and refusals. And it fails at a bad time, when something has already gone wrong. So it needs the same protections as the normal path: saved state, idempotency, retries, and somewhere to go when none of that works.

### 4. Some actions can't be reversed

It's worth going through the workflow step by step and asking "what is the opposite of this?":

| Step | Compensation | Is it equivalent? |
|---|---|---|
| Reserve the amount | Release the reserve | Almost: the balance is back, but the reserve was seen |
| Cancel the invoice | Issue another invoice | No: it's a different document, with a different number |
| Return the money | Charge the payer again | No: it depends on another person |
| Update the ERP | Update it again | Almost: someone may have already acted on the data |
| Notify the payer | Send a correction | No: the message has been read |

Filling in this table with someone from the business, before writing any code, is the most useful exercise in this post. The third column shows where the word "undo" is hiding a problem.

## The pivot: step order is an architecture decision

The table points to something better than polishing the compensations: **changing the order, so you need fewer of them**.

[Microsoft's documentation on sagas](https://learn.microsoft.com/en-us/azure/architecture/patterns/saga) names three kinds of step:

- **Compensable:** can be cancelled out by an opposite operation. These come first.
- **Pivot:** the point of no return. If it succeeds, the workflow goes all the way to the end.
- **Retryable:** these come after the pivot, are idempotent, and can be tried again until they work.

In the refund, the natural pivot is returning the money. The mistake in the original workflow is having, **after** it, a step that a business rule can decline. The fix is to swap the order: cancel the invoice first, then return the money.

![The reordered refund workflow. Before the pivot: reserve the amount and cancel the invoice. Pivot: return the money. After it: update the ERP and notify the payer. If the invoice cancellation is declined, the reserve is released; if the bank declines, a new invoice is issued and then the reserve is released](/media/diagramas/compensacao-en.svg)

The case with no automatic solution (invoice declined after the money was returned) no longer exists. In its place there's a cheaper one: if the bank declines, for example because the payer's account was closed, we have to issue another invoice.

The general rule: **whatever can be declined comes before the point of no return; after it, only what can be repeated until it works**. When two steps can be declined, as here, the pivot should be the one with the worse compensation.

It also helps to ask first. Calling `InvoicesClient.cancelable?` at the start avoids beginning refunds that are doomed. But it only lowers the odds: the answer can change between the question and the cancellation, so the compensation is still needed.

## The code, now with compensation

The refund starts in a local transaction. The `refund_pending` state works as a business-level lock, a technique called a **semantic lock**: while the charge is in that state, nobody can start another refund.

```ruby
class RequestRefund
  def call(charge)
    charge.with_lock do
      raise NotRefundable unless charge.paid?

      refund = Refund.create!(
        charge: charge,
        merchant_id: charge.merchant_id,
        invoice_id: charge.invoice_id,
        amount_cents: charge.amount_cents,
        status: "reserved"
      )
      charge.update!(status: "refund_pending")
      Ledger.reserve(refund)
      AdvanceRefundJob.perform_later(refund.id) # queue in the same database: works as an outbox
      refund
    end
  end
end
```

The comment about the queue matters. If your jobs live in Redis, use an [outbox table](/en/2026/12/15/acid-base-architecture-quantum-events-messages/), or the refund may stay reserved with nobody to carry it on.

From there, each job run performs one step and records where it stopped:

```ruby
class AdvanceRefundJob < ApplicationJob
  # Clients raise UnknownOutcome on a timeout, lost connection, or 5xx error
  retry_on UnknownOutcome, wait: 1.minute, attempts: 10 do |job, _error|
    Refund.find(job.arguments.first).update!(needs_review_at: Time.current)
  end

  def perform(refund_id)
    refund = Refund.find(refund_id)

    case refund.status
    when "reserved"         then cancel_invoice(refund)
    when "invoice_canceled" then return_money(refund) # the pivot
    when "money_returned"   then finish(refund)
    when "compensating"     then CompensateRefund.new.call(refund)
    end
  end

  private

  def cancel_invoice(refund)
    InvoicesClient.cancel(invoice_id: refund.invoice_id, idempotency_key: "refund-#{refund.id}-cancel")
    advance(refund, from: "reserved", to: "invoice_canceled", invoice_canceled_at: Time.current)
  rescue InvoicesClient::Rejected => e
    advance(refund, from: "reserved", to: "compensating", failure_reason: e.message)
  end

  def return_money(refund)
    BankingClient.refund(
      charge_id: refund.charge_id,
      amount_cents: refund.amount_cents,
      idempotency_key: "refund-#{refund.id}-bank"
    )
    advance(refund, from: "invoice_canceled", to: "money_returned") do
      refund.charge.update!(status: "refunded")
      OutboxEvent.create!(
        name: "payment.refunded",
        payload: { refund_id: refund.id, charge_id: refund.charge_id, amount_cents: refund.amount_cents }
      )
    end
  rescue BankingClient::Rejected => e
    advance(refund, from: "invoice_canceled", to: "compensating", failure_reason: e.message)
  end

  def finish(refund)
    key = "refund-#{refund.id}-done"
    ErpClient.update_receivable(charge_id: refund.charge_id, status: "refunded", idempotency_key: key)
    NotificationsClient.refund_completed(charge_id: refund.charge_id, idempotency_key: key)
    advance(refund, from: "money_returned", to: "completed")
  rescue ErpClient::Rejected
    refund.update!(needs_review_at: Time.current) # the money is gone: nothing to compensate
  end

  def advance(refund, from:, to:, **attributes)
    refund.with_lock do
      next unless refund.status == from # another run already got here

      refund.update!(status: to, **attributes)
      yield if block_given?
      AdvanceRefundJob.perform_later(refund.id) unless to == "completed"
    end
  end
end
```

The key point is the difference between two errors:

- **`Rejected`** is an answer. The other service guarantees that it did nothing, and that is the only reason it's safe to compensate.
- **`UnknownOutcome`** is the lack of an answer. It may have worked. The job tries again with the **same idempotency key** and, if it runs out of attempts, calls in a person. It never compensates.

**Compensate when you know it failed, not when you stop knowing.** Confusing the two is one of the most expensive bugs in this kind of workflow.

This depends on the other service honoring the key. Without it, the second attempt to cancel could answer "invoice already canceled", and the code would read as a refusal something that worked the first time.

And the compensation itself:

```ruby
class CompensateRefund
  def call(refund)
    invoice_id = refund.invoice_id
    if refund.invoice_canceled_at # only undo what was done
      invoice_id = InvoicesClient.issue(
        charge_id: refund.charge_id,
        idempotency_key: "refund-#{refund.id}-reissue"
      ).id
    end

    refund.with_lock do
      next unless refund.status == "compensating"

      Ledger.release(refund)
      refund.charge.update!(status: "paid", invoice_id: invoice_id)
      refund.update!(status: "rejected")
      OutboxEvent.create!(name: "refund.rejected",
                          payload: { refund_id: refund.id, reason: refund.failure_reason })
    end
  rescue InvoicesClient::Rejected
    refund.update!(needs_review_at: Time.current)
  end
end
```

Three details to notice:

- **The compensation reads what happened** instead of assuming. If the invoice was never canceled, nothing is issued.
- **The lock is released last.** The charge only goes back to `paid` once the new invoice exists. If it went back earlier, a second refund could start with the wrong invoice.
- **It can be repeated from the start.** If the process dies after issuing the invoice, the next run uses the same key and gets the same invoice back.

Here an orchestrator decides when to compensate. In choreography, each service listens for the failure event and undoes its own part. That works, but it gets harder to answer "has everyone compensated yet?".

## Before compensating, consider the alternatives

Compensating is one of the options, and often not the best one.

**Keep pushing forward.** If the failure is temporary, retrying solves it. It's simpler, and it leaves no effects that someone has to explain later. [Microsoft's own documentation on compensating transactions](https://learn.microsoft.com/en-us/azure/architecture/patterns/compensating-transaction) says the pattern might not be suitable when operations can be safely retried and most failures are transient.

**Accept an intermediate state.** This is the tax task from the orchestration post. The business prefers to return the money even if the invoice can't be canceled, and the refund ends as "completed, with a pending tax issue", and someone sorts out the invoice another way. In that case, the invoice leaves the critical path and moves to after the pivot. That's a business decision, not a coding one, and it can eliminate an entire compensation.

**Reserve and confirm.** If the other service offers a provisional operation, prefer it. Canceling a reservation is cleaner than reversing something that's already done. That's what we did with the ledger. The cost is having to deal with forgotten reservations.

**Go back to a single transaction.** If two services are always compensating for each other, the boundary may be in the wrong place. It's one of the [reasons to merge](/en/2027/01/12/microservice-all-the-things-grains-of-sand-swarm-of-gnats/) we saw in the granularity section.

## The cost of running it

Compensation is code that rarely runs, and only in bad situations. That's a recipe for finding a bug only once it's already costing money. What to budget for:

- **Failure tests at every step.** For each call, test the refusal, the timeout where nothing happened, and the timeout where the operation worked. Also test the process dying between the call and `advance`.
- **Alerts based on age.** A refund that has been in `compensating` or `invoice_canceled` for a long time is a problem, even with no exception in the logs. A periodic job should look for those cases.
- **Reconciliation.** Compare the ledger with what the bank reports. It's the safety net for whatever the workflow didn't foresee.
- **Key expiry.** Many providers keep idempotency keys for a limited time. Anyone resuming a refund that has been stuck for days should check its status with the bank before repeating the call.
- **Workflows in flight during a deploy.** Changing the step order affects refunds that started on the old version. Keep the code that understands the old states until they're all gone.
- **An owner for `needs_review_at`.** Without a person in charge, a screen, and a runbook, that field is just a polite way of losing the problem.

If you already have a workflow with none of this, the order I'd follow is: save the state and use idempotency keys; reorder the steps around the pivot; compensate by hand, with a written runbook; and automate only the compensations that happen often. The manual runbook tends to reveal rules nobody had mentioned.

## How to decide

For each step in the workflow, ask in this order:

1. **Does it really need to be a separate step?** If it fits in a local transaction, use the transaction.
2. **Can a business rule decline it?** If not, put it after the pivot and keep trying until it works.
3. **If so, is there an opposite action the business accepts?** If there is, put it before the pivot, along with its compensation.
4. **There isn't?** It's a candidate for the pivot. If you have two of those, the workflow has no complete automatic solution: negotiate an intermediate state or let a person decide.

## Side by side

| | Rollback | Compensating update | Pushing forward |
|---|---|---|---|
| **When it acts** | Before the commit | After the commit | After the commit |
| **Who does it** | The database | Your code | Your code |
| **Did others see the effect?** | No | Yes | Yes, until it completes |
| **Result** | As if nothing had happened | A new state the business can accept | The workflow completed |
| **Can it fail?** | The database guarantees it | Yes, and it needs a plan | Yes, and it needs a limit |
| **Use it when** | Everything fits in one database | There was a definitive refusal before the pivot | The failure is temporary, or the pivot has passed |

A saga doesn't give back the ACID you lost by separating the services. It trades a database guarantee for an agreement with the business about what to do when something goes wrong. The best design is usually the one where the compensation exists, has been tested, and almost never runs.

## Closing the distributed workflow section

This post ends the distributed workflow section. The three questions complete each other: who coordinates the workflow, where its state lives, and what to do when it doesn't reach the end. The next posts will show up [on the series page](/en/tags/architecture-series/).

## References

- Mark Richards, Neal Ford and Raju Gandhi, *Software Architecture Patterns, Antipatterns, and Pitfalls* (O'Reilly, 2026).
- Neal Ford, Mark Richards, Pramod Sadalage and Zhamak Dehghani, *Software Architecture: The Hard Parts* (O'Reilly, 2021), chapter 12, "Transactional Sagas".
- Hector Garcia-Molina and Kenneth Salem, [*Sagas*](https://www.cs.cornell.edu/andru/cs711/2002fa/reading/sagas.pdf) (ACM SIGMOD, 1987).
- Microsoft, [Compensating Transaction pattern](https://learn.microsoft.com/en-us/azure/architecture/patterns/compensating-transaction).
- Microsoft, [Saga design pattern](https://learn.microsoft.com/en-us/azure/architecture/patterns/saga).
- Chris Richardson, [Pattern: Saga](https://microservices.io/patterns/data/saga.html).
