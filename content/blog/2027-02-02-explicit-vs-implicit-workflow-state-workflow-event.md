---
title: "Explicit vs. Implicit Workflow State e Workflow Event: onde está o meu estorno?"
slug: explicit-vs-implicit-workflow-state-workflow-event
date: 2027-02-02T09:00:00-03:00
description: "Onde guardar o estado de um fluxo distribuído e quem cuida dos erros assíncronos, com exemplos em Rails de um estorno que atravessa cinco serviços."
categories:
  - Arquitetura
tags:
  - serie-arquitetura
  - arquitetura-de-software
  - workflow-distribuído
  - coreografia
  - máquina-de-estados
  - eventos
  - tratamento-de-erros
  - ruby-on-rails
---

{{< callout type="info" >}}
Este post faz parte da série sobre padrões, antipadrões e pitfalls de arquitetura de software. [Veja todos os posts da série](/tags/serie-arquitetura/).
{{< /callout >}}

O [post anterior](/2027/01/26/orchestration-vs-choreography/) tratou de quem coordena um fluxo distribuído: um orquestrador ou os próprios serviços, reagindo a eventos. Hoje entram duas perguntas que aparecem assim que esse fluxo vai para produção:

- **Em que passo ele está?** É a escolha entre estado **explícito** e **implícito**.
- **Quem cuida quando um passo falha?** É o problema que o padrão **Workflow Event** resolve.

## O cenário

Continuamos na plataforma fictícia de pagamentos embutida em ERPs, com o **estorno** na versão em coreografia do post anterior:

| Serviço | Reage a | O que faz | Publica |
|---|---|---|---|
| **Pagamentos** | Pedido do lojista | Marca a cobrança como `refund_pending` e reserva o valor | `refund.requested` |
| **Bancos** | `refund.requested` | Devolve o dinheiro | `bank_refund.completed` ou `bank_refund.refused` |
| **Pagamentos** | `bank_refund.completed` | Confirma o estorno | `payment.refunded` |
| **Notas fiscais** | `payment.refunded` | Cancela a nota | `invoice.settled` |
| **ERP** | `payment.refunded` | Atualiza o título | `receivable.updated` |
| **Notificações** | `payment.refunded` | Avisa o pagador | nada |

Os dois eventos `invoice.settled` e `receivable.updated` são novos, e o motivo aparece daqui a pouco. Sem eles, Pagamentos sabe que o dinheiro voltou e mais nada. Aí o suporte pergunta: "o lojista quer saber do estorno 4812. Já terminou?".

## Estado implícito

O estado é **implícito** quando ninguém o guarda: ele precisa ser deduzido de outros dados. Os fatos existem, espalhados pelos serviços, e quem quiser a resposta monta o quebra-cabeça:

```ruby
class RefundStatus
  def call(refund)
    return refund.status unless refund.confirmed?

    missing = []
    missing << "invoice" unless InvoicesClient.settled?(charge_id: refund.charge_id)         # HTTP
    missing << "erp"     unless ErpClient.receivable_updated?(charge_id: refund.charge_id)   # HTTP
    missing.empty? ? "completed" : "waiting for #{missing.join(', ')}"
  end
end
```

### Quando serve

Não é um erro por definição. O estado implícito não exige tabela, não tem dono e não tem cópia para ficar desatualizada. Ele basta quando o fluxo é curto, os passos são independentes e ninguém pergunta pelo conjunto. O e-mail que reage a `payment.confirmed` é assim: se falhar, o problema é só do e-mail.

### Onde quebra

- **Ausência não explica nada.** `"waiting for invoice"` pode querer dizer que o cancelamento está na fila, que deu erro, que foi recusado ou que o evento nunca chegou. A resposta é a mesma para os quatro casos.
- **A resposta depende de todos.** Com Notas fiscais fora do ar, o suporte não sabe nem o que aconteceu no ERP.
- **Não é uma foto.** As consultas acontecem em momentos diferentes, e o fluxo anda entre uma e outra.
- **Não dá para listar.** "Quais estornos estão parados há mais de um dia?" exige perguntar a vários serviços sobre cada estorno.
- **A regra é copiada.** A tela do suporte, o relatório e o alerta deduzem cada um do seu jeito e, um dia, discordam.

Isso também acontece dentro de um banco só. Uma tabela com `sent_at`, `settled_at` e `failed_at`, em que cada tela combina as colunas do seu jeito, tem estado implícito.

## Estado explícito

O estado é **explícito** quando existe um registro que diz em que passo o fluxo está, com um dono e regras de transição. É uma máquina de estados persistida:

```ruby
class Refund < ApplicationRecord
  class InvalidTransition < StandardError; end

  TRANSITIONS = { "pending" => %w[confirmed rejected], "confirmed" => %w[completed] }.freeze
  STEPS = %w[invoice erp].freeze # rodam em paralelo depois da confirmação

  belongs_to :charge
  has_many :steps, class_name: "RefundStep" # status: waiting, blocked ou done

  def transition_to!(new_status)
    allowed = TRANSITIONS.fetch(status, []).include?(new_status)
    raise InvalidTransition, "#{status} -> #{new_status}" unless allowed

    update!(status: new_status)
  end

  def finish_step!(name)
    with_lock do # sem a trava, dois passos simultâneos poderiam não ver o fim um do outro
      step = steps.find_by!(name: name)
      next if step.status == "done" # evento repetido

      step.update!(status: "done", reason: nil)
      transition_to!("completed") if steps.where.not(status: "done").none?
    end
  end

  def block_step!(name, reason:)
    with_lock do
      step = steps.find_by!(name: name)
      step.update!(status: "blocked", reason: reason) unless step.status == "done"
    end
  end
end
```

O `ConfirmRefund` do post anterior passa a usar a transição e a abrir os passos, na mesma transação em que publica o evento:

```ruby
# Dentro do with_lock, em ConfirmRefund
refund.transition_to!("confirmed")
refund.update!(confirmed_at: Time.current)
Refund::STEPS.each { |name| refund.steps.create!(name: name, status: "waiting") }
OutboxEvent.create!(
  name: "payment.refunded",
  payload: { refund_id: refund.id, charge_id: refund.charge_id, amount_cents: refund.amount_cents }
)
```

Quatro decisões merecem atenção:

- **O status é um fato confirmado**, e não uma intenção. `confirmed` quer dizer que o banco confirmou.
- **Repetido e impossível são casos diferentes.** O evento repetido é ignorado. Já uma confirmação do banco para um estorno `rejected` levanta erro: o dinheiro saiu depois de a reserva ser liberada, e alguém precisa saber.
- **O que é paralelo não cabe num status só.** Com nota e ERP andando juntos, seria preciso um status para cada combinação. Uma linha por passo resolve, e ainda mostra qual deles está bloqueado e por quê.
- **"Concluído" virou uma definição.** Aqui, exige nota e ERP, mas não o aviso ao pagador. Com estado implícito, cada leitor escolheria a sua.

E a pergunta que o post anterior deixou no ar, "quais estornos estão parados há mais de uma hora, e em qual passo?", vira duas consultas:

```ruby
Refund.where(status: "pending").where("created_at < ?", 1.hour.ago).count
RefundStep.where.not(status: "done").where("created_at < ?", 1.hour.ago).group(:name, :status).count
```

Repare que isso encontra até o fluxo em que **nenhum erro aconteceu**, só silêncio. É o caso que um alerta de exceções nunca pega.

### O que custa

O estado explícito é uma **cópia**. Ele diz o que o dono ficou sabendo, e não necessariamente o que aconteceu: a nota pode ter sido cancelada há dois segundos. A verdade sobre ela continua em Notas fiscais, e uma conciliação periódica entre os dois ainda faz falta.

Há também o acoplamento. Quem guarda o estado conhece a lista de passos, e um passo novo exige mudar o dono e decidir o que fazer com os estornos em andamento.

## Onde guardar o estado

Com um **orquestrador**, a resposta é natural: ele já conhece os passos e guarda o estado. Em **coreografia** não há esse lugar óbvio. O *Software Architecture: The Hard Parts* discute três alternativas, segundo [este resumo do capítulo 11](https://danlebrero.com/2022/03/30/software-architecture-the-hard-parts-book-summary/).

### 1. Front controller

O **primeiro serviço chamado** fica dono do estado. O nome confunde: não é o front controller dos frameworks web, aquele que recebe todas as requisições. No nosso caso, é Pagamentos, que já cria o estorno. Falta só ouvir o resultado dos outros:

```ruby
class RefundProgressConsumer
  STEP_FOR = { "invoice.settled" => "invoice", "receivable.updated" => "erp" }.freeze

  def handle(event)
    Refund.find(event.payload.fetch("refund_id")).finish_step!(STEP_FOR.fetch(event.name))
  end
end
```

É para isso que servem os dois eventos novos. Pagamentos **observa** o fluxo, mas não manda ninguém fazer nada. Na versão do resumo, os outros serviços consultam e atualizam o estado no dono; aqui eles só publicam eventos, para não dependerem da API de Pagamentos.

O risco é a deriva. No dia em que `RefundProgressConsumer` ganhar um `if` que decide o próximo passo, ele virou um orquestrador sem que ninguém tenha escolhido isso.

### 2. Stateless

Ninguém guarda o estado, e quem precisa consulta os serviços. É o `RefundStatus` do começo do post: o estado implícito como decisão consciente.

### 3. Stamp coupling

O estado **viaja dentro da mensagem**, e cada serviço carimba a sua parte:

```ruby
# No serviço de Notas fiscais, na mesma transação que grava o cancelamento
workflow = event.payload.fetch("workflow").merge("invoice" => "settled")

OutboxEvent.create!(
  name: "invoice.settled",
  payload: event.payload.merge("workflow" => workflow)
)
```

Quem recebe o evento sabe tudo o que veio antes, sem consultar ninguém. Mas o suporte continua sem resposta, porque **não dá para consultar uma mensagem em trânsito**. No nosso fluxo há outro problema: Notas fiscais e ERP trabalham em paralelo, então cada um carimba uma cópia diferente, e alguém precisa juntá-las. E todos passam a depender de um contrato com campos que não usam, que é o que o nome *stamp coupling* descreve.

### Lado a lado

| | Orquestrador | Front controller | Stateless | Stamp coupling |
|---|---|---|---|---|
| **Onde vive o estado** | No coordenador | No primeiro serviço | Em lugar nenhum | Na mensagem |
| **Tipo** | Explícito | Explícito | Implícito | Explícito, mas só para quem recebe |
| **"Onde está o 4812?"** | Uma consulta | Uma consulta | Várias consultas | Sem resposta direta |
| **Achar os parados** | Fácil | Fácil | Difícil | Difícil |
| **Custo principal** | Um serviço central no caminho | O dono ouve todos os eventos | Cada leitor deduz | Contrato maior e compartilhado |
| **Melhor para** | Muitos erros e desvios | Fluxo simples, com acompanhamento | Fluxo curto que ninguém consulta | Cadeia linear em que o próximo passo precisa do histórico |

## Workflow Event

Saber que o estorno 4812 parou na nota fiscal é metade do trabalho. Falta fazê-lo andar.

### O problema

Numa chamada síncrona, o erro volta para quem chamou. Num fluxo assíncrono, quem publicou o evento já seguiu em frente. Quando Notas fiscais falha, sobram duas saídas comuns:

- **Tentar de novo sem parar.** Resolve instabilidade, mas não resolve dado errado. Se a ordem da fila for respeitada, uma mensagem ruim segura todas as que vêm atrás.
- **Mandar para a dead letter queue (DLQ).** Libera a fila, mas a DLQ é só um depósito. Alguém precisa abrir, entender e reenviar, e esse alguém costuma aparecer depois da reclamação do cliente.

No post anterior, a recusa por prazo vencido ganhou um evento e um consumidor próprios. Para um erro, está ótimo. Para dez tipos de erro em quatro serviços, vale ter um mecanismo único.

### O padrão

O Mark Richards apresenta o [Workflow Event Pattern](https://developertoarchitect.com/lessons/lesson81.html) como uma forma de reparar erros por código em fluxos assíncronos. Funciona assim: o consumidor que falha **delega o erro e segue para a próxima mensagem**. Um **processador de workflow** recebe o erro, tenta corrigir e reenvia o evento. Se não souber corrigir, encaminha para uma pessoa. A [documentação de arquitetura do Azure](https://learn.microsoft.com/en-us/azure/architecture/guide/architecture-styles/event-driven) descreve um mecanismo equivalente, com o nome de *error-handler processor*.

![Pagamentos guarda o estado do estorno e publica payment.refunded para Notas fiscais e ERP, que respondem com invoice.settled e receivable.updated. Quando Notas fiscais falha, publica refund.step_failed para o processador de workflow, que corrige e reenvia ou encaminha para uma pessoa, que decide e reenvia](/media/diagramas/workflow-state-pt.svg)

### O consumidor delega

```ruby
class CancelInvoiceConsumer
  def handle(event)
    # Idempotente por refund_id. Grava o cancelamento e invoice.settled juntos.
    CancelInvoice.call(event.payload)
  rescue CancelInvoice::Error => e
    # Se esta gravação falhar, a exceção sobe e o broker entrega o evento de novo
    OutboxEvent.create!(
      name: "refund.step_failed",
      payload: {
        refund_id: event.payload.fetch("refund_id"),
        step: "invoice",
        consumer: "invoices",
        error_code: e.code,
        attempt: event.attempt,
        original_event: { id: event.id, name: event.name, payload: event.payload }
      }
    )
  end
end
```

O erro leva **o evento original e um código**, e não só uma mensagem de texto. Sem isso, o processador não teria como decidir nem o que reenviar. E o `rescue` pega apenas os erros conhecidos: um `NoMethodError` é bug, e deve seguir para a DLQ com alerta.

### O processador decide

Ele mora em Pagamentos, junto do estado do estorno:

```ruby
class RefundWorkflowProcessor
  MAX_ATTEMPTS = 5

  def handle(event)
    WorkflowFailure.transaction do
      # Índice único em (original_event_id, consumer, attempt)
      failure = WorkflowFailure.record!(event.payload)
      payload = repair(failure)

      if payload && failure.attempt < MAX_ATTEMPTS
        ResubmitEvent.call(failure, payload: payload)
      else
        failure.update!(status: "waiting_for_person")
        Refund.find(failure.refund_id).block_step!(failure.step, reason: failure.error_code)
      end
    end
  rescue ActiveRecord::RecordNotUnique
    # O mesmo erro foi entregue duas vezes, e a primeira entrega já o tratou
  end

  private

  # Devolve o payload a reenviar, ou nil quando a decisão é de uma pessoa
  def repair(failure)
    payload = failure.original_event.fetch("payload")

    case failure.error_code
    when "tax_service_unavailable"
      payload
    when "invoice_not_found" # notas antigas não têm o charge_id, só o número
      number = Charge.find(payload.fetch("charge_id")).invoice_number
      number && payload.merge("invoice_number" => number)
    end
  end
end
```

São três destinos: o erro **temporário** é reenviado como está, o **corrigível** é reenviado com o dado que faltava, e o resto vai para uma pessoa. "Prazo de cancelamento vencido" cai no último grupo, porque reenviar mil vezes não muda o prazo.

O reenvio tem mais detalhes do que parece:

```ruby
class ResubmitEvent
  def self.call(failure, payload:)
    failure.update!(status: "resubmitted")
    OutboxEvent.create!(
      event_id: failure.original_event.fetch("id"), # mantém a identidade do evento
      name: failure.original_event.fetch("name"),
      payload: payload,
      attempt: failure.attempt + 1,
      target: failure.consumer,                     # só para quem falhou
      publish_at: (2**failure.attempt).minutes.from_now
    )
  end
end
```

- **`target`:** publicar de novo no tópico entregaria o evento a todos os inscritos, inclusive aos que já o processaram. O reenvio vai direto para a fila de quem falhou.
- **`event_id`:** mantém o rastro. Em troca, quem descarta eventos repetidos pelo id só pode marcar o id como processado **depois do sucesso**, ou vai descartar o reenvio.
- **`publish_at`:** a espera cresce a cada tentativa, para não martelar um serviço que está tentando voltar.

### A pessoa também faz parte do fluxo

A tela do suporte lista as falhas em `waiting_for_person`, e a ação dela passa pelo mesmo caminho:

```ruby
class ResolveFailureManually
  def call(failure, payload:, user:)
    failure.with_lock do
      next unless failure.status == "waiting_for_person" # dois atendentes, um clique cada

      failure.update!(resolved_by: user.id)
      ResubmitEvent.call(failure, payload: payload)
    end
  end
end
```

Isso é melhor que um `UPDATE` no console: tem autor, histórico e as mesmas validações. Já no prazo vencido não há o que reenviar. A pessoa resolve a nota pelo caminho que a regra fiscal permitir, registra isso em Notas fiscais, e é esse serviço que publica `invoice.settled`. Por isso o evento não se chama `invoice.cancelled`: a nota foi resolvida, de um jeito ou de outro.

### Os cuidados

- **Timeout não é falha, é dúvida.** Se Bancos não teve resposta, o dinheiro pode ter saído. Reenviar só é seguro se o consumidor usar a mesma chave de idempotência ou consultar o banco antes de tentar.
- **A ordem se perde.** O evento reenviado chega depois de outros mais novos. Se a ordem importa para uma mesma cobrança, é preciso segurar os eventos seguintes *daquela cobrança* até o reparo terminar.
- **Reparo frequente esconde bug.** Se `invoice_not_found` é corrigido 300 vezes por dia, o conserto certo é incluir o número em `payment.refunded`. Meça os reparos por código de erro.
- **O processador também falha.** Ele precisa de DLQ e alerta próprios. A idade da falha mais antiga sem solução é uma boa métrica.

### Quando não usar

Se o fluxo é síncrono, devolva o erro a quem chamou. Se o volume é baixo e quase toda falha é instabilidade, as retentativas do Sidekiq e alguém olhando a lista de jobs mortos resolvem. O processador se paga quando há erros **repetitivos, com correção conhecida**, ou quando uma mensagem parada custa caro.

E há erros que nenhum reenvio conserta. Se o fluxo não pode ir adiante, resta desfazer o que já foi feito, que é o assunto do próximo post.

## Como decidir

1. **Alguém pergunta em que passo o fluxo está?** Se suporte, cliente ou auditoria perguntam, o estado deve ser explícito.
2. **Um fluxo parado em silêncio causa prejuízo?** Se sim, também. Só dá para alertar sobre o que se consegue listar.
3. **Quantos desvios existem?** Com poucos, o front controller basta. Se o dono do estado já precisa decidir caminhos, assuma isso e use um orquestrador.
4. **As falhas têm correção conhecida?** Se sim, considere o Workflow Event. Se não, comece com DLQ, alerta e uma pessoa.

No estorno, as respostas levam a estado explícito em Pagamentos e um processador para as falhas. Para o e-mail de pagamento confirmado, nada disso compensa.

### Saindo do implícito aos poucos

1. Garanta que todo evento leve o `refund_id` e que cada passo publique o seu fim. Sem isso, não há o que observar.
2. Crie a tabela e o consumidor que **só observa**. A ordem e as decisões do fluxo não mudam, então o risco é baixo.
3. Preencha os estornos antigos com a dedução do `RefundStatus`, uma última vez. Grave os passos e o status diretamente, **sem passar pelo `ConfirmRefund`**: ele publicaria `payment.refunded` de novo e avisaria clientes sobre estornos do ano passado.
4. Compare os dois por alguns dias, depois aponte telas e alertas para o novo registro.
5. Apague as deduções antigas.

Os dois assuntos se completam: o estado explícito mostra **onde** o fluxo parou, e o Workflow Event garante que **alguém** está cuidando.

## Próximo post

O próximo post fecha a parte de workflow distribuído com **[Compensating Updates](/2027/02/09/compensating-updates/)**: como desfazer passos que já foram confirmados.

## Referências

- Mark Richards, Neal Ford e Raju Gandhi, *Software Architecture Patterns, Antipatterns, and Pitfalls* (O'Reilly, 2026).
- Neal Ford, Mark Richards, Pramod Sadalage e Zhamak Dehghani, *Software Architecture: The Hard Parts* (O'Reilly, 2021), capítulo 11, sobre workflows distribuídos.
- Daniel Lebrero, [resumo de *Software Architecture: The Hard Parts*](https://danlebrero.com/2022/03/30/software-architecture-the-hard-parts-book-summary/).
- Mark Richards, [Lesson 81: Workflow Event Pattern](https://developertoarchitect.com/lessons/lesson81.html).
- Microsoft, [Event-driven architecture style](https://learn.microsoft.com/en-us/azure/architecture/guide/architecture-styles/event-driven), Azure Architecture Center.
