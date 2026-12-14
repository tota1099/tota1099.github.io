---
title: "Pattern, antipattern and pitfall: what's the difference?"
slug: pattern-antipattern-and-pitfall
date: 2026-12-11T09:00:00-03:00
description: "Three words every senior dev uses and few tell apart: pattern, antipattern and pitfall in software architecture, with Ruby on Rails examples."
categories:
  - Architecture
tags:
  - architecture-series
  - software-architecture
  - patterns
  - antipatterns
  - pitfalls
  - ruby-on-rails
---

{{< callout type="info" >}}
This post is part of a series on software architecture patterns, antipatterns, and pitfalls. [See all posts in the series](/en/tags/architecture-series/).
{{< /callout >}}

I started reading *Fundamentals of Software Architecture*, by Mark Richards and Neal Ford, and decided to study in public. The series that starts here follows the catalog in the same authors' latest book, *Software Architecture Patterns, Antipatterns, and Pitfalls* (written with Raju Gandhi), which covers these concepts one by one: from ACID vs. BASE all the way to CQRS, Event Sourcing and BFF. This is the first post.

Before talking about any of them, I need to get the vocabulary right. In everyday conversation, "antipattern" has become a synonym for "bad thing", and almost nobody says "pitfall". But the three words say very different things: **whether the decision made sense**, **when the problem shows up**, and **whether there is a way back**.

## Pattern: a solution with context

A pattern is a proven solution to a recurring problem **within a context**. The idea comes from the (building) architect Christopher Alexander in the 1970s, and reached software with the "Gang of Four" book *Design Patterns* in 1994.

Every pattern has four parts, even when nobody writes them down:

1. **Name:** so we can talk without describing everything again. Saying "cache aside" is faster than explaining the whole flow.
2. **Problem:** what it solves.
3. **Solution:** the general shape, not ready-made code to copy.
4. **Consequences:** what gets better and what gets worse.

The fourth part is the most important and the most forgotten. A pattern isn't a universal "best practice"; it's a trade-off. In the authors' latest book, each pattern comes with the list of characteristics it improves and the ones it degrades.

### Example: Cache Aside in Rails

You've probably used this pattern without calling it by name:

```ruby
def exchange_rate(currency)
  Rails.cache.fetch("exchange_rate/#{currency}", expires_in: 5.minutes) do
    ExchangeRateApi.fetch(currency) # only runs on a cache miss
  end
end
```

The application checks the cache first. If it finds nothing, it goes to the source and stores the result for next time.

- **Improves:** performance and load on the external API.
- **Degrades:** consistency. For up to 5 minutes, you may be using a stale rate.

To show the rate on a dashboard, it's a great trade-off. To calculate the amount of a currency exchange operation, maybe not. The pattern is the same; the context decides whether it fits. (It comes back in a later post in the series.)

## Antipattern: the flowery path that ends badly

The term comes from Andrew Koenig, in 1995. His definition, which the authors revisit in *Building Evolutionary Architectures*, is: something that **seems like a good idea when you begin, but leads you into trouble**. Martin Fowler has a great image for it: a garden path lined with flowers that ends in a dungeon full of dragons.

Notice what this definition requires. An antipattern isn't just "a bad thing". It has two parts:

1. **At first, it looked like a good decision.** Someone chose it for a good reason.
2. **A known better alternative exists**, meaning there is a way out.

That's why antipatterns are usually noticed only **in hindsight**: when the system grows, when the team changes, or when the problem is already in production.

Two more traits help you recognize one:

- **It's a matter of dose.** A little may be acceptable; a lot becomes a problem.
- **It has a remedy.** It takes work, but there is a way back.

### Example: Architecture Sinkhole

Picture a Rails app where every request must go through a controller, a service and a repository, even when the service and the repository just pass the call along to the model. The request "drains" through the layers without any logic happening.

Splitting into layers was a good idea: it isolates business rules and makes testing easier. And some pass-through requests are normal; every layered architecture has them. The problem is the dose. When most requests just cross the layers, you pay their cost (more files, more indirection, more time to understand the flow) without getting the benefit. And there is a way out: let simple reads go straight to the model and keep the service for where there are real rules.

The Sinkhole gets its own post later in the series, with code and with the rule that helps measure the dose.

## Pitfall: it was never a good idea

Pitfall is the category Neal Ford uses to separate antipatterns from plain mistakes. It's something that **was never a good idea, even from the start**. It may look good at first glance, but it quickly reveals itself as a bad path.

How it differs from an antipattern:

- **No context justifies it.** It doesn't depend on the scenario changing later.
- **The problem shows up early**, instead of years later in production.
- **It's often irreversible**, or so expensive to undo that it amounts to a rewrite.

### An example from payments

The example the authors use is close to my own work: starting to build a financial settlement system without thinking about the architecture. There is no scenario where that's reasonable. Consistency, auditability, idempotency and availability are requirements from day one.

Another famous pitfall in their catalog is **Microservice All the Things**: splitting everything into microservices because "it's the modern way", without a concrete reason. It comes back in the sixth post.

And, going down to the code level, the most classic pitfall for anyone who handles money:

```ruby
0.1 + 0.2                             # => 0.30000000000000004
BigDecimal("0.1") + BigDecimal("0.2") # => 0.3e0
```

Storing monetary values as `Float` seems to work in the first tests, but it was never a good idea: the rounding error is there from the first cent. The alternative (integer cents or `BigDecimal`) isn't an evolution that only made sense later; it was the right answer from the start. And by the time the problem shows up, there is already wrong data stored.

## Side by side

| | Pattern | Antipattern | Pitfall |
|---|---|---|---|
| **Did it make sense originally?** | Yes, in the right context | Yes, it looked like a good idea | No, never |
| **When the problem shows up** | When the context changes | Late, in hindsight | Early |
| **Is it a matter of dose?** | Also: overused, it becomes an antipattern | Yes: a little may be fine | No |
| **Is there a way back?** | Not needed: it's the right choice in context | Yes, with effort | Often not |
| **Example** | Cache Aside | Architecture Sinkhole | Microservice All the Things |

## Same decision, three labels

The part that helped me most: the label doesn't belong to the technology, it belongs to **the decision within a context**.

The authors' example is Architecture by Implication: starting to code without thinking about architecture. A kids' soccer coach builds a simple registration site with a scaffolding generator. For that problem, no architecture is needed, and the decision is reasonable. The site works so well that other teams start using it, then the state federation, then a national association. Now there are thousands of users and requirements for scale, responsiveness and availability that didn't exist before. The code is the same; the context changed, and the original decision became an antipattern. (Architecture by Implication also gets its own post in the series.)

In the Rails world, you can see all three labels on a single decision:

- A **Rails monolith** for a new product with a small team: that's the pattern. Fast to evolve and simple to operate.
- The same monolith years later, with ten teams touching the same models and no boundaries between domains: it became an antipattern. There is a way out: modularize and extract what needs extracting.
- Starting that same product, with two devs, with fifteen microservices from day one: pitfall. It never made sense.

## Three questions to classify

When someone calls something an antipattern, it's worth asking three questions:

1. **Did it make sense when it was decided?** If not, it's a pitfall.
2. **Is the problem the dose or the existence?** If a little was fine and too much broke things, it's an antipattern.
3. **Is there a known alternative and a way back?** If so, it's an antipattern, and it's worth planning the exit. If not, it's probably a pitfall, and the lesson is for the next system.

One last detail: the authors point out that even an antipattern can be accepted deliberately, when the benefit outweighs the cost. Architecture is choosing the least-worst set of trade-offs, not the perfect one. The difference is choosing knowingly, instead of finding out later.

## Next post

The next post in the series covers **ACID vs. BASE, Architecture Quantum, and events vs. messages**, concepts that will show up in almost every pattern from here on.

## References

- Mark Richards and Neal Ford, *Fundamentals of Software Architecture*.
- Mark Richards, Neal Ford and Raju Gandhi, *Software Architecture Patterns, Antipatterns, and Pitfalls* (O'Reilly, 2026).
- Thoughtworks Technology Podcast, [Architecture antipatterns and pitfalls](https://www.thoughtworks.com/insights/podcasts/technology-podcasts/architecture-antipatterns-pitfalls).
- Neal Ford, Rebecca Parsons, Patrick Kua and Pramod Sadalage, *Building Evolutionary Architectures*, chapter on pitfalls and antipatterns.
