---
title: "Architecture Sinkhole and Lava Flow: structure that doesn't pay for itself"
slug: architecture-sinkhole-lava-flow
date: 2026-12-29T09:00:00-03:00
description: "Layers that only pass calls along and old code nobody dares to delete: two antipatterns that cost without delivering. With Rails examples."
categories:
  - Architecture
tags:
  - architecture-series
  - software-architecture
  - antipatterns
  - architecture-sinkhole
  - lava-flow
  - layered-architecture
  - ruby-on-rails
---

{{< callout type="info" >}}
This post is part of a series on software architecture patterns, antipatterns, and pitfalls. [See all posts in the series](/en/tags/architecture-series/).
{{< /callout >}}

In the [previous post](/en/2026/12/22/architecture-by-implication-witches-brew/) we looked at two antipatterns about **who decides** the architecture. Today's two are about what stays in the system **after** the decisions:

- **Architecture Sinkhole:** layers that exist but do nothing.
- **Lava Flow:** code nobody knows whether it still does anything, so nobody deletes it.

They have something in common: they're structure that costs (to read, maintain, and test) without giving value back.

## Architecture Sinkhole

The Sinkhole already showed up as an example in the [first post](/en/2026/12/11/pattern-antipattern-and-pitfall/). Now we can understand why it happens, and that starts with layered architecture.

### First: open and closed layers

Layered architecture is the most common style there is. The classic shape has four layers: presentation, business, persistence, and database. Each layer has a role, and a request travels down from one to the next.

The key concept is that each layer can be **closed** or **open**:

- **Closed layer:** the request must go through it to reach the layer below. The controller can't talk to the database directly; it has to go through the service.
- **Open layer:** the request can skip this layer and go straight to the next one.

![Closed layers: controller, service, repository and database in sequence. Open service layer: the controller goes through the service or straight to the model for a simple read](/media/diagramas/camadas-en.svg)

Closed layers create what Mark Richards calls **layers of isolation**: a change inside one layer doesn't leak into the others, because nobody is allowed to skip a neighbor. If you swap the database, only the persistence layer changes. That's the benefit that justifies having layers.

### What the Sinkhole is

The Architecture Sinkhole happens when a request goes through every layer without any of them doing anything beyond passing the call along. It drains through the system like water down a sinkhole.

```ruby
class OrdersController < ApplicationController
  def show
    @order = OrderService.new.find(params[:id])
  end
end

class OrderService
  def find(id)
    OrderRepository.new.find(id) # no logic: just passes it on
  end
end

class OrderRepository
  def find(id)
    Order.find(id)               # no logic: just passes it on
  end
end
```

Three files, three classes, and two indirections to do what `Order.find(params[:id])` already does.

### Why it looks like a good idea

Closing every layer is the simplest way to guarantee isolation. The rule is easy to explain ("the controller always calls a service, the service always calls a repository") and easy to review in a PR. Nobody has to decide anything case by case.

### It's a matter of dose: the 80/20 rule

Every layered architecture has some pass-through requests, and that's fine. The reference Mark Richards uses, in his *Software Architecture Patterns* report, is an 80/20 rule: if **up to 20%** of requests are sinkholes, that's the normal cost of having layers. If most requests just cross the layers, you're paying the price of isolation without getting the benefit, which is a sign that the architecture style doesn't fit the problem.

### The Rails case

The interesting part is that Rails, by default, is already an architecture of **open** layers: the controller talks to the model directly, and the model is both business logic and persistence (that's the Active Record pattern). In Rails, the Sinkhole almost always comes from a team decision: bringing closed layers from other ecosystems, with mandatory services and repositories for everything, including plain CRUD.

Services aren't bad. They're great where there's real logic: a checkout that reserves stock, charges the card, and fires events. The problem is the "always" rule, which forces you to create a service even for a simple read.

### The way out

There are two paths, with different trade-offs:

1. **Open layers selectively.** Simple reads go straight to the model; flows with logic go through the service:

```ruby
class OrdersController < ApplicationController
  def show
    @order = Order.find(params[:id]) # simple read: skips the service layer
  end

  def create
    result = Checkout.new(current_user, order_params).call # real logic: goes through the service
    # ...
  end
end
```

You gain less code and less indirection. The price is that the controller now knows about Active Record, meaning less isolation. That's why you should **record which layers are open and why** in an ADR, as we saw in the [previous post](/en/2026/12/22/architecture-by-implication-witches-brew/). An undocumented open layer eventually turns into "everyone skips whatever layer they want".

2. **Rethink the style.** If almost everything is a sinkhole, maybe the problem isn't the dose but the style. Mostly-CRUD systems don't benefit from closed layers. Systems with many domains may gain more by organizing code by domain (payments, orders, stock) than by technical layer. This topic comes back later in the series.

## Lava Flow

### What it is

Lava Flow is code that entered the system in a provisional version (a prototype, a proof of concept, a "temporary" fix), went to production unfinished, and **hardened**. Like lava that cools into rock, it stays there: nobody really knows what it does, nobody remembers why it was written, and nobody dares to remove it.

The name comes from the 1998 *AntiPatterns* catalog, which already described it as common in companies that rush prototypes into production.

### Why it looks like a good idea

- Putting the prototype in production delivers value fast.
- "If it works, don't touch it" sounds prudent.
- Deleting code feels risky; leaving it feels safe.

Each decision on its own is reasonable. The problem is the accumulation: over time, other parts of the system start depending on the provisional code, and the lava hardens for good.

### How it shows up in a Rails system

Look for:

- Classes with `Old`, `Legacy`, `V1`, or `Temp` in their names that are still in the code years later.
- Feature flags turned on for 100% of users for months, with both paths still in the code.
- Database columns nobody reads, but nobody is sure can be removed.
- Scheduled jobs that run every night without anyone knowing who consumes the result.
- Half-finished migrations: the new payments service already exists, but the old calculation stays in the monolith "just in case", and now there are two ways to calculate the same fee.

```ruby
class FeeCalculator
  def call(payment)
    if Flipper.enabled?(:new_fee_rules) # on for 100% since March
      NewFeeRules.call(payment)
    else
      # TODO: remove after the migration (2024)
      LegacyFeeCalculator.new(payment).calculate
    end
  end
end
```

That last case is the most dangerous one architecturally. A migration that never ends leaves two versions of the system living side by side, and both have to be maintained, tested, and understood.

### Why it's a problem

- **Cognitive load:** newcomers have to understand dead code to find out it's dead.
- **Fear of change:** if nobody knows what a piece does, any refactoring near it becomes a risk.
- **Real cost:** slow tests, outdated dependencies used only by the old code, vulnerabilities in gems nobody needs.

### The way out

The reason nobody deletes the lava is uncertainty. So the way out starts by trading uncertainty for data:

1. **Measure usage in production.** Instrument the suspicious code and wait a while:

```ruby
class LegacyFeeCalculator
  def calculate
    Rails.logger.warn(event: "legacy_code_hit", name: self.class.name)
    # ...
  end
end
```

How long to wait depends on the business cycle: 30 or 60 days are enough for an everyday flow, but not for a calculation that only runs at quarterly or annual closing. If no log shows up over a full cycle, you have evidence to delete it. Tools like Coverband, which measures code coverage in production, do this at scale by showing which lines never run.

2. **Delete with a safety net.** Remove it in a small PR, with passing tests and close monitoring during the deploy. Deleted code stays in Git history, so you can bring it back if needed.

3. **Finish your migrations.** Every migration needs an exit criterion and a date to remove the old path. Put that in the migration's ADR.

4. **Prevent it.** A prototype that goes to production needs an owner and a deadline to be rewritten or accepted as permanent. Feature flags are born with a removal date.

## Side by side

| | Architecture Sinkhole | Lava Flow |
|---|---|---|
| **What it is** | Layers that only pass calls along | Provisional code that hardened |
| **Why it looked good** | Simple rule that guarantees isolation | Ship fast, don't touch what works |
| **Symptom** | Services and repositories that only delegate | `Legacy`, `TODO: remove`, eternal flags |
| **Acceptable dose** | Up to ~20% of requests | Little, and always with a deadline |
| **Way out** | Open layers deliberately or change the style | Measure usage, delete, finish migrations |

By the criteria from the [first post](/en/2026/12/11/pattern-antipattern-and-pitfall/), both are antipatterns: they made sense when decided, the problem is the dose, and there's a way back.

## Next post

The next post wraps up the lack-of-architecture section with three antipatterns: **Stovepipe**, **Vendor King**, and **Overcentralization**.

## References

- Mark Richards and Neal Ford, *Fundamentals of Software Architecture*, chapter on the layered style.
- Mark Richards, *Software Architecture Patterns* (O'Reilly).
- Mark Richards, Neal Ford and Raju Gandhi, *Software Architecture Patterns, Antipatterns, and Pitfalls* (O'Reilly, 2026).
- William Brown, Raphael Malveau, Hays McCormick and Thomas Mowbray, *AntiPatterns: Refactoring Software, Architectures, and Projects in Crisis* (Wiley, 1998).
- [Coverband](https://github.com/danmayer/coverband), production code coverage for Ruby.
