---
title: "Architecture Sinkhole e Lava Flow: a estrutura que não paga o próprio custo"
slug: architecture-sinkhole-lava-flow
date: 2026-12-29T09:00:00-03:00
description: "Camadas que só repassam chamadas e código antigo que ninguém tem coragem de apagar: dois antipadrões que cobram sem entregar. Com exemplos em Rails."
categories:
  - Arquitetura
tags:
  - serie-arquitetura
  - arquitetura-de-software
  - antipadrões
  - architecture-sinkhole
  - lava-flow
  - arquitetura-em-camadas
  - ruby-on-rails
---

{{< callout type="info" >}}
Este post faz parte da série sobre padrões, antipadrões e pitfalls de arquitetura de software. [Veja todos os posts da série](/tags/serie-arquitetura/).
{{< /callout >}}

No [post anterior](/2026/12/22/architecture-by-implication-witches-brew/) vimos dois antipadrões sobre **quem decide** a arquitetura. Os dois de hoje são sobre o que fica no sistema **depois** das decisões:

- **Architecture Sinkhole:** camadas que existem, mas não fazem nada.
- **Lava Flow:** código que ninguém sabe se ainda faz alguma coisa, e por isso ninguém apaga.

Os dois têm algo em comum: são estrutura que custa (para ler, manter e testar) sem entregar valor de volta.

## Architecture Sinkhole

O Sinkhole já apareceu como exemplo no [primeiro post](/2026/12/11/padrao-antipadrao-e-pitfall/). Agora dá para entender por que ele acontece, e isso começa pela arquitetura em camadas.

### Antes: camadas abertas e fechadas

A arquitetura em camadas é o estilo mais comum que existe. O formato clássico tem quatro camadas: apresentação, negócio, persistência e banco de dados. Cada camada tem um papel, e uma requisição desce de uma para a outra.

O conceito-chave é que cada camada pode ser **fechada** ou **aberta**:

- **Camada fechada:** a requisição é obrigada a passar por ela para chegar à camada de baixo. O controller não pode falar direto com o banco; tem que passar pelo service.
- **Camada aberta:** a requisição pode pular essa camada e ir direto para a próxima.

![Camadas fechadas: controller, service, repository e banco em sequência. Camada de serviço aberta: o controller passa pelo service ou vai direto ao model numa leitura simples](/media/diagramas/camadas-pt.svg)

Camadas fechadas criam o que o Mark Richards chama de **isolamento entre camadas**: uma mudança dentro de uma camada não vaza para as outras, porque ninguém tem permissão de pular a vizinha. Se você troca o banco, só a camada de persistência muda. Esse é o benefício que justifica ter camadas.

### O que é o Sinkhole

O Architecture Sinkhole (literalmente, "ralo" ou "sumidouro") acontece quando uma requisição atravessa todas as camadas sem que nenhuma delas faça nada além de repassar a chamada. Ela desce pelo sistema como água por um ralo.

```ruby
class OrdersController < ApplicationController
  def show
    @order = OrderService.new.find(params[:id])
  end
end

class OrderService
  def find(id)
    OrderRepository.new.find(id) # nenhuma regra: só repassa
  end
end

class OrderRepository
  def find(id)
    Order.find(id)               # nenhuma regra: só repassa
  end
end
```

Três arquivos, três classes e duas indireções para fazer o que `Order.find(params[:id])` já faz.

### Por que parece uma boa ideia

Fechar todas as camadas é a forma mais simples de garantir o isolamento. A regra é fácil de explicar ("controller sempre chama service, service sempre chama repository") e fácil de revisar em PR. Ninguém precisa decidir nada caso a caso.

### É questão de dose: a regra 80/20

Toda arquitetura em camadas tem algumas requisições de puro repasse, e tudo bem. A referência que o Mark Richards usa, no relatório *Software Architecture Patterns*, é uma regra 80/20: se **até 20%** das requisições são sinkholes, é o custo normal de ter camadas. Se a maioria das requisições só atravessa as camadas, você está pagando o preço do isolamento sem receber o benefício, e isso é sinal de que o estilo de arquitetura não combina com o problema.

### O caso Rails

O curioso é que o Rails, por padrão, já é uma arquitetura de camadas **abertas**: o controller fala direto com o model, e o model é ao mesmo tempo regra de negócio e persistência (é o padrão Active Record). O Sinkhole no Rails quase sempre nasce de uma decisão de time: trazer camadas fechadas de outros ecossistemas, com services e repositories obrigatórios para tudo, inclusive para um CRUD.

Não é que services sejam ruins. Eles são ótimos onde há regra de verdade: um checkout que reserva estoque, cobra o cartão e dispara eventos. O problema é a regra "sempre", que obriga a criar service também para o que é só uma leitura.

### Como sair

Há dois caminhos, com trade-offs diferentes:

1. **Abrir camadas seletivamente.** Leituras simples vão direto ao model; fluxos com regra passam pelo service:

```ruby
class OrdersController < ApplicationController
  def show
    @order = Order.find(params[:id]) # leitura simples: pula a camada de serviço
  end

  def create
    result = Checkout.new(current_user, order_params).call # regra de verdade: passa pelo service
    # ...
  end
end
```

O ganho é menos código e menos indireção. O preço é que o controller passa a conhecer o Active Record, ou seja, o isolamento diminui. Por isso, **registre quais camadas são abertas e por quê** num ADR, como vimos no [post anterior](/2026/12/22/architecture-by-implication-witches-brew/). Camada aberta sem documentação vira, com o tempo, "cada um pula a camada que quiser".

2. **Repensar o estilo.** Se quase tudo é sinkhole, talvez o problema não seja a dose, e sim o estilo. Sistemas majoritariamente CRUD não se beneficiam de camadas fechadas. Sistemas com muitos domínios podem ganhar mais organizando o código por domínio (pagamentos, pedidos, estoque) do que por camada técnica. Esse assunto volta na série.

## Lava Flow

### O que é

Lava Flow (fluxo de lava) é código que entrou no sistema numa versão provisória (um protótipo, uma prova de conceito, uma solução "temporária"), foi para produção ainda inacabado e **endureceu**. Como lava que esfria e vira rocha, ele fica lá: ninguém sabe direito o que faz, ninguém lembra por que foi escrito, e ninguém tem coragem de remover.

O nome vem do catálogo *AntiPatterns*, de 1998, que já o descrevia como comum em empresas que levam protótipos rapidamente para produção.

### Por que parece uma boa ideia

- Colocar o protótipo em produção entrega valor rápido.
- "Se está funcionando, não mexe" parece prudente.
- Apagar código parece arriscado; deixar parece seguro.

Cada decisão isolada é razoável. O problema é o acúmulo: com o tempo, outras partes do sistema passam a depender do código provisório, e a lava endurece de vez.

### Como aparece num sistema Rails

Procure por:

- Classes com `Old`, `Legacy`, `V1` ou `Temp` no nome que ainda estão no código anos depois.
- Feature flags ligadas para 100% dos usuários há meses, com os dois caminhos ainda no código.
- Colunas no banco que ninguém lê, mas que ninguém tem certeza de que pode remover.
- Jobs agendados que rodam toda noite sem ninguém saber quem consome o resultado.
- Migrações pela metade: o serviço novo de pagamentos já existe, mas o cálculo antigo continua no monólito "por segurança", e hoje há dois jeitos de calcular a mesma tarifa.

```ruby
class FeeCalculator
  def call(payment)
    if Flipper.enabled?(:new_fee_rules) # ligada para 100% desde março
      NewFeeRules.call(payment)
    else
      # TODO: remover depois da migração (2024)
      LegacyFeeCalculator.new(payment).calculate
    end
  end
end
```

Esse último caso é o mais perigoso em arquitetura. Uma migração que nunca termina deixa duas versões do sistema convivendo, e as duas precisam ser mantidas, testadas e entendidas.

### Por que é um problema

- **Carga cognitiva:** quem chega ao time precisa entender código morto para descobrir que ele está morto.
- **Medo de mudar:** se ninguém sabe o que um trecho faz, qualquer refatoração perto dele vira risco.
- **Custo real:** testes lentos, dependências desatualizadas que só o código antigo usa, vulnerabilidades em gems que ninguém precisa.

### Como sair

O motivo de ninguém apagar a lava é a incerteza. Então a saída começa por trocar incerteza por dados:

1. **Meça o uso em produção.** Instrumente o código suspeito e espere um tempo:

```ruby
class LegacyFeeCalculator
  def calculate
    Rails.logger.warn(event: "legacy_code_hit", name: self.class.name)
    # ...
  end
end
```

O tempo de espera depende do ciclo do negócio: 30 ou 60 dias bastam para um fluxo do dia a dia, mas não para um cálculo que só roda no fechamento trimestral ou anual. Se nenhum log aparecer num ciclo completo, você tem evidência para apagar. Ferramentas como o Coverband, que mede cobertura de código em produção, fazem isso em escala, mostrando quais linhas nunca rodam.

2. **Apague com rede de proteção.** Remova num PR pequeno, com testes passando e monitoramento atento no deploy. Código apagado continua no histórico do Git, então dá para voltar se precisar.

3. **Termine as migrações.** Toda migração precisa de um critério de fim e de uma data para remover o caminho antigo. Coloque isso no ADR da migração.

4. **Previna.** Protótipo que vai para produção precisa de dono e de prazo para ser reescrito ou assumido como definitivo. Feature flag nasce com data de remoção.

## Os dois lado a lado

| | Architecture Sinkhole | Lava Flow |
|---|---|---|
| **O que é** | Camadas que só repassam chamadas | Código provisório que endureceu |
| **Por que parecia bom** | Regra simples que garante isolamento | Entregar rápido, não mexer no que funciona |
| **Sintoma** | Services e repositories que só delegam | `Legacy`, `TODO: remover`, flags eternas |
| **Dose aceitável** | Até ~20% das requisições | Pouco, e sempre com prazo |
| **Saída** | Abrir camadas com critério ou mudar o estilo | Medir uso, apagar, terminar migrações |

Pelos critérios do [primeiro post](/2026/12/11/padrao-antipadrao-e-pitfall/), os dois são antipadrões: fizeram sentido quando foram decididos, o problema é a dose, e existe caminho de volta.

## Próximo post

O próximo post fecha a parte de falta de arquitetura com três antipadrões: **Stovepipe**, **Vendor King** e **Overcentralization**.

## Referências

- Mark Richards e Neal Ford, *Fundamentos da Arquitetura de Software*, capítulo sobre o estilo em camadas.
- Mark Richards, *Software Architecture Patterns* (O'Reilly).
- Mark Richards, Neal Ford e Raju Gandhi, *Software Architecture Patterns, Antipatterns, and Pitfalls* (O'Reilly, 2026).
- William Brown, Raphael Malveau, Hays McCormick e Thomas Mowbray, *AntiPatterns: Refactoring Software, Architectures, and Projects in Crisis* (Wiley, 1998).
- [Coverband](https://github.com/danmayer/coverband), cobertura de código em produção para Ruby.
