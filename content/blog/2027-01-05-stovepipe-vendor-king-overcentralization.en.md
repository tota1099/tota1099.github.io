---
title: "Stovepipe, Vendor King and Overcentralization: bolt-ons, kings and centers of gravity"
slug: stovepipe-vendor-king-overcentralization
date: 2027-01-05T09:00:00-03:00
description: "Three antipatterns closing the lack-of-architecture section: the bolt-on system, the product that rules everything, and the center everyone must touch."
categories:
  - Architecture
tags:
  - architecture-series
  - software-architecture
  - antipatterns
  - stovepipe
  - vendor-king
  - overcentralization
  - coupling
  - ruby-on-rails
---

{{< callout type="info" >}}
This post is part of a series on software architecture patterns, antipatterns, and pitfalls. [See all posts in the series](/en/tags/architecture-series/).
{{< /callout >}}

This post closes the series' section on "lack of architecture" antipatterns. So far we've seen the system nobody designed ([Architecture by Implication](/en/2026/12/22/architecture-by-implication-witches-brew/)), the one everybody designed at once ([Witches' Brew](/en/2026/12/22/architecture-by-implication-witches-brew/)), and structure that doesn't pay for itself ([Sinkhole and Lava Flow](/en/2026/12/29/architecture-sinkhole-lava-flow/)).

Today's three are about the **shape** a system takes over time:

- **Stovepipe:** the system grows one bolt-on at a time.
- **Vendor King:** a purchased product becomes the center of everything.
- **Overcentralization:** one central point ends up tying the whole system together.

## Stovepipe Architecture

### What it is

A *stovepipe* is the chimney pipe of a wood stove: a pipe someone keeps extending, one piece at a time, wherever it fits. Stovepipe Architecture is a system that grows that way: each new need is **bolted on** next to what already exists, without anyone revisiting the architecture as a whole. The result is a set of parts that work in isolation but weren't designed to work together.

The term comes from the 1998 *AntiPatterns* catalog, at two scales:

- **Stovepipe System:** within a system, subsystems are integrated in an improvised way, each with its own way of talking to the others.
- **Stovepipe Enterprise:** within a company, several systems are built independently, without coordination. Each becomes a silo, with its own data and its own rules.

### Why it looks like a good idea

Each bolt-on, on its own, is the fastest solution. "We need to send orders to the ERP" becomes a script. "We need to receive PSP webhooks" becomes a small separate app. "Finance wants a report" becomes a cloud function reading the database directly. None of these decisions requires stopping to think about the architecture, and all of them ship fast.

### How it shows up

In a Rails ecosystem that grew without revisiting its architecture, it's common to find:

- The main monolith.
- A separate Sinatra app just to receive webhooks, writing directly into the monolith's database.
- A scheduled rake task that generates a CSV and sends it to the ERP over SFTP.
- A serverless function that reads a database replica to build reports.
- A second Rails app, from a team that "needed independence", replicating some of the first one's tables.

Each piece has its own way of handling errors, authentication, logs, and deploys. To understand the flow of a payment, you have to visit five places.

Here's the webhook app from the inside:

```ruby
# Separate Sinatra app with direct access to the monolith's database
post "/webhooks/psp" do
  event = JSON.parse(request.body.read)
  DB[:orders]
    .where(payment_reference: event["charge_id"])
    .update(payment_status: "paid")
  200
end
```

It's only a few lines, and it works. But the order became "paid" without going through the `Order` model: no validation ran, stock wasn't updated, and the confirmation email never went out. And if someone renames the `payment_status` column in the monolith, every monolith test still passes while payments stop being confirmed in production. The coupling exists; it just isn't written down anywhere.

The enterprise version is typical of companies that grow through acquisitions: each acquired company brings its systems, and integration happens point to point, as needed. Within a few years, there are three customer registries, two billing engines, and a web of integrations nobody can draw in full.

### How it relates to previous posts

Stovepipe is often the consequence of the two antipatterns from [post 3](/en/2026/12/22/architecture-by-implication-witches-brew/). With nobody deciding (Architecture by Implication), each bolt-on is built the way whoever needed it wanted. With everybody deciding (Witches' Brew), each bolt-on is built with the favorite technology of whoever was in the room.

### The way out

The question the authors use for this antipattern is: **how do you iterate on an architecture?** The central idea is that architecture isn't designed once and done. It has to be revisited with every relevant change.

- **Before each bolt-on, ask where it fits.** Is "receiving webhooks" a new responsibility of the payments system, or a new service with a clear boundary? The answer may even be "a separate app", but as a conscious decision, recorded in an ADR.
- **Standardize the connections.** If the parts are going to talk, do it in a known way: events on a broker, APIs with contracts, not each one writing into the other's database.
- **In existing systems, consolidate gradually.** Pick the flow that hurts most (payments, for example), design how it should be, and migrate that flow's pieces. Everything else keeps working in the meantime.
- **In new systems, test the architecture against change.** One idea the authors bring in is Barry O'Reilly's *residuality theory*: instead of trying to predict every requirement, you put an initial design through a series of "stressors" (volume doubles, a vendor goes down, a regulation changes) and see what has to change for it to survive. What's left after that exercise is an architecture better prepared to grow without bolt-ons.

In the webhook app, standardizing the connection means replacing database access with a contract. The app stays separate, but it only receives, validates, and forwards. The monolith decides what happens to the order:

```ruby
# The webhook app checks the signature and forwards
post "/webhooks/psp" do
  payload = request.body.read
  halt 401 unless valid_signature?(payload, request.env["HTTP_X_ACME_SIGNATURE"])

  event = JSON.parse(payload)
  OrdersApi.confirm_payment(reference: event["charge_id"], event_id: event["id"])
  200
end

# In the monolith: the rule stays with the owner of the order
class Internal::PaymentConfirmationsController < Internal::BaseController
  def create
    order = Order.find_by!(payment_reference: params[:reference])
    order.confirm_payment!(event_id: params[:event_id])
    head :ok
  end
end
```

The `event_id` makes it possible to ignore duplicates, since PSPs commonly resend the same webhook. The price of the change is a runtime dependency: if the monolith is down, the confirmation fails and you depend on the PSP resending it. If that's not acceptable, put a queue between the two.

## Vendor King

### What it is

Vendor King happens when the architecture is built **around a purchased product**: an ERP, an e-commerce platform, a payment gateway, a CRM. The product stops being one piece of the system and becomes its center. From then on, whoever rules your architecture is the vendor. The name comes from *Building Evolutionary Architectures*, by Neal Ford and co-authors.

### Why it looks like a good idea

Buying instead of building is often a great decision. The product already handles accounting, inventory, or billing, and the team can focus on what differentiates the business. The trouble starts when "using the product" turns into "doing everything inside the product":

- Business rules are written as product customizations.
- Other systems talk to the product through its internal tables.
- The product's data model becomes the company's data model.

### Symptoms

- You can't upgrade the product, because customizations break with every new version.
- Your delivery schedule depends on the vendor's schedule.
- Switching vendors is so expensive it's not even discussed, and the vendor knows it when renegotiating.
- The product's names and concepts are scattered all over your code.

### In the payments world

Picture a Rails app that integrates with a PSP. The Vendor King version looks like this:

```ruby
class Order < ApplicationRecord
  # PSP concepts scattered across the domain
  def pay!
    response = AcmePsp::Charge.create(
      acme_customer_id: user.acme_customer_id,
      acme_payment_method: "acme_card_v2",
      amount: total_cents
    )
    update!(acme_charge_id: response.id, acme_status: response.status)
  end
end
```

`Order` knows the PSP's customer, the payment method identifier, and the PSP's statuses. If tomorrow the company needs a second PSP, for cost, redundancy, or negotiating leverage, the change cuts across the whole system.

### The way out

The golden rule is to treat the product as **an integration point**, not as the center. Your domain speaks its own language, and a boundary layer translates to the vendor's language:

```ruby
# The domain only knows its own interface
class Order < ApplicationRecord
  def pay!(gateway: Payments.gateway)
    result = gateway.charge(customer: user, amount_cents: total_cents)
    update!(payment_reference: result.reference, payment_status: result.status)
  end
end

# The translation to the vendor is isolated in one place
module Payments
  class AcmeGateway
    def charge(customer:, amount_cents:)
      response = AcmePsp::Charge.create(
        acme_customer_id: customer.external_ids.fetch(:acme),
        acme_payment_method: "acme_card_v2",
        amount: amount_cents
      )
      Result.new(reference: response.id, status: translate(response.status))
    end
  end
end
```

This translation layer is what Domain-Driven Design calls an *anticorruption layer*: it keeps the vendor's concepts from contaminating your domain. With it, the code change for a second PSP is concentrated in a new `Gateway` class instead of cutting across the system.

It doesn't remove the whole cost of switching, though. Saved cards, for example, are usually tokens that are only valid at the PSP that issued them, and taking them elsewhere requires a migration negotiated between the two vendors. The layer isolates the **code**; the **data** held by the vendor needs its own exit plan, ideally discussed before signing the contract.

Other practices help:

- **Customize as little as possible inside the product.** Business rules that differentiate the company stay in your code.
- **Never integrate through the product's internal tables.** Use the public APIs, which are the contract the vendor commits to maintaining.

## Overcentralization

### What it is

Overcentralization happens when many parts of the system come to depend on **a single central point**: a shared database, a common library with the domain models, a "core" service everyone calls, a canonical data model for the whole company. That point becomes global coupling: any change to it affects everyone.

In the authors' latest book, the chapter on this antipattern revolves around one question: **when should I use global coupling?** The answer isn't "never". It's "very carefully".

### Why it looks like a good idea

Centralizing has strong arguments:

- **Reuse:** write once, use everywhere.
- **Single source of truth:** one customer registry, one fee calculation.
- **Consistency:** everyone follows the same rules.

And, in a small dose, it works well.

### How it shows up

The most common example in Ruby ecosystems is the shared gem that starts small and becomes the center of everything:

```ruby
# Gemfile of each of the eight services
gem "company_core", "~> 3.4"

# company_core: domain models every service uses
module CompanyCore
  class Customer; end
  class Payment; end
  class FeeCalculator; end # shared business rule
end
```

It looks great, until the billing team needs to change `FeeCalculator`. The change requires a new version of the gem, which requires updating all eight services, which requires coordinating eight teams. A rule tweak becomes a project.

The same goes for other centers:

- **Shared database:** as we saw in [post 2](/en/2026/12/15/acid-base-architecture-quantum-events-messages/), services sharing a database form **a single quantum**. A broken migration takes them all down.
- **Synchronous "core" service:** if every service calls the same central service on every request, it becomes the system's bottleneck and single point of failure.

### It's a matter of dose

Not all global coupling is bad. A helpful distinction is between:

- **Cross-cutting technical concerns**, such as logging, authentication, metrics, and an HTTP client with retries. They change rarely, carry no business rules, and benefit from standardization. Centralizing makes sense.
- **Domain rules and models**, such as fee calculation, customer registry, and payment status. They change often and differently for each area. Centralizing creates the coupling that blocks evolution.

### The way out

- **Take the domain out of the center.** The fee rule belongs to the billing service, which exposes it through an API or events. Others consume the result, not the code.
- **Accept some duplication.** Two services each with their own `Customer` class, with the fields each needs, is usually cheaper than a shared class everyone has to coordinate to change.
- **Version whatever stays central.** If something really has to be shared, treat it as a product: semantic versioning, backward compatibility, and a clear owner.

## The three side by side

| | Stovepipe | Vendor King | Overcentralization |
|---|---|---|---|
| **What it is** | A system that grows one bolt-on at a time | Architecture built around a product | Many parts depending on one central point |
| **Why it looked good** | Each bolt-on is the fastest solution | Buying is cheaper than building | Reuse and a single source of truth |
| **Symptom** | Visiting five places to understand one flow | You can't upgrade or replace the product | Every change requires coordinating all teams |
| **Way out** | Iterate on the architecture with every relevant change | Treat the product as an integration point | Centralize only the technical; decentralize the domain |

All three are antipatterns, not pitfalls: they made sense when decided, the problem is the dose, and there's a way back.

Notice also that Vendor King and Overcentralization are relatives: in both, one point gains too much gravity. The difference is that in Vendor King, that point is controlled by an external vendor.

## Next post

That wraps up the lack-of-architecture antipatterns. The next post opens the granularity section, with three problems of size: splitting into services for no reason (**Microservice All the Things**), splitting too much (**Grains of Sand**), and firing too many events (**Swarm of Gnats**).

## References

- Mark Richards and Neal Ford, *Fundamentals of Software Architecture*.
- Mark Richards, Neal Ford and Raju Gandhi, *Software Architecture Patterns, Antipatterns, and Pitfalls* (O'Reilly, 2026).
- Neal Ford, Rebecca Parsons, Patrick Kua and Pramod Sadalage, *Building Evolutionary Architectures*, chapter on pitfalls and antipatterns.
- Neal Ford, Mark Richards, Pramod Sadalage and Zhamak Dehghani, *Software Architecture: The Hard Parts*, chapter on reuse patterns.
- William Brown, Raphael Malveau, Hays McCormick and Thomas Mowbray, *AntiPatterns: Refactoring Software, Architectures, and Projects in Crisis* (Wiley, 1998).
- Barry O'Reilly, *Residues: Time, Change, and Uncertainty in Software Architecture*.
