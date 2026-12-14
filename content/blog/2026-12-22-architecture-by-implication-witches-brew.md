---
title: "Architecture by Implication e Witches' Brew: quando ninguém decide e quando todo mundo decide"
slug: architecture-by-implication-witches-brew
date: 2026-12-22T09:00:00-03:00
description: "Dois antipadrões da falta de arquitetura: o sistema que nasce sem ninguém decidir e o que nasce com todo mundo decidindo. Com exemplos em Rails."
categories:
  - Arquitetura
tags:
  - serie-arquitetura
  - arquitetura-de-software
  - antipadrões
  - architecture-by-implication
  - witches-brew
  - adr
  - ruby-on-rails
---

{{< callout type="info" >}}
Este post faz parte da série sobre padrões, antipadrões e pitfalls de arquitetura de software. [Veja todos os posts da série](/tags/serie-arquitetura/).
{{< /callout >}}

Com o vocabulário ([padrão, antipadrão e pitfall](/2026/12/11/padrao-antipadrao-e-pitfall/)) e os fundamentos ([ACID vs. BASE, quantum e eventos](/2026/12/15/acid-base-architecture-quantum-eventos-mensagens/)) no lugar, a série entra nos antipadrões. Começo pelos dois que mais aparecem em times que "não têm tempo para arquitetura":

- **Architecture by Implication:** ninguém decide a arquitetura.
- **Witches' Brew:** todo mundo decide a arquitetura.

Parecem opostos, e são. Mas têm a mesma raiz: falta alguém responsável pela visão do sistema.

## Architecture by Implication

### O que é

Architecture by Implication (arquitetura por implicação) é começar a escrever código sem uma arquitetura definida. Não é que o sistema fique sem arquitetura, porque todo sistema tem uma. Ela só não foi **escolhida**: foi surgindo das decisões de cada PR, dos padrões do framework e do gosto de quem estava codando naquela semana. A arquitetura fica **implícita**, daí o nome.

O antipadrão aparece no catálogo clássico *AntiPatterns*, de 1998, numa versão um pouco diferente: lá, o problema é o arquiteto experiente que acha que não precisa especificar nem documentar nada, porque "já fez isso antes". Na versão do Mark Richards e do Neal Ford, o foco é sair codando sem pensar na arquitetura. As duas versões contam a mesma história: decisões importantes que ninguém tomou de forma consciente.

### Por que parece uma boa ideia

Lembra da definição de antipadrão? Tem que parecer boa ideia no começo. E esta parece muito:

- Entrega rápido. Nada de semanas de diagramas antes da primeira linha de código.
- É "ágil". Muita gente confunde "não fazer arquitetura" com "não fazer documentação excessiva".
- Para sistemas pequenos, funciona.

E esse último ponto é importante. É o caso do site de inscrições de futebol infantil que contei no [primeiro post](/2026/12/11/padrao-antipadrao-e-pitfall/): para um técnico montando um site simples, não pensar em arquitetura é a decisão certa. O antipadrão só aparece quando o site faz sucesso e vira o sistema de uma associação nacional, com requisitos de escala e disponibilidade que ninguém considerou.

### O caso Rails

Rails é um terreno especialmente fértil para esse antipadrão, justamente porque é bom. Um `rails new` já te entrega uma arquitetura: MVC, camadas, Active Record, convenções para tudo. Você pode passar anos sem tomar nenhuma decisão de arquitetura e o sistema continua funcionando.

O problema é que essa arquitetura foi pensada para o caso geral, não para o seu. Ela não sabe que o seu sistema processa pagamentos e precisa de idempotência, que o relatório financeiro vai pesar no mesmo banco do checkout ou que três times vão mexer nos mesmos models. Ninguém escolheu essas características, então ninguém as protegeu.

Um sintoma típico: o model que vai acumulando tudo, porque não existe uma decisão sobre onde cada coisa deve ficar.

```ruby
class Order < ApplicationRecord
  after_create :charge_card          # integração com o PSP
  after_create :reserve_stock        # regra de estoque
  after_commit :notify_erp           # integração com o ERP
  after_commit :send_confirmation    # e-mail
  after_update :recalculate_cashback # regra de marketing

  # ... e mais 800 linhas
end
```

Cada callback foi uma decisão razoável num PR isolado. Juntos, eles viraram uma arquitetura que ninguém desenhou: criar um pedido no console cobra o cartão de verdade, e mudar a regra de cashback exige entender a integração com o ERP.

### Sintomas

- Ninguém consegue responder "por que o sistema é assim?", só "sempre foi assim".
- As características que o sistema precisa ter (escalabilidade, disponibilidade, segurança) nunca foram listadas.
- Decisões grandes, como adicionar uma fila ou um banco novo, aparecem pela primeira vez num PR.
- Cada pessoa nova no time aprende a arquitetura lendo código, porque não existe outro lugar onde ela esteja.

### Como sair

A saída não é escrever um documento de 80 páginas. É tornar a arquitetura **explícita**, na medida certa:

1. **Liste as características de arquitetura.** O que este sistema precisa ser bom em fazer? Disponibilidade no checkout? Consistência nos pagamentos? Escalar na Black Friday? Os livros dos autores dedicam capítulos inteiros a isso, e é por onde tudo começa.
2. **Registre as decisões em ADRs.** Um ADR (*Architecture Decision Record*) é um arquivo curto que registra uma decisão: contexto, decisão e consequências. Fica no próprio repositório:

```markdown
# ADR 007: Callbacks do Order não fazem integrações externas

## Status
Aceita

## Contexto
Criar um pedido dispara cobrança, ERP e e-mail via callbacks.
Isso torna os testes lentos e o console perigoso.

## Decisão
Integrações externas saem dos callbacks e passam a ser
disparadas por jobs a partir de um service de checkout.

## Consequências
+ Model fica só com regras do próprio pedido.
- Mais uma camada para entender no fluxo de checkout.
```

3. **Proteja as decisões com testes.** Uma decisão que ninguém verifica acaba sendo desfeita no próximo PR apressado. Os autores chamam esse tipo de teste de *fitness function*. Pode ser tão simples quanto isto:

```ruby
RSpec.describe "Regras de arquitetura" do
  it "models não chamam o cliente do PSP diretamente" do
    offenders = Dir["app/models/**/*.rb"].select do |file|
      File.read(file).include?("PaymentsClient")
    end

    expect(offenders).to be_empty
  end
end
```

Para regras de fronteira entre módulos, o Packwerk, do Shopify, faz isso de forma mais completa.

## Witches' Brew

### O que é

Witches' Brew (caldeirão de bruxa) é o oposto: a arquitetura é desenhada por um grupo grande, sem ninguém responsável pela visão do todo, e o resultado é uma mistura de ideias sem coerência. Também é conhecido como *design by committee*, ou "projeto feito por comitê".

Cada pessoa joga um ingrediente no caldeirão: alguém quer Kafka, outro quer GraphQL, outro quer microsserviços, outro acabou de ler sobre event sourcing. Todo mundo é ouvido, todo mundo concorda com um pouco de tudo, e o sistema final tem de tudo um pouco, sem que nada se encaixe.

### Por que parece uma boa ideia

- É inclusivo. Ninguém se sente ignorado.
- Parece reduzir risco: "várias cabeças pensam melhor que uma".
- Evita conflito. É mais fácil aceitar a ideia de todos do que dizer não para alguém.

O problema é que consenso não é o mesmo que coerência. Uma arquitetura precisa fazer escolhas, e escolher é dizer não para alternativas razoáveis.

### Como aparece num sistema Rails

Abra um monólito Rails com alguns anos e vários times, e procure por:

```ruby
# app/services/checkout_service.rb
CheckoutService.new(order).call

# app/interactors/refund_payment.rb    (gem interactor)
RefundPayment.call(payment: payment)

# app/operations/capture/operation.rb  (Trailblazer)
Capture::Operation.call(params: params)

# app/models/order.rb
after_commit :process_payment          # e alguém ainda usa callbacks
```

Quatro jeitos de escrever regra de negócio no mesmo app. Somam-se a isso Sidekiq e Delayed Job ao mesmo tempo, dois clientes HTTP, metade da API em REST e metade em GraphQL. Nenhuma dessas escolhas é ruim sozinha. O antipadrão está na mistura sem critério: para mudar qualquer fluxo, você precisa saber qual dos estilos aquele pedaço usa e por quê, e ninguém sabe o porquê.

Em sistemas distribuídos, o caldeirão costuma ser pior: alguns serviços se falam por HTTP síncrono, outros por eventos, outros por um banco compartilhado, sem nenhuma regra que diga quando usar cada um.

### Sintomas

- Para cada tipo de problema, existem duas ou três soluções diferentes no código.
- As decisões de arquitetura saem de reuniões grandes que terminam com "vamos fazer um pouco de cada".
- Ninguém sabe dizer quem tem a palavra final sobre a arquitetura.
- Pessoas novas no time demoram muito para ficar produtivas, porque não há um jeito padrão de fazer as coisas.

### Como sair

1. **Tenha alguém responsável pela visão.** Não é um ditador: é quem ouve todo mundo, analisa os trade-offs, decide e registra. Pode ser um arquiteto, um tech lead ou um pequeno grupo com papel claro.
2. **Analise trade-offs em vez de somar ideias.** A pergunta não é "qual ideia é boa?", porque quase todas são. A pergunta é "qual se encaixa nas características que este sistema precisa ter?".
3. **Defina o caminho padrão.** "Regra de negócio vai em service objects; jobs usam Sidekiq; APIs públicas são REST." Quem quiser fugir do padrão pode, mas com um ADR justificando.
4. **Convirja aos poucos.** Ninguém reescreve tudo de uma vez. Código novo segue o padrão, e o antigo migra quando alguém precisar mexer nele.

É uma questão de dose, como todo antipadrão. Diversidade com motivo é saudável: usar Go num serviço que precisa de muita concorrência, num ecossistema Rails, pode ser uma ótima decisão. O que caracteriza o caldeirão é a diversidade **sem** motivo.

## Os dois lado a lado

| | Architecture by Implication | Witches' Brew |
|---|---|---|
| **Quem decide** | Ninguém | Todo mundo |
| **Resultado** | Arquitetura implícita, que ninguém escolheu | Mistura de ideias sem coerência |
| **Por que parecia boa** | Entrega rápido, funciona para sistemas pequenos | Inclusivo, evita conflito |
| **Sintoma principal** | "Sempre foi assim" | "Aqui cada parte é de um jeito" |
| **Saída** | Tornar a arquitetura explícita: características, ADRs, testes | Dar dono à visão: trade-offs, caminho padrão, ADRs |

Usando as três perguntas do [primeiro post](/2026/12/11/padrao-antipadrao-e-pitfall/), os dois são antipadrões, e não pitfalls: fizeram sentido no começo, o problema está na dose e existe um caminho de volta.

E eles costumam aparecer juntos. Um time começa sem arquitetura definida; quando o sistema cresce e os problemas aparecem, a reação é chamar todo mundo para opinar, sem ninguém para decidir. É assim que nascem sistemas feitos de pedaços que não conversam entre si, o que tem nome próprio: **Stovepipe Architecture**, assunto do quinto post.

## Próximo post

O próximo post fala de mais dois antipadrões de falta de arquitetura: **Architecture Sinkhole**, que já apareceu como exemplo no primeiro post, e **Lava Flow**.

## Referências

- Mark Richards e Neal Ford, *Fundamentos da Arquitetura de Software*.
- Mark Richards, Neal Ford e Raju Gandhi, *Software Architecture Patterns, Antipatterns, and Pitfalls* (O'Reilly, 2026).
- William Brown, Raphael Malveau, Hays McCormick e Thomas Mowbray, *AntiPatterns: Refactoring Software, Architectures, and Projects in Crisis* (Wiley, 1998).
- Thoughtworks Technology Podcast, [Architecture antipatterns and pitfalls](https://www.thoughtworks.com/insights/podcasts/technology-podcasts/architecture-antipatterns-pitfalls).
- [Packwerk](https://github.com/Shopify/packwerk), do Shopify.
