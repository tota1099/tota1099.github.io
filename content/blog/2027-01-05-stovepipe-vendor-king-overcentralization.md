---
title: "Stovepipe, Vendor King e Overcentralization: puxadinhos, reis e centros de gravidade"
slug: stovepipe-vendor-king-overcentralization
date: 2027-01-05T09:00:00-03:00
description: "Três antipadrões que fecham a parte de falta de arquitetura: o sistema feito de puxadinhos, o produto que manda em tudo e o centro que todo mundo precisa tocar."
categories:
  - Arquitetura
tags:
  - serie-arquitetura
  - arquitetura-de-software
  - antipadrões
  - stovepipe
  - vendor-king
  - overcentralization
  - acoplamento
  - ruby-on-rails
---

{{< callout type="info" >}}
Este post faz parte da série sobre padrões, antipadrões e pitfalls de arquitetura de software. [Veja todos os posts da série](/tags/serie-arquitetura/).
{{< /callout >}}

Este post fecha a parte da série sobre antipadrões de "falta de arquitetura". Até aqui vimos o sistema que ninguém desenhou ([Architecture by Implication](/2026/12/22/architecture-by-implication-witches-brew/)), o que todo mundo desenhou ao mesmo tempo ([Witches' Brew](/2026/12/22/architecture-by-implication-witches-brew/)) e a estrutura que não paga o próprio custo ([Sinkhole e Lava Flow](/2026/12/29/architecture-sinkhole-lava-flow/)).

Os três de hoje são sobre a **forma** que o sistema toma com o tempo:

- **Stovepipe:** o sistema cresce de puxadinho em puxadinho.
- **Vendor King:** um produto comprado vira o centro de tudo.
- **Overcentralization:** um ponto central passa a amarrar o sistema inteiro.

## Stovepipe Architecture

### O que é

*Stovepipe* é a chaminé de fogão a lenha: um cano que alguém vai emendando, um pedaço por vez, para onde der. A Stovepipe Architecture é o sistema que cresce assim: cada necessidade nova é **acoplada do lado** do que já existe, sem que ninguém revisite a arquitetura como um todo. O resultado é um conjunto de partes que funcionam isoladamente, mas não foram pensadas para funcionar juntas.

O termo vem do catálogo *AntiPatterns*, de 1998, em duas escalas:

- **Stovepipe System:** dentro de um sistema, os subsistemas são integrados de forma improvisada, cada um com seu jeito de conversar com os outros.
- **Stovepipe Enterprise:** numa empresa, vários sistemas são construídos de forma independente, sem coordenação. Cada um vira um silo, com seus próprios dados e suas próprias regras.

### Por que parece uma boa ideia

Cada puxadinho, isoladamente, é a solução mais rápida. "Precisamos mandar pedidos para o ERP" vira um script. "Precisamos receber webhooks do PSP" vira um app pequeno separado. "O financeiro quer um relatório" vira uma função na nuvem lendo o banco direto. Nenhuma dessas decisões exige parar para pensar na arquitetura, e todas entregam rápido.

### Como aparece

Num ecossistema Rails que cresceu sem revisitar a arquitetura, é comum encontrar:

- O monólito principal.
- Um app Sinatra separado só para receber webhooks, que escreve direto no banco do monólito.
- Uma rake task agendada que gera um CSV e manda para o ERP por SFTP.
- Uma função serverless que lê uma réplica do banco para montar relatórios.
- Um segundo app Rails, de um time que "precisava de independência", que replica parte das tabelas do primeiro.

Cada peça tem seu próprio jeito de lidar com erros, autenticação, logs e deploy. Para entender o fluxo de um pagamento, é preciso visitar cinco lugares.

Veja o app de webhooks por dentro:

```ruby
# App Sinatra separado, com acesso direto ao banco do monólito
post "/webhooks/psp" do
  event = JSON.parse(request.body.read)
  DB[:orders]
    .where(payment_reference: event["charge_id"])
    .update(payment_status: "paid")
  200
end
```

São poucas linhas, e funcionam. Mas o pedido virou "pago" sem passar pelo model `Order`: nenhuma validação rodou, o estoque não foi baixado e o e-mail de confirmação não saiu. E, se alguém renomear a coluna `payment_status` no monólito, todos os testes do monólito continuam passando e os pagamentos param de ser confirmados em produção. O acoplamento existe, só não está escrito em lugar nenhum.

A versão empresarial é típica de empresas que crescem por aquisições: cada empresa comprada traz seus sistemas, e a integração acontece ponto a ponto, conforme a necessidade. Em poucos anos, há três cadastros de clientes, dois motores de cobrança e uma malha de integrações que ninguém consegue desenhar inteira.

### A relação com os posts anteriores

O Stovepipe costuma ser a consequência dos dois antipadrões do [post 3](/2026/12/22/architecture-by-implication-witches-brew/). Sem ninguém decidindo (Architecture by Implication), cada puxadinho é feito do jeito de quem precisou dele. Com todo mundo decidindo (Witches' Brew), cada puxadinho é feito com a tecnologia preferida de quem estava na sala.

### Como sair

A pergunta que os autores usam para esse antipadrão é: **como iterar sobre uma arquitetura?** A ideia central é que a arquitetura não é desenhada uma vez e pronto. Ela precisa ser revisitada a cada mudança relevante.

- **Antes de cada puxadinho, pergunte onde ele se encaixa.** "Receber webhooks" é uma nova responsabilidade do sistema de pagamentos, ou de um novo serviço com fronteira clara? A resposta pode até ser "um app separado", mas como decisão consciente, registrada num ADR.
- **Padronize as conexões.** Se as partes vão conversar, que seja de um jeito conhecido: eventos num broker, APIs com contrato, e não cada uma escrevendo no banco da outra.
- **Em sistemas que já existem, consolide aos poucos.** Escolha o fluxo que mais dói (o pagamento, por exemplo), desenhe como ele deveria ser e migre as peças daquele fluxo. O resto continua funcionando enquanto isso.
- **Em sistemas novos, teste a arquitetura contra mudanças.** Uma ideia que os autores trazem é a *residuality theory*, do Barry O'Reilly: em vez de tentar prever todos os requisitos, você submete um desenho inicial a uma série de "estressores" (o volume dobra, um fornecedor sai do ar, uma regulação muda) e vê o que precisa mudar para ele sobreviver. O que sobra depois desse exercício é uma arquitetura mais preparada para crescer sem puxadinhos.

No app de webhooks, padronizar a conexão significa trocar o acesso ao banco por um contrato. O app continua separado, mas só recebe, valida e repassa. Quem decide o que acontece com o pedido é o monólito:

```ruby
# O app de webhooks verifica a assinatura e repassa
post "/webhooks/psp" do
  payload = request.body.read
  halt 401 unless valid_signature?(payload, request.env["HTTP_X_ACME_SIGNATURE"])

  event = JSON.parse(payload)
  OrdersApi.confirm_payment(reference: event["charge_id"], event_id: event["id"])
  200
end

# No monólito: a regra fica em quem é dono do pedido
class Internal::PaymentConfirmationsController < Internal::BaseController
  def create
    order = Order.find_by!(payment_reference: params[:reference])
    order.confirm_payment!(event_id: params[:event_id])
    head :ok
  end
end
```

O `event_id` permite ignorar repetições, já que é comum o PSP reenviar o mesmo webhook. O preço da mudança é a dependência em tempo de execução: se o monólito estiver fora do ar, a confirmação falha e você depende do reenvio do PSP. Se isso não for aceitável, coloque uma fila entre os dois.

## Vendor King

### O que é

Vendor King (o "rei fornecedor") acontece quando a arquitetura é construída **ao redor de um produto comprado**: um ERP, uma plataforma de e-commerce, um gateway de pagamento, um CRM. O produto deixa de ser uma peça do sistema e passa a ser o centro dele. A partir daí, quem manda na sua arquitetura é o fornecedor. O nome vem do *Building Evolutionary Architectures*, do Neal Ford e coautores.

### Por que parece uma boa ideia

Comprar em vez de construir costuma ser uma ótima decisão. O produto já resolve contabilidade, estoque ou cobrança, e o time pode focar no que diferencia o negócio. O problema começa quando "usar o produto" vira "fazer tudo dentro do produto":

- As regras de negócio são escritas como customizações do produto.
- Os outros sistemas falam com o produto pelas tabelas internas dele.
- O modelo de dados do produto vira o modelo de dados da empresa.

### Os sintomas

- Você não consegue atualizar o produto, porque as customizações quebram a cada versão nova.
- O cronograma de entregas depende do cronograma do fornecedor.
- Trocar de fornecedor é tão caro que nem entra na conversa, e o fornecedor sabe disso na hora de renegociar.
- Os nomes e conceitos do produto aparecem espalhados pelo seu código.

### No mundo de pagamentos

Pense num app Rails que integra com um PSP. A versão Vendor King é esta:

```ruby
class Order < ApplicationRecord
  # Conceitos do PSP espalhados pelo domínio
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

O `Order` conhece o cliente do PSP, o identificador do método de pagamento e os status do PSP. Se amanhã a empresa precisar de um segundo PSP, por custo, redundância ou negociação, a mudança atravessa o sistema inteiro.

### Como sair

A regra de ouro é tratar o produto como **um ponto de integração**, não como o centro. O seu domínio fala a própria língua, e uma camada de fronteira traduz para a língua do fornecedor:

```ruby
# O domínio só conhece a própria interface
class Order < ApplicationRecord
  def pay!(gateway: Payments.gateway)
    result = gateway.charge(customer: user, amount_cents: total_cents)
    update!(payment_reference: result.reference, payment_status: result.status)
  end
end

# A tradução para o fornecedor fica isolada num só lugar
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

Essa camada de tradução é o que o Domain-Driven Design chama de *anticorruption layer*: ela impede que os conceitos do fornecedor contaminem o seu domínio. Com ela, a mudança no código para ter um segundo PSP se concentra numa nova classe `Gateway`, em vez de atravessar o sistema.

Mas ela não elimina todo o custo da troca. Os cartões salvos, por exemplo, costumam ser tokens que só valem no PSP que os emitiu, e levá-los para outro exige uma migração negociada entre os dois fornecedores. A camada isola o **código**; os **dados** que ficam com o fornecedor precisam de um plano de saída próprio, de preferência discutido antes de assinar o contrato.

Outras práticas ajudam:

- **Customize o mínimo possível dentro do produto.** Regra de negócio que diferencia a empresa fica no seu código.
- **Nunca integre pelas tabelas internas do produto.** Use as APIs públicas, que são o contrato que o fornecedor se compromete a manter.

## Overcentralization

### O que é

Overcentralization (centralização excessiva) acontece quando muitas partes do sistema passam a depender de **um único ponto central**: um banco compartilhado, uma biblioteca comum com os modelos de domínio, um serviço "core" que todos chamam, um modelo de dados canônico para a empresa inteira. Esse ponto vira um acoplamento global: qualquer mudança nele afeta todo mundo.

No livro mais recente dos autores, o capítulo sobre esse antipadrão gira em torno de uma pergunta: **quando devo usar acoplamento global?** A resposta não é "nunca". É "com muito critério".

### Por que parece uma boa ideia

Centralizar tem argumentos fortes:

- **Reúso:** escrever uma vez e usar em todo lugar.
- **Fonte única da verdade:** um só cadastro de clientes, um só cálculo de tarifa.
- **Consistência:** todo mundo segue as mesmas regras.

E, numa dose pequena, funciona bem.

### Como aparece

O exemplo mais comum em ecossistemas Ruby é a gem compartilhada que começa pequena e vira o centro de tudo:

```ruby
# Gemfile de cada um dos oito serviços
gem "company_core", "~> 3.4"

# company_core: modelos de domínio que todos os serviços usam
module CompanyCore
  class Customer; end
  class Payment; end
  class FeeCalculator; end # regra de negócio compartilhada
end
```

Parece ótimo, até que o time de cobrança precisa mudar o `FeeCalculator`. A mudança exige uma nova versão da gem, que exige atualizar os oito serviços, que exige coordenar oito times. Um ajuste de regra vira um projeto.

O mesmo vale para outros centros:

- **Banco compartilhado:** como vimos no [post 2](/2026/12/15/acid-base-architecture-quantum-eventos-mensagens/), serviços que compartilham um banco formam **um único quantum**. Uma migration quebrada derruba todos.
- **Serviço "core" síncrono:** se todos os serviços chamam o mesmo serviço central a cada requisição, ele vira o gargalo e o ponto único de falha do sistema.

### É questão de dose

Nem todo acoplamento global é ruim. A distinção que ajuda é entre:

- **Preocupações técnicas transversais**, como log, autenticação, métricas e cliente HTTP com retry. Mudam pouco, não carregam regra de negócio e se beneficiam de padronização. Centralizar faz sentido.
- **Regras e modelos de domínio**, como cálculo de tarifa, cadastro de cliente e status de pagamento. Mudam com frequência e de forma diferente para cada área. Centralizar cria o acoplamento que trava a evolução.

### Como sair

- **Tire o domínio do centro.** A regra de tarifa pertence ao serviço de cobrança, que a expõe por API ou eventos. Os outros consomem o resultado, não o código.
- **Aceite alguma duplicação.** Dois serviços com uma classe `Customer` própria, cada um com os campos de que precisa, costuma ser mais barato do que uma classe compartilhada que todos precisam coordenar para mudar.
- **Versione o que continuar central.** Se algo precisa mesmo ser compartilhado, trate como um produto: versionamento semântico, compatibilidade com versões anteriores e um dono claro.

## Os três lado a lado

| | Stovepipe | Vendor King | Overcentralization |
|---|---|---|---|
| **O que é** | Sistema que cresce de puxadinho em puxadinho | Arquitetura construída ao redor de um produto | Muitas partes dependendo de um ponto central |
| **Por que parecia bom** | Cada puxadinho é a solução mais rápida | Comprar é mais barato que construir | Reúso e fonte única da verdade |
| **Sintoma** | Para entender um fluxo, visitar cinco lugares | Não dá para atualizar nem trocar o produto | Qualquer mudança exige coordenar todos os times |
| **Saída** | Iterar sobre a arquitetura a cada mudança relevante | Tratar o produto como ponto de integração | Centralizar só o técnico; descentralizar o domínio |

Os três são antipadrões, e não pitfalls: fizeram sentido quando foram decididos, o problema é a dose e existe caminho de volta.

Repare também que o Vendor King e o Overcentralization são parentes: nos dois, um ponto passa a ter gravidade demais. A diferença é que, no Vendor King, quem controla esse ponto é um fornecedor externo.

## Próximo post

Com isso, fechamos os antipadrões de falta de arquitetura. O próximo post abre a parte de granularidade, com três problemas de tamanho: dividir em serviços sem motivo (**Microservice All the Things**), dividir demais (**Grains of Sand**) e disparar eventos demais (**Swarm of Gnats**).

## Referências

- Mark Richards e Neal Ford, *Fundamentos da Arquitetura de Software*.
- Mark Richards, Neal Ford e Raju Gandhi, *Software Architecture Patterns, Antipatterns, and Pitfalls* (O'Reilly, 2026).
- Neal Ford, Rebecca Parsons, Patrick Kua e Pramod Sadalage, *Building Evolutionary Architectures*, capítulo sobre pitfalls e antipadrões.
- Neal Ford, Mark Richards, Pramod Sadalage e Zhamak Dehghani, *Software Architecture: The Hard Parts*, capítulo sobre padrões de reúso.
- William Brown, Raphael Malveau, Hays McCormick e Thomas Mowbray, *AntiPatterns: Refactoring Software, Architectures, and Projects in Crisis* (Wiley, 1998).
- Barry O'Reilly, *Residues: Time, Change, and Uncertainty in Software Architecture*.
