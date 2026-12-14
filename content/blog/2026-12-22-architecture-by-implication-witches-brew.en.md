---
title: "Architecture by Implication and Witches' Brew: when nobody decides and when everybody decides"
slug: architecture-by-implication-witches-brew
date: 2026-12-22T09:00:00-03:00
description: "Two lack-of-architecture antipatterns: the system born with nobody deciding and the one born with everybody deciding. With Rails examples."
categories:
  - Architecture
tags:
  - architecture-series
  - software-architecture
  - antipatterns
  - architecture-by-implication
  - witches-brew
  - adr
  - ruby-on-rails
---

{{< callout type="info" >}}
This post is part of a series on software architecture patterns, antipatterns, and pitfalls. [See all posts in the series](/en/tags/architecture-series/).
{{< /callout >}}

With the vocabulary ([pattern, antipattern and pitfall](/en/2026/12/11/pattern-antipattern-and-pitfall/)) and the fundamentals ([ACID vs. BASE, quantum and events](/en/2026/12/15/acid-base-architecture-quantum-events-messages/)) in place, the series moves on to antipatterns. I'll start with the two that show up most in teams that "don't have time for architecture":

- **Architecture by Implication:** nobody decides the architecture.
- **Witches' Brew:** everybody decides the architecture.

They look like opposites, and they are. But they share the same root: nobody is responsible for the system's vision.

## Architecture by Implication

### What it is

Architecture by Implication means starting to write code without a defined architecture. It's not that the system ends up without an architecture, since every system has one. It just wasn't **chosen**: it emerged from the decisions in each PR, the framework's defaults, and the taste of whoever was coding that week. The architecture is **implicit**, hence the name.

The antipattern appears in the classic *AntiPatterns* catalog from 1998, in a slightly different version: there, the problem is the experienced architect who thinks nothing needs to be specified or documented because "I've done this before". In Mark Richards and Neal Ford's version, the focus is on starting to code without thinking about architecture. Both versions tell the same story: important decisions that nobody made consciously.

### Why it looks like a good idea

Remember the definition of an antipattern? It has to look like a good idea at first. And this one does:

- It ships fast. No weeks of diagrams before the first line of code.
- It feels "agile". Many people confuse "no architecture" with "no excessive documentation".
- For small systems, it works.

That last point matters. It's the kids' soccer registration site from the [first post](/en/2026/12/11/pattern-antipattern-and-pitfall/): for a coach building a simple site, not thinking about architecture is the right call. The antipattern only shows up when the site succeeds and becomes a national association's system, with scale and availability requirements nobody considered.

### The Rails case

Rails is especially fertile ground for this antipattern, precisely because it's good. A `rails new` already hands you an architecture: MVC, layers, Active Record, conventions for everything. You can go years without making a single architecture decision and the system keeps working.

The problem is that this architecture was designed for the general case, not for yours. It doesn't know that your system processes payments and needs idempotency, that the financial report will load the same database as checkout, or that three teams will touch the same models. Nobody chose those characteristics, so nobody protected them.

A typical symptom: the model that keeps accumulating everything, because there's no decision about where each thing belongs.

```ruby
class Order < ApplicationRecord
  after_create :charge_card          # PSP integration
  after_create :reserve_stock        # stock rule
  after_commit :notify_erp           # ERP integration
  after_commit :send_confirmation    # email
  after_update :recalculate_cashback # marketing rule

  # ... and 800 more lines
end
```

Each callback was a reasonable decision in an isolated PR. Together, they became an architecture nobody designed: creating an order in the console charges a real card, and changing the cashback rule requires understanding the ERP integration.

### Symptoms

- Nobody can answer "why is the system like this?", only "it's always been like this".
- The characteristics the system needs (scalability, availability, security) were never listed.
- Big decisions, like adding a queue or a new database, show up for the first time in a PR.
- Every new team member learns the architecture by reading code, because it lives nowhere else.

### The way out

The way out isn't writing an 80-page document. It's making the architecture **explicit**, in the right dose:

1. **List the architecture characteristics.** What does this system need to be good at? Checkout availability? Payment consistency? Scaling on Black Friday? The authors' books devote whole chapters to this, and it's where everything starts.
2. **Record decisions in ADRs.** An ADR (*Architecture Decision Record*) is a short file that records a decision: context, decision, and consequences. It lives in the repository itself:

```markdown
# ADR 007: Order callbacks don't perform external integrations

## Status
Accepted

## Context
Creating an order triggers billing, ERP and email via callbacks.
This makes tests slow and the console dangerous.

## Decision
External integrations leave the callbacks and are triggered
by jobs from a checkout service.

## Consequences
+ The model only holds the order's own rules.
- One more layer to understand in the checkout flow.
```

3. **Protect decisions with tests.** A decision nobody checks ends up undone in the next rushed PR. The authors call this kind of test a *fitness function*. It can be as simple as this:

```ruby
RSpec.describe "Architecture rules" do
  it "models don't call the PSP client directly" do
    offenders = Dir["app/models/**/*.rb"].select do |file|
      File.read(file).include?("PaymentsClient")
    end

    expect(offenders).to be_empty
  end
end
```

For boundary rules between modules, Shopify's Packwerk does this more thoroughly.

## Witches' Brew

### What it is

Witches' Brew is the opposite: the architecture is designed by a large group, with nobody responsible for the overall vision, and the result is an incoherent mix of ideas. It's also known as *design by committee*.

Everyone throws an ingredient into the cauldron: someone wants Kafka, another wants GraphQL, another wants microservices, another just read about event sourcing. Everyone is heard, everyone agrees to a bit of everything, and the final system has a bit of everything, with nothing fitting together.

### Why it looks like a good idea

- It's inclusive. Nobody feels ignored.
- It seems to reduce risk: "many heads think better than one".
- It avoids conflict. Accepting everyone's idea is easier than saying no to someone.

The problem is that consensus isn't the same as coherence. An architecture has to make choices, and choosing means saying no to reasonable alternatives.

### How it shows up in a Rails system

Open a Rails monolith that's a few years old and has several teams, and look for:

```ruby
# app/services/checkout_service.rb
CheckoutService.new(order).call

# app/interactors/refund_payment.rb    (interactor gem)
RefundPayment.call(payment: payment)

# app/operations/capture/operation.rb  (Trailblazer)
Capture::Operation.call(params: params)

# app/models/order.rb
after_commit :process_payment          # and someone still uses callbacks
```

Four ways to write business logic in the same app. Add to that Sidekiq and Delayed Job at the same time, two HTTP clients, half the API in REST and half in GraphQL. None of these choices is bad on its own. The antipattern is the mix without criteria: to change any flow, you need to know which style that piece uses and why, and nobody knows why.

In distributed systems, the cauldron is usually worse: some services talk over synchronous HTTP, others through events, others through a shared database, with no rule about when to use each.

### Symptoms

- For each kind of problem, there are two or three different solutions in the code.
- Architecture decisions come out of big meetings that end with "let's do a bit of each".
- Nobody can say who has the final word on architecture.
- New team members take a long time to become productive, because there's no standard way of doing things.

### The way out

1. **Have someone own the vision.** Not a dictator: someone who listens to everyone, analyzes the trade-offs, decides, and records. It can be an architect, a tech lead, or a small group with a clear role.
2. **Analyze trade-offs instead of adding up ideas.** The question isn't "which idea is good?", because almost all of them are. The question is "which one fits the characteristics this system needs?".
3. **Define the paved road.** "Business logic goes in service objects; jobs use Sidekiq; public APIs are REST." Anyone can leave the default, but with an ADR justifying it.
4. **Converge gradually.** Nobody rewrites everything at once. New code follows the standard, and old code migrates when someone needs to touch it.

It's a matter of dose, like every antipattern. Diversity with a reason is healthy: using Go for a service that needs heavy concurrency, in a Rails ecosystem, can be a great decision. What characterizes the cauldron is diversity **without** a reason.

## Side by side

| | Architecture by Implication | Witches' Brew |
|---|---|---|
| **Who decides** | Nobody | Everybody |
| **Result** | Implicit architecture nobody chose | Incoherent mix of ideas |
| **Why it looked good** | Ships fast, works for small systems | Inclusive, avoids conflict |
| **Main symptom** | "It's always been like this" | "Every part here is different" |
| **Way out** | Make the architecture explicit: characteristics, ADRs, tests | Give the vision an owner: trade-offs, paved road, ADRs |

Using the three questions from the [first post](/en/2026/12/11/pattern-antipattern-and-pitfall/), both are antipatterns, not pitfalls: they made sense at first, the problem is the dose, and there's a way back.

And they tend to show up together. A team starts without a defined architecture; when the system grows and problems appear, the reaction is to invite everyone to weigh in, with nobody to decide. That's how systems made of pieces that don't talk to each other are born, which has its own name: **Stovepipe Architecture**, the subject of the fifth post.

## Next post

The next post covers two more lack-of-architecture antipatterns: **Architecture Sinkhole**, which already appeared as an example in the first post, and **Lava Flow**.

## References

- Mark Richards and Neal Ford, *Fundamentals of Software Architecture*.
- Mark Richards, Neal Ford and Raju Gandhi, *Software Architecture Patterns, Antipatterns, and Pitfalls* (O'Reilly, 2026).
- William Brown, Raphael Malveau, Hays McCormick and Thomas Mowbray, *AntiPatterns: Refactoring Software, Architectures, and Projects in Crisis* (Wiley, 1998).
- Thoughtworks Technology Podcast, [Architecture antipatterns and pitfalls](https://www.thoughtworks.com/insights/podcasts/technology-podcasts/architecture-antipatterns-pitfalls).
- Shopify's [Packwerk](https://github.com/Shopify/packwerk).
