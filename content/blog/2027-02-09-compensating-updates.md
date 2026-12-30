---
title: "Compensating Updates: desfazer o que já foi confirmado"
slug: compensating-updates
date: 2027-02-09T09:00:00-03:00
description: "Compensar não é dar rollback. Por que desfazer um fluxo distribuído é difícil, o que é o pivô e como a ordem dos passos evita compensações, em Rails."
categories:
  - Arquitetura
tags:
  - serie-arquitetura
  - arquitetura-de-software
  - workflow-distribuído
  - compensating-updates
  - saga
  - idempotência
  - microsserviços
  - ruby-on-rails
---

{{< callout type="info" >}}
Este post faz parte da série sobre padrões, antipadrões e pitfalls de arquitetura de software. [Veja todos os posts da série](/tags/serie-arquitetura/).
{{< /callout >}}

Os dois últimos posts trataram de [quem coordena um fluxo distribuído](/2027/01/26/orchestration-vs-choreography/) e de [onde vive o estado dele](/2027/02/02/explicit-vs-implicit-workflow-state-workflow-event/). Falta a pergunta que fecha esta parte da série: quando um passo falha no meio do caminho, o que fazer com os passos que **já foram confirmados**?

A resposta mais conhecida é a **compensating update** (atualização compensatória): uma nova operação que anula o efeito de outra que já terminou. Você também vai encontrar o nome *compensating transaction*. A ideia é simples de explicar e fácil de subestimar, porque ela se parece com um rollback e não é um.

## O cenário

É a mesma plataforma fictícia de pagamentos embutida em ERPs, e o mesmo fluxo de **estorno**:

1. **Pagamentos** marca a cobrança como `refund_pending` e reserva o valor no extrato do lojista.
2. **Bancos** devolve o dinheiro ao pagador. É uma chamada externa, lenta, que pode dar timeout.
3. **Notas fiscais** cancela a nota, e pode recusar, por exemplo por prazo vencido.
4. **ERP** atualiza o título do lojista.
5. **Notificações** avisa o pagador.

Agora suponha que o passo 3 seja recusado. O dinheiro já saiu, e a nota continua válida. No [post sobre orquestração](/2027/01/26/orchestration-vs-choreography/), o negócio aceitou seguir em frente e abrir uma pendência fiscal. Hoje a regra é mais dura: **não pode existir estorno com nota válida**. O código também é uma versão nova, simplificada para focar na compensação.

## A primeira tentativa: um rollback feito à mão

O reflexo de quem vem do `transaction do` é escrever um `rescue` que desfaz tudo:

```ruby
class RefundPayment
  def call(refund)
    Ledger.reserve(refund)
    BankingClient.refund(charge_id: refund.charge_id, amount_cents: refund.amount_cents)
    InvoicesClient.cancel(invoice_id: refund.invoice_id)
    ErpClient.update_receivable(charge_id: refund.charge_id, status: "refunded")
    NotificationsClient.refund_completed(charge_id: refund.charge_id)
  rescue StandardError
    BankingClient.charge_again(charge_id: refund.charge_id) # isso existe?
    Ledger.release(refund)
    raise
  end
end
```

Esse código tem quatro problemas, e nenhum deles se resolve com mais um `rescue`:

- **Não sabe o que aconteceu.** O `rescue` é o mesmo se a falha foi no passo 2 ou no 5.
- **Trata timeout como falha.** Se o banco não respondeu, talvez o dinheiro tenha sido devolvido. Liberar a reserva nesse caso é dar o mesmo dinheiro duas vezes: ao pagador e ao lojista.
- **Vive só na memória.** Se o processo cair depois do passo 2, o `rescue` nunca roda, e ninguém fica sabendo.
- **Supõe que tudo tem volta.** Não dá para puxar de volta o dinheiro de alguém. Seria uma cobrança nova, que depende de o pagador aceitar.

## Por que compensar não é rollback

O rollback acontece **antes** do commit: para as outras transações, com o isolamento normal de um banco relacional, é como se nada tivesse existido. A compensação acontece **depois** do commit, quando o efeito já é real.

Essa distinção é antiga. No artigo [*Sagas*](https://www.cs.cornell.edu/andru/cs711/2002fa/reading/sagas.pdf), de 1987, Hector Garcia-Molina e Kenneth Salem propõem dividir uma transação longa numa sequência de transações menores, cada uma com a sua compensação. Eles já avisam que a compensação desfaz a ação **do ponto de vista semântico**, sem necessariamente devolver o banco ao estado anterior, e que outras transações podem ter visto o resultado parcial.

Na prática, isso traz quatro consequências.

### 1. O efeito já foi visto

Enquanto o valor esteve reservado, o lojista viu um saldo menor. Talvez um saque tenha sido recusado por causa disso. Liberar a reserva corrige o saldo, mas não refaz o saque.

### 2. Não há isolamento

Entre um passo e a compensação dele, o mundo continua andando. Por isso, restaurar o valor antigo está errado:

```ruby
# Errado: apaga tudo o que aconteceu com o saldo nesse meio-tempo
account.update!(balance_cents: balance_before_refund)
```

A compensação precisa aplicar o **efeito contrário** sobre o estado atual. Num extrato, isso é um lançamento novo. Nunca se edita nem se apaga o original:

```ruby
module Ledger
  # Índice único em (refund_id, kind): cada lançamento existe no máximo uma vez
  def self.reserve(refund)
    Account.lock.find_by!(merchant_id: refund.merchant_id) # um débito por vez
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

Aqui a reserva já é o débito: se o estorno der certo, ela fica como está. Se não der, o extrato passa a mostrar a reserva e a liberação. Para o lojista e para a auditoria, essa é a verdade: houve uma tentativa de estorno, e ela não foi concluída. O índice único garante que repetir o `release` não credite duas vezes.

### 3. A compensação também falha

Ela é mais uma chamada de rede, sujeita aos mesmos timeouts e recusas. E falha numa hora ruim, quando algo já deu errado. Ela precisa, portanto, das mesmas proteções do caminho normal: estado gravado, idempotência, retentativa e um destino para quando nada disso resolver.

### 4. Algumas ações não têm volta

Vale olhar o fluxo passo a passo e perguntar "qual é o contrário disto?":

| Passo | Compensação | É equivalente? |
|---|---|---|
| Reservar o valor | Liberar a reserva | Quase: o saldo volta, mas a reserva foi vista |
| Cancelar a nota | Emitir outra nota | Não: é outro documento, com outro número |
| Devolver o dinheiro | Cobrar o pagador de novo | Não: depende de outra pessoa |
| Atualizar o ERP | Atualizar de novo | Quase: alguém pode já ter agido com base no dado |
| Avisar o pagador | Mandar uma correção | Não: a mensagem já foi lida |

Preencher essa tabela com alguém do negócio, antes de escrever código, é o exercício mais útil deste post. A terceira coluna mostra onde a palavra "desfazer" está escondendo um problema.

## O pivô: a ordem dos passos é uma decisão de arquitetura

A tabela sugere uma saída melhor do que caprichar nas compensações: **mudar a ordem, para precisar menos delas**.

A [documentação da Microsoft sobre sagas](https://learn.microsoft.com/en-us/azure/architecture/patterns/saga) dá nome a três tipos de passo:

- **Compensáveis:** podem ser anulados por uma operação contrária. Vêm primeiro.
- **Pivô:** o ponto sem volta. Se der certo, o fluxo vai até o fim.
- **Repetíveis** (*retryable*): vêm depois do pivô, são idempotentes e podem ser tentados de novo até funcionar.

No estorno, o pivô natural é a devolução do dinheiro. O erro do fluxo original é ter, **depois** dele, um passo que pode ser recusado por uma regra de negócio. Basta trocar a ordem: primeiro cancelar a nota, depois devolver o dinheiro.

![Fluxo do estorno reordenado. Antes do pivô: reservar o valor e cancelar a nota. Pivô: devolver o dinheiro. Depois: ajustar o ERP e avisar o pagador. Se a nota for recusada, a reserva é liberada; se o banco recusar, uma nova nota é emitida e depois a reserva é liberada](/media/diagramas/compensacao-pt.svg)

O caso que não tinha solução automática (nota recusada com o dinheiro já devolvido) deixou de existir. No lugar dele há um caso mais barato: se o banco recusar, por exemplo porque a conta do pagador foi encerrada, é preciso emitir outra nota.

A regra geral: **o que pode ser recusado vem antes do ponto sem volta; depois dele, só o que pode ser repetido até funcionar**. Quando dois passos podem ser recusados, como aqui, o pivô deve ser aquele cuja compensação é pior.

Também ajuda perguntar antes. Um `InvoicesClient.cancelable?` no início evita começar estornos condenados. Mas ele só reduz a chance: a resposta pode mudar entre a pergunta e o cancelamento, então a compensação continua necessária.

## O código, agora com compensação

O estorno começa numa transação local. O estado `refund_pending` funciona como uma trava de negócio, técnica chamada de **semantic lock**: enquanto a cobrança estiver nele, ninguém inicia outro estorno.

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
      AdvanceRefundJob.perform_later(refund.id) # fila no mesmo banco: funciona como outbox
      refund
    end
  end
end
```

O comentário sobre a fila importa. Se os jobs vivem no Redis, use uma [tabela outbox](/2026/12/15/acid-base-architecture-quantum-eventos-mensagens/), ou o estorno pode ficar reservado sem ninguém para continuá-lo.

Daí em diante, cada execução do job faz um passo e grava onde parou:

```ruby
class AdvanceRefundJob < ApplicationJob
  # Os clientes levantam UnknownOutcome em timeout, conexão perdida ou erro 5xx
  retry_on UnknownOutcome, wait: 1.minute, attempts: 10 do |job, _error|
    Refund.find(job.arguments.first).update!(needs_review_at: Time.current)
  end

  def perform(refund_id)
    refund = Refund.find(refund_id)

    case refund.status
    when "reserved"         then cancel_invoice(refund)
    when "invoice_canceled" then return_money(refund) # o pivô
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
    refund.update!(needs_review_at: Time.current) # o dinheiro já foi: não há o que compensar
  end

  def advance(refund, from:, to:, **attributes)
    refund.with_lock do
      next unless refund.status == from # outra execução já passou por aqui

      refund.update!(status: to, **attributes)
      yield if block_given?
      AdvanceRefundJob.perform_later(refund.id) unless to == "completed"
    end
  end
end
```

O ponto central é a diferença entre dois erros:

- **`Rejected`** é uma resposta. O outro serviço garante que não fez nada, e só por isso é seguro compensar.
- **`UnknownOutcome`** é a falta de resposta. Pode ter funcionado. O job tenta de novo com a **mesma chave de idempotência** e, se as tentativas acabarem, chama uma pessoa. Ele nunca compensa.

**Compense quando souber que falhou, não quando deixar de saber.** Confundir os dois é um dos bugs mais caros desse tipo de fluxo.

Isso depende de o outro serviço respeitar a chave. Sem ela, a segunda tentativa de cancelar poderia responder "nota já cancelada", e o código leria como recusa algo que funcionou na primeira.

E a compensação em si:

```ruby
class CompensateRefund
  def call(refund)
    invoice_id = refund.invoice_id
    if refund.invoice_canceled_at # só desfaz o que foi feito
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

Três detalhes para reparar:

- **A compensação lê o que aconteceu**, em vez de supor. Se a nota nunca foi cancelada, nada é emitido.
- **A trava sai por último.** A cobrança só volta a `paid` quando a nota nova existe. Se voltasse antes, um segundo estorno poderia começar com a nota errada.
- **Ela pode ser repetida do início.** Se o processo cair depois de emitir a nota, a nova execução usa a mesma chave e recebe a mesma nota.

Aqui um orquestrador decide quando compensar. Em coreografia, cada serviço ouve o evento de falha e desfaz a própria parte. Funciona, mas fica mais difícil responder "todos já compensaram?".

## Antes de compensar, considere as alternativas

Compensar é uma das opções, e com frequência não é a melhor.

**Insistir para frente.** Se a falha é temporária, repetir resolve. É mais simples e não produz efeitos que alguém precise explicar depois. A própria [documentação da Microsoft sobre transações compensatórias](https://learn.microsoft.com/en-us/azure/architecture/patterns/compensating-transaction) diz que o padrão pode não ser adequado quando as operações podem ser repetidas com segurança e a maioria das falhas é transitória.

**Aceitar um estado intermediário.** É a pendência fiscal do post sobre orquestração. O negócio prefere devolver o dinheiro mesmo que a nota não possa ser cancelada. O estorno termina como "concluído, com pendência fiscal", e alguém regulariza a nota por outro caminho. Nesse caso, a nota sai do caminho crítico e vai para depois do pivô. É uma decisão de negócio, não de código, e pode eliminar uma compensação inteira.

**Reservar e confirmar.** Se o outro serviço oferece uma operação provisória, prefira-a. Cancelar uma reserva é mais limpo do que anular um fato consumado. É o que fizemos com o extrato. O custo é ter que tratar reservas esquecidas.

**Voltar para uma transação só.** Se dois serviços vivem compensando um ao outro, talvez a fronteira esteja no lugar errado. É um dos [motivos para juntar](/2027/01/12/microservice-all-the-things-grains-of-sand-swarm-of-gnats/) que vimos na parte de granularidade.

## O custo de operar

Compensação é código que roda pouco e em situações ruins. É a receita para só descobrir um bug quando ele já custa dinheiro. O que incluir no orçamento:

- **Testes de falha em cada passo.** Para cada chamada, teste a recusa, o timeout em que nada aconteceu e o timeout em que a operação funcionou. Teste também a queda do processo entre a chamada e o `advance`.
- **Alertas por idade.** Um estorno em `compensating` ou `invoice_canceled` há muito tempo é um problema, mesmo sem nenhuma exceção no log. Uma rotina periódica deve procurar esses casos.
- **Conciliação.** Compare o extrato com o que o banco informa. É a rede de segurança para o que o fluxo não previu.
- **Validade das chaves.** Muitos provedores guardam chaves de idempotência por tempo limitado. Quem retoma um estorno parado há dias deve consultar a situação no banco antes de repetir a chamada.
- **Fluxos em andamento no deploy.** Mudar a ordem dos passos afeta estornos que começaram na versão antiga. Mantenha o código que entende os estados antigos até eles acabarem.
- **Um dono para `needs_review_at`.** Sem uma pessoa responsável, uma tela e um roteiro, esse campo é só um jeito educado de perder o problema.

Para quem já tem um fluxo sem nada disso, a ordem que eu seguiria é: gravar o estado e usar chaves de idempotência; reordenar os passos em torno do pivô; compensar à mão, com um roteiro escrito; e automatizar só as compensações que acontecem com frequência. O roteiro manual costuma revelar regras que ninguém tinha contado.

## Como decidir

Para cada passo do fluxo, pergunte nesta ordem:

1. **Precisa mesmo ser um passo separado?** Se cabe numa transação local, use a transação.
2. **Pode ser recusado por regra de negócio?** Se não pode, coloque-o depois do pivô e insista até funcionar.
3. **Se pode, existe uma ação contrária que o negócio aceita?** Se existe, coloque-o antes do pivô, com a compensação.
4. **Não existe?** Ele é candidato a pivô. Se houver dois assim, o fluxo não tem solução automática completa: negocie um estado intermediário ou deixe uma pessoa decidir.

## Lado a lado

| | Rollback | Compensating update | Insistir para frente |
|---|---|---|---|
| **Quando age** | Antes do commit | Depois do commit | Depois do commit |
| **Quem faz** | O banco | O seu código | O seu código |
| **Outros viram o efeito?** | Não | Sim | Sim, até concluir |
| **Resultado** | Como se nada tivesse ocorrido | Um novo estado, aceitável para o negócio | O fluxo concluído |
| **Pode falhar?** | O banco garante | Sim, e precisa de plano | Sim, e precisa de limite |
| **Use quando** | Tudo cabe num banco | Houve recusa definitiva antes do pivô | A falha é temporária, ou o pivô já passou |

A saga não devolve o ACID que se perdeu ao separar os serviços. Ela troca uma garantia do banco por um acordo com o negócio sobre o que fazer quando algo dá errado. O melhor desenho costuma ser aquele em que a compensação existe, foi testada e quase nunca roda.

## Fechando a parte de workflow distribuído

Com este post termina a parte de workflow distribuído. As três perguntas se completam: quem coordena o fluxo, onde vive o estado dele e o que fazer quando ele não chega ao fim. Os próximos posts da série aparecem [na página dela](/tags/serie-arquitetura/).

## Referências

- Mark Richards, Neal Ford e Raju Gandhi, *Software Architecture Patterns, Antipatterns, and Pitfalls* (O'Reilly, 2026).
- Neal Ford, Mark Richards, Pramod Sadalage e Zhamak Dehghani, *Software Architecture: The Hard Parts* (O'Reilly, 2021), capítulo 12, "Transactional Sagas".
- Hector Garcia-Molina e Kenneth Salem, [*Sagas*](https://www.cs.cornell.edu/andru/cs711/2002fa/reading/sagas.pdf) (ACM SIGMOD, 1987).
- Microsoft, [Compensating Transaction pattern](https://learn.microsoft.com/en-us/azure/architecture/patterns/compensating-transaction).
- Microsoft, [Saga design pattern](https://learn.microsoft.com/en-us/azure/architecture/patterns/saga).
- Chris Richardson, [Pattern: Saga](https://microservices.io/patterns/data/saga.html).
