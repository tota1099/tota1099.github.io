---
title: "Microservice All the Things, Grains of Sand e Swarm of Gnats: o tamanho certo das partes"
slug: microservice-all-the-things-grains-of-sand-swarm-of-gnats
date: 2027-01-12T09:00:00-03:00
description: "Dividir sem motivo, dividir demais e disparar eventos demais: três problemas de granularidade, com exemplos em Rails de uma plataforma de pagamentos."
categories:
  - Arquitetura
tags:
  - serie-arquitetura
  - arquitetura-de-software
  - antipadrões
  - pitfalls
  - granularidade
  - microsserviços
  - eventos
  - ruby-on-rails
---

{{< callout type="info" >}}
Este post faz parte da série sobre padrões, antipadrões e pitfalls de arquitetura de software. [Veja todos os posts da série](/tags/serie-arquitetura/).
{{< /callout >}}

O [post anterior](/2027/01/05/stovepipe-vendor-king-overcentralization/) fechou a parte de "falta de arquitetura". Agora começa a parte de **granularidade**, que trata de uma pergunta só: qual é o tamanho certo de cada parte do sistema?

Os três problemas de hoje são três jeitos de errar essa resposta:

- **Microservice All the Things:** dividir em serviços sem ter um motivo.
- **Grains of Sand:** dividir em serviços pequenos demais.
- **Swarm of Gnats:** disparar eventos demais, detalhados demais.

Vou contar os três como uma história contínua, em que cada problema nasce da tentativa de resolver o anterior.

## O cenário

Imagine uma plataforma de pagamentos embutida em sistemas de gestão (ERPs). O lojista emite uma cobrança pelo ERP, o cliente dele paga, e a plataforma precisa **confirmar o pagamento**: calcular a tarifa, marcar a cobrança como paga, creditar o valor líquido no extrato do lojista e avisar o ERP, que dá baixa na conta a receber.

A plataforma é fictícia. Ela começa como um monólito Rails, com seis devs:

```ruby
class ConfirmPayment
  def call(charge, paid_at:)
    charge.with_lock do      # abre uma transação e trava a cobrança
      next if charge.paid?   # o banco pode avisar o mesmo pagamento duas vezes

      fee_cents = FeePolicy.for(charge.merchant).calculate(charge.amount_cents)

      charge.update!(status: "paid", paid_at: paid_at)
      LedgerEntry.create!(
        merchant: charge.merchant,
        charge: charge,
        amount_cents: charge.amount_cents - fee_cents
      )
      ErpNotification.create!(charge: charge) # um job lê esta tabela e avisa o ERP
    end
  end
end
```

Se qualquer linha falhar, nada é gravado. Não existe cobrança paga sem crédito no extrato. Guarde esse código, porque o resto do post é sobre o que acontece com essa garantia.

![A mesma confirmação de pagamento em três momentos. No monólito, uma aplicação com um banco. Com três serviços, cobranças chama tarifas e extrato por HTTP, cada um com seu banco. Com grãos de areia, um serviço de confirmação chama cinco serviços por HTTP](/media/diagramas/granularidade-pt.svg)

## Microservice All the Things

### O que é

É partir do princípio de que microsserviços são sempre a escolha certa. A pergunta "por que dividir?" nem é feita, porque a resposta já veio pronta: "é o jeito moderno".

Ele já apareceu no [primeiro post](/2026/12/11/padrao-antipadrao-e-pitfall/) como exemplo de **pitfall**, algo que nunca foi uma boa ideia, nem no início. O erro não está em usar microsserviços. Está em tratá-los como ponto de partida, sem um problema que eles resolvam.

### Por que atrai

- Empresas que admiramos usam, e falam disso em conferências.
- O monólito está bagunçado, e dividir parece um jeito de arrumar.
- Cada time quer autonomia para fazer deploy quando quiser.

O segundo argumento é o mais perigoso. Se o time não consegue manter fronteiras claras dentro de um monólito, onde mover código custa um refactoring, dificilmente vai conseguir com uma rede no meio, onde mover código custa uma migração.

### Como aparece

O time divide a plataforma em três serviços: cobranças, tarifas e extrato. Cada um com seu repositório, seu banco e seu deploy. A confirmação fica assim:

```ruby
class ConfirmPayment
  def call(charge, paid_at:)
    fee_cents = FeesClient.calculate( # HTTP
      merchant_id: charge.merchant_id,
      amount_cents: charge.amount_cents
    )

    charge.update!(status: "paid", paid_at: paid_at) # banco de cobranças

    LedgerClient.credit( # HTTP, grava em outro banco
      merchant_id: charge.merchant_id,
      charge_id: charge.id,
      amount_cents: charge.amount_cents - fee_cents
    )
  end
end
```

O código quase não mudou, mas a garantia sumiu. Se a última chamada der timeout, a cobrança está paga e **ninguém sabe se o lojista recebeu o crédito**. Tentar de novo pode creditar duas vezes; não tentar pode deixar o lojista sem o dinheiro.

É o problema de sair do ACID que vimos no [post 2](/2026/12/15/acid-base-architecture-quantum-eventos-mensagens/). Tem solução, mas a conta agora inclui:

- chave de idempotência no crédito, para poder repetir a chamada;
- retentativas e uma rotina de conciliação entre cobranças e extrato;
- rastreamento distribuído para descobrir onde um pagamento parou;
- três pipelines, três bancos e três escalas de plantão, para os mesmos seis devs.

Nada disso melhorou o produto. O time está pagando para recuperar algo que já tinha.

### Como sair

**Comece pela fronteira, não pela rede.** O benefício que o time procurava, código organizado por assunto, não exige serviços separados. Um **monólito modular** entrega isso num deploy só, em que cada módulo expõe uma interface pública e esconde o resto:

```ruby
module Ledger
  # Única porta de entrada: ninguém de fora usa Ledger::Entry diretamente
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

Em Ruby nada impede alguém de chamar `Ledger::Entry` por fora, então a fronteira precisa de fiscalização. O [Packwerk](https://github.com/Shopify/packwerk), criado pela Shopify, ajuda a fazer isso no CI.

**Extraia um serviço quando houver um motivo que você consiga escrever.** "Os avisos de pagamento dos bancos chegam em picos que derrubam o resto da aplicação" é um motivo. "Microsserviços escalam melhor" não é.

Um alerta para quem pensa em começar modular e extrair depois: a interface do módulo pode até continuar igual, mas **a semântica muda**. Hoje, `Ledger.credit` participa da transação de quem chama. No dia em que virar uma chamada de rede, deixa de participar. Por isso, ao desenhar os módulos, anote quais chamadas dependem da mesma transação. Essas são as fronteiras mais caras de separar.

## Grains of Sand

### O que é

Aqui já existe a decisão de usar serviços, mas eles são **pequenos demais**, como grãos de areia. O Mark Richards o classifica como pitfall no relatório *Microservices AntiPatterns and Pitfalls*.

A confusão costuma vir do nome. O "micro" de microsserviço é lido como tamanho, e aí o time aplica a um serviço a régua que usaria para uma classe: "tem que fazer uma coisa só".

### Como aparece

Na plataforma, a divisão continua. Identificar a qual cobrança um pagamento se refere vira um serviço. Emitir o comprovante vira outro. Agora, confirmar um pagamento é isto:

```ruby
class ConfirmPayment
  def call(notification)
    charge    = MatchingClient.find_charge(notification) # de qual cobrança é este pagamento?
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

Cinco chamadas de rede em sequência para uma única operação de negócio. O preço aparece em três lugares:

- **Disponibilidade.** Se cada serviço fica no ar 99,9% do tempo e as falhas são independentes, os cinco juntos ficam 0,999⁵, ou cerca de 99,5%. Num mês de 30 dias, a indisponibilidade esperada passa de 43 minutos para cerca de 3 horas e meia.
- **Latência.** Os tempos das cinco chamadas se somam, e basta uma lenta para atrasar todas.
- **Mudança.** "Aceitar pagamento parcial" parece uma regra só, mas mexe na identificação, na tarifa, na cobrança, no extrato e no comprovante. São cinco PRs e cinco deploys na ordem certa.

O terceiro é o melhor sintoma. **Se os serviços quase sempre mudam juntos, eles são um serviço só**, com rede no meio.

### Como sair

A saída é **juntar de volta**, o que muita gente evita por parecer um retrocesso. Não é: granularidade se ajusta nos dois sentidos.

O serviço deve corresponder a uma **capacidade de negócio completa**, e não a um passo dela. "Confirmar pagamentos" é uma capacidade. "Calcular a tarifa" é um passo.

Dá para fazer essa junção aos poucos, um serviço por vez:

1. Traga o código para dentro do serviço que fica, como um módulo com a mesma interface do cliente HTTP.
2. Troque a chamada de rede pela chamada local, atrás de uma feature flag com data para sair (para não criar um [Lava Flow](/2026/12/29/architecture-sinkhole-lava-flow/)).
3. Migre os dados e só então junte as gravações numa transação.
4. Desligue o serviço antigo.

O passo 3 é o mais trabalhoso e o que traz o maior ganho, porque é ele que devolve a garantia do começo do post.

## Quando dividir e quando juntar

"Nem grande demais, nem pequeno demais" não ajuda ninguém numa reunião. O *Software Architecture: The Hard Parts* propõe algo mais útil: tratar granularidade como o equilíbrio entre duas forças. Os **disintegrators** são motivos para dividir, e os **integrators** são motivos para juntar.

**Motivos para dividir:**

| Critério | Pergunta | Na plataforma de pagamentos |
|---|---|---|
| **Escopo e função** | As partes fazem coisas sem relação entre si? | Confirmar pagamento e gerar relatório gerencial |
| **Volatilidade** | Uma parte muda muito mais que o resto? | Integrações com bancos mudam toda semana; o extrato, quase nunca |
| **Escalabilidade** | Uma parte recebe uma carga muito diferente? | Avisos de pagamento em pico no dia de vencimento |
| **Tolerância a falhas** | Uma parte que cai não deveria derrubar as outras? | O envio de e-mails não pode derrubar a confirmação |
| **Segurança** | Uma parte exige proteção maior? | Dados de cartão, para reduzir o escopo do PCI DSS |
| **Extensibilidade** | Uma parte vai ganhar variações novas? | Novos meios de pagamento |

**Motivos para juntar:**

| Critério | Pergunta | Na plataforma de pagamentos |
|---|---|---|
| **Transação** | As partes precisam gravar tudo ou nada? | Marcar como paga e creditar o extrato |
| **Fluxo** | As partes conversam demais para concluir uma operação? | As cinco chamadas da confirmação |
| **Código compartilhado** | As partes dependem do mesmo código de domínio? | Regras de tarifa usadas na cobrança e no estorno |
| **Dados** | As partes precisam o tempo todo dos dados umas das outras? | Cobrança e identificação do pagamento |

Os critérios não são votos para somar. Costuma haver vários ao mesmo tempo, dos dois lados, e o trabalho é explicitar a troca. Por exemplo: "separar o extrato permitiria escalá-lo sozinho, mas perderíamos a transação com a cobrança. Para nós, um crédito perdido é pior do que escalar os dois juntos." Essa frase, com esse formato, é o que vale registrar no ADR.

## Swarm of Gnats

### O que é

Swarm of Gnats é uma "nuvem de mosquitos". Cada um é inofensivo, mas juntos não deixam ninguém enxergar. Na [definição do Mark Richards](https://developertoarchitect.com/lessons/lesson198.html), é quando um serviço dispara **eventos derivados demais, pequenos e detalhados demais**. O sistema fica sobrecarregado, e ninguém mais entende o fluxo como um todo.

É o mesmo erro do Grains of Sand, só que nos eventos em vez de nos serviços. Diferente dos outros dois, este é um **antipadrão**: publicar eventos foi uma boa decisão, e o que estragou foi a dose.

### Por que parece uma boa ideia

Volte à plataforma. Em vez de juntar os serviços, o time resolveu trocar as chamadas HTTP por eventos, para desacoplar. E, já que não dá para saber o que cada consumidor vai querer no futuro, decidiu publicar tudo:

```ruby
publish("charge.matched",        charge_id: charge.id)
publish("fee.calculated",        charge_id: charge.id, fee_cents: fee_cents)
publish("charge.status_changed", charge_id: charge.id, status: "paid")
publish("ledger.entry_created",  charge_id: charge.id, amount_cents: net_cents)
publish("receipt.issued",        charge_id: charge.id, url: receipt.url)
```

No Rails, a versão mais comum disso é um `after_commit` genérico, que publica um evento a cada alteração de cada model. O que vai para o broker deixa de ser o que aconteceu no negócio e passa a ser o que aconteceu nas tabelas.

### Como aparece

Olhe para quem consome. O integrador com o ERP só quer saber uma coisa: "o pagamento foi confirmado, e qual foi o valor líquido?". Nenhum evento responde sozinho, então ele precisa montar a resposta:

```ruby
class ErpSettlementConsumer
  REQUIRED = %w[fee.calculated charge.status_changed ledger.entry_created]

  def handle(event)
    ReceivedEvent.create!(charge_id: event.charge_id, name: event.name, payload: event.payload)

    received = ReceivedEvent.where(charge_id: event.charge_id).pluck(:name)
    return if (REQUIRED - received).any? # ainda falta algum

    Erp.settle_invoice(event.charge_id)
  end
end
```

Esse código tem vários problemas:

- **Conhece o interior do outro serviço.** Ele sabe que a confirmação passa por tarifa, status e extrato. Se o fluxo mudar, ele quebra. O acoplamento que os eventos deveriam remover continua lá, agora escondido.
- **Tem condição de corrida.** Se os dois últimos eventos forem processados ao mesmo tempo, a baixa pode ser feita duas vezes ou nenhuma.
- **Pode esperar para sempre.** Se um evento se perder, a cobrança fica pendente e ninguém é avisado.
- **Vai ser copiado.** O e-mail e o antifraude precisam da mesma resposta, e cada um vai montar o próprio quebra-cabeça.

Há também o volume: 100 mil pagamentos por dia viram 500 mil eventos, multiplicados pelo número de consumidores.

### Como sair

Publique **o fato de negócio**, uma vez, quando ele estiver completo, com os dados necessários para entendê-lo:

```ruby
# Dentro da transação que confirma o pagamento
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

O `OutboxEvent` é o padrão outbox do [post 2](/2026/12/15/acid-base-architecture-quantum-eventos-mensagens/), que grava o evento na mesma transação dos dados. E o consumidor vira isto:

```ruby
class ErpSettlementConsumer
  def handle(event)
    Erp.settle_invoice(
      event.payload.fetch("charge_id"),
      net_cents: event.payload.fetch("net_cents"),
      idempotency_key: event.id # o mesmo evento pode chegar duas vezes
    )
  end
end
```

Para decidir se um evento merece existir, duas perguntas ajudam:

1. **Alguém do negócio reconheceria esse fato?** "Pagamento confirmado", sim. "Status da cobrança alterado", não.
2. **Algum consumidor consegue agir só com ele?** Se todos precisam esperar por outros eventos, ele é um pedaço, e não um fato.

### Cuidado com o exagero oposto

Um único evento `charge.updated` para tudo também é ruim: cada consumidor recebe todas as mudanças e precisa descobrir se aquela interessa. `payment.confirmed`, `payment.refunded` e `payment.failed` são fatos diferentes e merecem eventos diferentes.

O mesmo vale para o conteúdo. Colocar no payload tudo o que existe sobre a cobrança faz os consumidores dependerem de campos que você não pretendia prometer. O evento é um contrato, assunto que volta na série.

E os passos detalhados continuam úteis para depurar e auditar. Só que o lugar deles é no log e no trace, e não no broker.

## Os três lado a lado

| | Microservice All the Things | Grains of Sand | Swarm of Gnats |
|---|---|---|---|
| **O que é** | Dividir sem motivo | Serviços pequenos demais | Eventos demais, detalhados demais |
| **Classificação** | Pitfall | Pitfall | Antipadrão |
| **Por que atrai** | É o jeito moderno | "Cada serviço faz uma coisa só" | "Alguém pode precisar desse evento" |
| **Sintoma** | Muita infraestrutura, nenhum ganho no produto | Uma mudança exige vários deploys | O consumidor junta vários eventos para entender um fato |
| **Saída** | Monólito modular até haver um motivo | Juntar por capacidade de negócio | Um evento por fato de negócio |

Nos três, a unidade certa é a mesma: **o negócio**. Um serviço por capacidade de negócio, um evento por fato de negócio. Quando a divisão segue os passos técnicos, a complexidade não some; ela vai para a rede, que é o lugar mais difícil de depurar.

## Próximo post

O próximo post continua na parte de granularidade, com o **Frozen Caveman**.

## Referências

- Mark Richards, Neal Ford e Raju Gandhi, *Software Architecture Patterns, Antipatterns, and Pitfalls* (O'Reilly, 2026).
- Mark Richards, [*Microservices AntiPatterns and Pitfalls*](https://www.oreilly.com/library/view/microservices-antipatterns-and/9781492042716/) (O'Reilly), capítulo sobre Grains of Sand.
- Neal Ford, Mark Richards, Pramod Sadalage e Zhamak Dehghani, *Software Architecture: The Hard Parts* (O'Reilly, 2021), [capítulo 7, sobre granularidade](https://www.thoughtworks.com/content/dam/thoughtworks/documents/books/bk_software_architecture_hard_parts_ch7_en.pdf).
- Mark Richards e Neal Ford, *Fundamentos da Arquitetura de Software*, 2ª edição, capítulo sobre arquitetura orientada a eventos.
- Mark Richards, [Lesson 198: The Swarm of Gnats Event AntiPattern](https://developertoarchitect.com/lessons/lesson198.html).
- [Packwerk](https://github.com/Shopify/packwerk), fronteiras entre módulos em aplicações Rails.
