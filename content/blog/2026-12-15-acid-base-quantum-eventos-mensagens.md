---
title: "ACID vs. BASE, architecture quantum e eventos vs. mensagens"
slug: acid-base-architecture-quantum-eventos-mensagens
date: 2026-12-15T09:00:00-03:00
description: "Três conceitos que contam uma história só: até onde vai uma transação, o que é um architecture quantum e como os serviços conversam. Com exemplos em Rails."
categories:
  - Arquitetura
tags:
  - serie-arquitetura
  - arquitetura-de-software
  - acid
  - base
  - architecture-quantum
  - eventos
  - mensageria
  - ruby-on-rails
---

{{< callout type="info" >}}
Este post faz parte da série sobre padrões, antipadrões e pitfalls de arquitetura de software. [Veja todos os posts da série](/tags/serie-arquitetura/).
{{< /callout >}}

No [post anterior](/2026/12/11/padrao-antipadrao-e-pitfall/) acertei o vocabulário: padrão, antipadrão e pitfall. Antes de entrar nos padrões em si, faltam três conceitos que vão aparecer em praticamente todos eles: **ACID vs. BASE**, **architecture quantum** e **eventos vs. mensagens**.

Parecem três assuntos soltos, mas contam uma história só. Vou usar o mesmo exemplo do começo ao fim.

## O cenário

Um e-commerce em Rails. Quando o cliente paga, três coisas precisam acontecer: o pedido muda para "pago", o pagamento é registrado e o estoque é baixado.

## ACID: tudo ou nada, agora

Num monólito com um banco só, isso se resolve com uma transação:

```ruby
ActiveRecord::Base.transaction do
  order.update!(status: "paid")
  Payment.create!(order: order, amount_cents: order.total_cents)
  order.items.each { |item| item.product.decrement!(:stock, item.quantity) }
end
```

Se qualquer linha levantar uma exceção, o banco desfaz tudo. Isso é ACID, as quatro garantias de uma transação num banco relacional:

- **Atomicidade:** tudo ou nada. Não existe pedido pago sem pagamento registrado.
- **Consistência:** a transação leva o banco de um estado válido para outro estado válido, respeitando as regras (constraints, chaves estrangeiras).
- **Isolamento:** transações que rodam ao mesmo tempo não enxergam o estado intermediário umas das outras.
- **Durabilidade:** depois do commit, o dado não se perde, nem se o servidor cair logo em seguida.

É confortável: o banco cuida de tudo. O problema é que essa garantia só vale **dentro de um banco de dados**.

## Quando o pagamento vira outro serviço

Agora imagine que o pagamento sai do monólito e vira um serviço próprio, com banco próprio. O código parece quase igual:

```ruby
ActiveRecord::Base.transaction do
  order.update!(status: "paid")
  PaymentsClient.charge(order_id: order.id, amount_cents: order.total_cents) # chamada HTTP
  order.items.each { |item| item.product.decrement!(:stock, item.quantity) }
end
```

Mas não é. Se a baixa de estoque falhar, o Rails desfaz o `update!` do pedido, só que a cobrança já aconteceu no outro serviço, e o seu banco não tem como desfazê-la. Pior: se a chamada HTTP der timeout, você nem sabe se o cliente foi cobrado.

Não existe um `transaction do` que atravesse dois bancos de forma simples. Existem transações distribuídas, como o *two-phase commit*, mas elas são lentas, frágeis e raramente usadas entre serviços.

## BASE: disponível agora, consistente daqui a pouco

A alternativa é aceitar que, por um tempo, os dados vão discordar entre os serviços, e garantir que eles acabem convergindo. Esse é o modelo BASE, sigla popularizada por Dan Pritchett, do eBay, em 2008, como contraponto (e trocadilho químico) ao ACID:

- **Basically Available (basicamente disponível):** o sistema continua respondendo, mesmo que uma parte dele esteja fora do ar.
- **Soft state (estado flexível):** o estado pode mudar sem nova entrada do usuário, enquanto as informações se propagam.
- **Eventually consistent (eventualmente consistente):** se as mudanças pararem de chegar, todos os serviços acabam concordando.

Um detalhe de tradução que confunde muita gente: *eventually*, em inglês, quer dizer "em algum momento", não "talvez". A consistência vai chegar; só não é imediata.

No nosso exemplo, o pedido fica "aguardando pagamento", o serviço de pagamento cobra e, só depois, o pedido vira "pago" e o estoque é baixado. Por alguns segundos, o pedido e o pagamento discordam, e o sistema precisa saber lidar com isso, inclusive desfazendo passos quando algo falha. (Esse "desfazer" tem nome e post próprio na série: compensating updates.)

| | ACID | BASE |
|---|---|---|
| **Onde vale** | Dentro de um banco | Entre serviços |
| **Consistência** | Imediata | Eventual |
| **Se algo falha** | Rollback automático | Você precisa compensar |
| **Prioridade** | Correção dos dados | Continuar disponível |
| **Custo** | Simples de programar | Mais difícil de raciocinar |

Nenhum dos dois é melhor; é um trade-off. Saldo de conta e conciliação financeira pedem ACID. Contador de curtidas convive muito bem com BASE.

## Architecture quantum: onde termina um pedaço do sistema

Fica a pergunta: onde dá para usar ACID e onde você é obrigado a usar BASE? O conceito que responde é o **architecture quantum**.

A definição aparece no Fundamentos e é refinada no *Software Architecture: The Hard Parts*. Traduzindo e simplificando, um quantum é um pedaço do sistema que:

1. **Pode ser implantado sozinho**, junto com tudo de que precisa para funcionar, como o próprio banco de dados.
2. **Tem alta coesão funcional:** cuida de uma responsabilidade bem definida e completa.
3. **Tem alto acoplamento estático:** as partes que precisam umas das outras para subir (código, banco, bibliotecas compartilhadas) estão todas dentro dele.
4. **Tem acoplamento dinâmico síncrono:** as partes dele conversam de forma síncrona, esperando a resposta umas das outras.

Um detalhe de nomenclatura antes dos exemplos: o plural de *quantum* é *quanta*, em latim, como na física. É o termo que os livros usam, então vou mantê-lo. Sempre que ler "quanta", entenda "várias partes independentes do sistema".

Fica mais claro com exemplos:

- **Um monólito Rails com um Postgres** é um quantum. Tudo sobe junto, cai junto e escala junto.
- **Cinco microsserviços que compartilham o mesmo banco** ainda são um quantum. O banco compartilhado amarra todos: uma migration quebrada derruba os cinco. São microsserviços no nome e um monólito na prática.
- **Serviços com bancos próprios, conversando por eventos assíncronos**, formam vários quanta: cada serviço é um quantum separado.
- **Dois serviços com bancos próprios, em que um chama o outro por HTTP síncrono** a cada requisição, se comportam como um quantum só durante essa chamada. Se o serviço de pagamento cair, o checkout cai junto.

![Três cenários: um monólito com um banco (um quantum), dois serviços com banco compartilhado (ainda um quantum) e checkout e pagamentos com bancos próprios ligados por eventos via broker (dois quanta)](/media/diagramas/quanta-pt.svg)

### Por que isso importa

Porque as características de arquitetura (escalabilidade, disponibilidade, desempenho) valem **por quantum**. Se o checkout precisa aguentar a Black Friday e o relatório financeiro não, mas os dois estão no mesmo quantum, você escala os dois juntos e paga por isso. Quando cada um é um quantum separado, cada parte pode ter as características de que precisa.

E é aqui que os conceitos se encontram: **dentro de um mesmo quantum, você pode usar ACID. Entre um quantum e outro, você precisa de BASE.** Dividir o sistema em vários quanta dá independência a cada parte, e o preço dessa independência é abrir mão da consistência imediata.

## Eventos vs. mensagens: como as partes conversam

Se um quantum não pode esperar a resposta do outro (senão os dois viram um só), a conversa entre eles precisa ser assíncrona, por meio de um broker: RabbitMQ, Kafka, SQS ou até o Redis do Sidekiq. E aí aparece a última distinção: o que você está enviando é um evento ou uma mensagem?

**Mensagem** é um pedido direcionado: "faça isto". Tem um destinatário específico, que normalmente lê de uma fila, e quem envia espera que aquilo seja feito. O nome é imperativo: `CobrarPagamento`, `EnviarRecibo`.

**Evento** é um fato: "isto aconteceu". Quem publica não sabe, nem precisa saber, quem vai reagir. Pode ser ninguém, pode ser dez serviços. O nome fica no passado: `PagamentoAutorizado`, `PedidoCriado`.

No Rails, dá para ver os dois com ferramentas que você já conhece. Um job do Active Job é uma mensagem: tem um destinatário certo.

```ruby
# Mensagem: um comando com destinatário certo
ChargePaymentJob.perform_later(order.id)
```

Já o `ActiveSupport::Notifications` é um pub/sub que roda dentro do processo e ilustra bem a ideia de evento:

```ruby
# Evento: um fato publicado para quem quiser ouvir
ActiveSupport::Notifications.instrument("payment.authorized", order_id: order.id)

# Quem se interessa se inscreve. Quem publica não conhece nenhum deles.
ActiveSupport::Notifications.subscribe("payment.authorized") do |event|
  FulfillmentJob.perform_later(event.payload[:order_id])
end

ActiveSupport::Notifications.subscribe("payment.authorized") do |event|
  ReceiptMailer.with(order_id: event.payload[:order_id]).paid.deliver_later
end
```

Num sistema distribuído de verdade, o evento iria para um tópico no Kafka ou no SNS, mas a relação entre quem publica e quem escuta é a mesma. Amanhã, se o antifraude também quiser saber de pagamentos autorizados, ele se inscreve, e o código que publica o evento não muda.

![Mensagem: o checkout envia CobrarPagamento para uma fila lida pelo serviço de pagamentos. Evento: pagamentos publica PagamentoAutorizado num tópico ouvido por nota fiscal, e-mail e antifraude](/media/diagramas/eventos-mensagens-pt.svg)

Na fila, a mensagem tem um destinatário certo. No tópico, o evento chega a quem tiver se inscrito.

| | Mensagem | Evento |
|---|---|---|
| **Significa** | "Faça isto" | "Isto aconteceu" |
| **Destinatário** | Um, conhecido | Zero ou vários, desconhecidos |
| **Nome** | Imperativo | No passado |
| **Quem decide o que acontece** | Quem envia | Quem recebe |
| **Estrutura típica** | Fila | Tópico |

Um detalhe técnico: os dois viajam pelo broker do mesmo jeito, como um pacote de dados. Por isso parte da literatura, como o *Enterprise Integration Patterns*, trata evento como um tipo de mensagem. A diferença está na intenção, e é a intenção que muda o acoplamento.

### Qual usar

- Use **mensagem** quando você precisa que uma coisa específica seja feita por alguém específico e se importa com o resultado. Exemplo: cobrar o cartão.
- Use **evento** quando você está avisando que algo já aconteceu e não quer que o seu serviço mude toda vez que surgir um novo interessado. Exemplo: pagamento autorizado, que interessa à nota fiscal, ao e-mail, ao antifraude e ao analytics.

Um erro comum é o comando disfarçado de evento: publicar `PagamentoPrecisaSerCapturado` num tópico, esperando que um serviço específico reaja. Se você precisa que alguém específico faça algo, é uma mensagem; chame-a pelo nome.

### Como garantir que o evento sai: o outbox

Uma pergunta aparece logo: se o pedido é gravado no banco e o evento vai para o broker, o que acontece se o processo cair entre um passo e outro? Você fica com um pedido pago sem evento publicado, ou com um evento publicado de algo que sofreu rollback. É o problema da escrita dupla: banco e broker não participam da mesma transação.

A solução mais usada é o padrão **outbox**. O evento é gravado numa tabela do **mesmo banco**, dentro da **mesma transação**, e um processo separado publica essa tabela no broker depois:

```ruby
ActiveRecord::Base.transaction do
  order.update!(status: "paid")
  OutboxEvent.create!(name: "payment.authorized", payload: { order_id: order.id })
end
# depois, um worker lê a tabela outbox e publica cada evento no broker
```

Repare que ele junta os dois mundos deste post: a gravação local é ACID (o pedido e o evento são gravados juntos, ou nenhum dos dois é), e a propagação é BASE (o evento chega aos outros serviços em algum momento). O preço é que o worker pode publicar o mesmo evento duas vezes, se cair logo depois de enviar. Por isso, quem consome precisa ser **idempotente**: processar o mesmo `payment.authorized` duas vezes não pode gerar duas baixas de estoque.

Uma dica para quem usa Rails: se a sua fila de jobs vive no mesmo banco da aplicação (o GoodJob, ou o Solid Queue configurado no banco principal), enfileirar um job dentro da transação já funciona como um outbox. Com o Sidekiq, que usa o Redis, essa garantia não existe.

## Juntando tudo

- O **quantum** define até onde vai uma transação ACID.
- **Dentro** dele, use ACID e aproveite a simplicidade.
- **Entre** um quantum e outro, a consistência é eventual (BASE).
- Quanta diferentes conversam de forma assíncrona, por **mensagens** ("faça isto") ou **eventos** ("isto aconteceu"), e essa escolha define o quanto eles ficam acoplados.

Quase todos os padrões das próximas semanas são variações dessas escolhas, e o outbox é só o primeiro deles: orquestração vs. coreografia, compensating updates, contratos de eventos, CQRS e Event Sourcing.

## Próximo post

O próximo post abre a parte de antipadrões de "falta de arquitetura": **Architecture by Implication e Witches' Brew**.

## Referências

- Mark Richards e Neal Ford, *Fundamentos da Arquitetura de Software*.
- Neal Ford, Mark Richards, Pramod Sadalage e Zhamak Dehghani, *Software Architecture: The Hard Parts* (O'Reilly, 2021).
- Dan Pritchett, "BASE: An Acid Alternative", ACM Queue, 2008.
- Gregor Hohpe, [Event-driven = Loosely coupled? Not so fast!](https://www.enterpriseintegrationpatterns.com/ramblings/eventdriven_coupling.html), Enterprise Integration Patterns.
