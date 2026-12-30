---
title: "Orchestration vs. Choreography: quem conduz um fluxo distribuído"
slug: orchestration-vs-choreography
date: 2027-01-26T09:00:00-03:00
description: "O mesmo estorno escrito com orquestração e com coreografia, em Rails: o caminho feliz, um erro no meio, critérios de escolha e quando misturar os dois."
categories:
  - Arquitetura
tags:
  - serie-arquitetura
  - arquitetura-de-software
  - workflow-distribuído
  - orquestração
  - coreografia
  - microsserviços
  - eventos
  - ruby-on-rails
---

{{< callout type="info" >}}
Este post faz parte da série sobre padrões, antipadrões e pitfalls de arquitetura de software. [Veja todos os posts da série](/tags/serie-arquitetura/).
{{< /callout >}}

O [post anterior](/2027/01/19/frozen-caveman/) fechou a parte de granularidade, sobre o tamanho de cada parte do sistema. Agora começa a parte de **workflow distribuído**: depois que as partes foram separadas por bons motivos, como fazê-las trabalhar juntas numa operação que passa por várias delas?

Há dois estilos básicos de resposta:

- **Orquestração (orchestration):** um componente conhece o fluxo inteiro e manda cada serviço fazer a sua parte.
- **Coreografia (choreography):** ninguém comanda. Cada serviço reage a eventos e publica os seus, e o fluxo é o resultado dessas reações.

Diferente dos posts anteriores, aqui não há vilão. Os dois são padrões legítimos, e o problema aparece quando um deles é escolhido por hábito. Para comparar com justiça, vou escrever a mesma operação nos dois estilos e quebrá-la no mesmo ponto.

## O cenário: um estorno

Continuo na plataforma de pagamentos fictícia do [post sobre granularidade](/2027/01/12/microservice-all-the-things-grains-of-sand-swarm-of-gnats/), embutida em sistemas de gestão (ERPs). Lá, confirmar um pagamento terminou como uma transação só, dentro de um monólito modular. O **estorno** é diferente, porque atravessa serviços que têm motivo para estarem separados:

1. **Pagamentos** marca a cobrança como `refund_pending` e reserva o valor no extrato do lojista.
2. **Bancos**, o serviço de integração bancária, devolve o dinheiro ao pagador. É lento e pode dar timeout.
3. **Notas fiscais** cancela a nota. Pode recusar, por exemplo porque o prazo venceu.
4. **ERP** reabre ou baixa o título, conforme o caso.
5. **Notificações** avisa o pagador.

O passo 1 é local e igual nos dois estilos:

```ruby
class RequestRefund
  class NotRefundable < StandardError; end

  def call(charge)
    charge.with_lock do # abre uma transação e trava a cobrança
      next charge.refunds.last if charge.refund_pending? # o lojista clicou duas vezes
      raise NotRefundable unless charge.paid?

      refund = Refund.create!(charge: charge, amount_cents: charge.amount_cents, status: "pending")
      charge.update!(status: "refund_pending")
      Ledger.hold( # levanta erro se não houver saldo
        merchant_id: charge.merchant_id,
        refund_id: refund.id,
        amount_cents: refund.amount_cents
      )
      OutboxEvent.create!(
        name: "refund.requested",
        payload: { refund_id: refund.id, charge_id: charge.id, amount_cents: refund.amount_cents }
      )
      refund
    end
  end
end
```

Para simplificar, o estorno é sempre total. O evento sai pelo [outbox](/2026/12/15/acid-base-architecture-quantum-eventos-mensagens/), então não existe reserva sem estorno iniciado. A diferença entre os estilos está em **quem reage a `refund.requested`, e o quanto ele sabe sobre o resto**.

![O mesmo estorno nos dois estilos. Na orquestração, Pagamentos envia quatro comandos numerados: devolver o dinheiro a Bancos, cancelar a nota a Notas fiscais, reabrir o título ao ERP e avisar o pagador a Notificações. Na coreografia, Pagamentos publica refund.requested, Bancos reage e publica bank_refund.completed, Pagamentos reage e publica payment.refunded num tópico ouvido por Notas fiscais, ERP e Notificações](/media/diagramas/orquestracao-coreografia-pt.svg)

## Orquestração

Na orquestração, o próprio serviço de pagamentos escuta `refund.requested` e enfileira um job, que é o orquestrador:

```ruby
class RefundOrchestrationJob < ApplicationJob
  class BankStillProcessing < StandardError; end

  retry_on ClientTimeout, BankStillProcessing, wait: 5.minutes, attempts: 50 do |job, _error|
    # Esgotar as tentativas não prova que falhou: a reserva continua, e alguém investiga
    job.arguments.first.update!(status: "needs_attention")
  end

  def perform(refund)
    return if refund.completed? || refund.rejected?

    key = "refund-#{refund.id}" # cada serviço guarda a chave e devolve o mesmo resultado se ela se repetir

    bank = BankingClient.refund(
      charge_id: refund.charge_id,
      amount_cents: refund.amount_cents,
      idempotency_key: key
    )
    raise BankStillProcessing if bank.processing?
    return RejectRefund.new.call(refund, reason: bank.reason) if bank.refused?

    ConfirmRefund.new.call(refund)

    InvoicesClient.cancel(charge_id: refund.charge_id, idempotency_key: key)
    ErpClient.reopen_receivable(charge_id: refund.charge_id, idempotency_key: key)
    NotificationsClient.refund_completed(charge_id: refund.charge_id, idempotency_key: key)

    refund.update!(status: "completed")
  end
end
```

A grande virtude está à vista: **dá para ler o estorno de cima para baixo**. A ordem, as condições e o que acontece quando o banco recusa estão num arquivo só.

O `ConfirmRefund` faz a parte local, quando o dinheiro já voltou:

```ruby
class ConfirmRefund
  def call(refund)
    refund.with_lock do
      next if refund.confirmed_at? # já foi feito numa tentativa anterior

      Ledger.settle_hold(refund_id: refund.id) # a reserva vira débito definitivo
      refund.charge.update!(status: "refunded")
      refund.update!(status: "confirmed", confirmed_at: Time.current)
    end
  end
end
```

O `RejectRefund` é o espelho dele: libera a reserva, devolve a cobrança para `paid` e marca o estorno como `rejected`, também numa transação.

### O timeout com resultado desconhecido

Se `BankingClient.refund` der timeout, o dinheiro pode ou não ter sido devolvido. O orquestrador não tenta adivinhar: ele levanta o erro, o job roda de novo desde o início e repete a chamada **com a mesma chave**. Se o pedido já tinha sido aceito, o serviço de bancos devolve o resultado existente, em vez de fazer outra devolução. Se o banco lá na ponta não aceita chave de idempotência, cabe ao serviço de bancos consultar a situação antes de reenviar.

Isso vale para todos os passos. Por isso este orquestrador pode recomeçar do zero sem saber onde parou: repetir é seguro. É a solução mais simples que funciona, e tem limite. Com passos demorados ou decisões humanas no meio, ele precisa registrar em que ponto está, assunto do próximo post.

O erro grave seria tratar timeout como recusa e liberar a reserva. O lojista poderia sacar um valor que já voltou para o pagador.

### Orquestrar não é chamar por HTTP síncrono

Usei chamadas diretas porque são fáceis de ler. O orquestrador também pode enviar comandos por fila e receber as respostas depois. O que define o estilo é **quem decide o próximo passo**, e não o protocolo.

Um cuidado: orquestrador também não é o lugar das regras de todo mundo. Ele sabe que a nota precisa ser cancelada. Se ainda está no prazo, quem sabe é Notas fiscais. Quando essa regra sobe para o orquestrador, os serviços viram tabelas com API, e tudo passa a mudar num lugar só.

## Coreografia

Agora sem ninguém no comando. O serviço de bancos escuta `refund.requested` diretamente:

```ruby
# Serviço de bancos
class RefundRequestedConsumer
  class StillProcessing < StandardError; end

  def handle(event)
    refund_id = event.payload.fetch("refund_id")

    result = BankGateway.refund(
      charge_id: event.payload.fetch("charge_id"),
      amount_cents: event.payload.fetch("amount_cents"),
      idempotency_key: "refund-#{refund_id}"
    )
    raise StillProcessing if result.processing? # o broker entrega de novo mais tarde

    OutboxEvent.create!(
      name: result.refused? ? "bank_refund.refused" : "bank_refund.completed",
      payload: { refund_id: refund_id, reason: result.reason }
    )
  end
end
```

Pagamentos escuta a resposta:

```ruby
# Serviço de pagamentos
class BankRefundConsumer
  def handle(event)
    refund = Refund.find(event.payload.fetch("refund_id"))

    case event.name
    when "bank_refund.completed" then ConfirmRefund.new.call(refund)
    when "bank_refund.refused"   then RejectRefund.new.call(refund, reason: event.payload["reason"])
    end
  end
end
```

E o `ConfirmRefund` passa a contar ao mundo o que aconteceu, dentro da mesma transação:

```ruby
# Última linha do with_lock, em ConfirmRefund
OutboxEvent.create!(
  name: "payment.refunded",
  payload: { refund_id: refund.id, charge_id: refund.charge_id, amount_cents: refund.amount_cents }
)
```

Notas fiscais, ERP e notificações escutam `payment.refunded`, cada um por sua conta:

```ruby
# Serviço de integração com o ERP
class PaymentRefundedConsumer
  def handle(event)
    Erp.reopen_receivable(
      charge_id: event.payload.fetch("charge_id"),
      idempotency_key: "refund-#{event.payload.fetch('refund_id')}"
    )
  end
end
```

Repare que a chave usa o `refund_id`, e não o id do evento. Se Bancos cair depois de gravar o evento e antes de confirmar a leitura, vai processar `refund.requested` de novo e publicar um segundo `bank_refund.completed`, com outro id. A chave de negócio reconhece que é o mesmo estorno.

As virtudes aqui são outras:

- **O que não depende de ordem roda ao mesmo tempo.** O pagador é avisado sem esperar a nota fiscal.
- **Uma falha fica isolada.** Se o ERP cair, os eventos dele se acumulam, e os demais seguem.
- **É fácil adicionar um interessado.** Se o antifraude quiser saber de estornos, ele se inscreve em `payment.refunded`, e Pagamentos não muda.

O preço é que **o fluxo não está escrito em lugar nenhum**. Para saber o que acontece num estorno, é preciso procurar quem assina cada evento, serviço por serviço. O Martin Fowler faz esse alerta no artigo [What do you mean by "Event-Driven"?](https://martinfowler.com/articles/201701-event-driven.html): é fácil criar sistemas bem desacoplados e, sem perceber, perder de vista o fluxo maior.

## O mesmo erro nos dois estilos

O caminho feliz favorece qualquer desenho. Vamos ao erro: **o dinheiro já foi devolvido, e a nota fiscal recusa o cancelamento porque o prazo venceu**.

Tentar de novo não resolve, porque a resposta será a mesma. Desfazer a devolução também não é razoável, já que o pagador recebeu o dinheiro. O negócio decidiu assim: o estorno continua, e uma pendência é aberta para o time fiscal resolver por outro caminho.

Na orquestração, a decisão cabe onde o passo acontece:

```ruby
invoice = InvoicesClient.cancel(charge_id: refund.charge_id, idempotency_key: key)
if invoice.refused?
  # índice único em refund_id: repetir o job não abre outra pendência
  FiscalTask.create_or_find_by!(refund_id: refund.id) { |task| task.reason = invoice.reason }
end
```

Um arquivo, um deploy. Quem lê o fluxo vê também a exceção.

Na coreografia, Notas fiscais publica um fato novo, `invoice.cancellation_refused`, e alguém precisa escutá-lo:

```ruby
# Serviço de pagamentos
class InvoiceCancellationRefusedConsumer
  def handle(event)
    FiscalTask.create_or_find_by!(refund_id: event.payload.fetch("refund_id")) do |task|
      task.reason = event.payload.fetch("reason")
    end
  end
end
```

O código é tão curto quanto o outro. A dificuldade está em volta dele:

- **Alguém precisa lembrar de escutar.** Se ninguém assinar o evento, nada quebra e nenhum alerta dispara. A nota só fica errada.
- **Alguém precisa ser o dono.** Coloquei a pendência em Pagamentos, mas poderia ser em Notas fiscais. No código da orquestração, essa conversa acontece naturalmente. Aqui, ela precisa ser provocada.
- **Cada erro novo pode criar uma ligação nova.** Se o aviso ao pagador precisar mudar por causa da nota, Notificações também terá de escutar esse evento e lidar com a ordem de chegada.

E há a falha sem resposta. Se o consumidor do ERP esgotar as tentativas, a mensagem vai para a dead letter queue *dele*. Pagamentos não fica sabendo. A pergunta "quais estornos estão parados há mais de uma hora, e em qual passo?" se responde na orquestração com uma consulta e o log de um job. Na coreografia, ela exige juntar informação de vários serviços. Há formas de resolver isso, e elas são o assunto do próximo post.

## E quando o fluxo muda?

Costuma-se dizer que a coreografia é mais fácil de mudar. Depende da mudança:

**"O antifraude quer saber dos estornos."** A coreografia ganha. Entra um consumidor novo, sem tocar em ninguém. Na orquestração, Pagamentos ganha mais uma chamada, mais um cliente e mais um deploy.

**"Acima de certo valor, só devolva o dinheiro depois de cancelar a nota."** A orquestração ganha: a chamada muda de lugar, atrás de uma condição. Na coreografia, Bancos deixa de reagir sempre a `refund.requested`, Notas fiscais passa a reagir a ele em alguns casos, e os dois precisam concordar sobre o limite. São deploys coordenados, com estornos no meio do caminho.

Ou seja: **a coreografia facilita acrescentar reações; a orquestração facilita mudar a sequência**. Em ambos, a mudança de ordem ainda precisa considerar os estornos que começaram na versão antiga.

## Os trade-offs lado a lado

| | Orquestração | Coreografia |
|---|---|---|
| **Quem conhece o fluxo** | O orquestrador | Ninguém por inteiro |
| **Comunicação típica** | Comandos: "faça isto" | Eventos: "isto aconteceu" |
| **Direção do acoplamento** | O orquestrador conhece os participantes | Quem reage conhece os eventos dos outros |
| **Tratamento de erro** | Centralizado | Espalhado, um evento por exceção |
| **Mudar a ordem** | Um lugar | Vários serviços |
| **Acrescentar um interessado** | Muda o orquestrador | Não muda quem publica |
| **Disponibilidade** | Orquestrador parado, fluxo parado | Cada parte segue sozinha, mas o broker é crítico |
| **Desempenho** | O orquestrador pode virar gargalo | Paralelismo natural |
| **Para operar** | Monitorar o orquestrador | Correlation id, trace e DLQ em todos os serviços |
| **Risco típico** | Concentrar regras dos outros | Fluxo que ninguém consegue explicar |

A linha do acoplamento merece atenção. Coreografia não elimina acoplamento, só muda a direção dele. Se o negócio exige que a nota seja cancelada depois da devolução, essa dependência existe em qualquer desenho. O *Software Architecture: The Hard Parts* chama isso de **acoplamento semântico**: a implementação não consegue reduzi-lo, mas consegue piorá-lo.

## Como decidir

Decida por fluxo, e não para a empresa inteira. "Aqui usamos eventos para tudo" é um hábito. Cinco perguntas ajudam:

1. **Quantos erros exigem uma decisão de negócio?** Este é o critério que mais pesa para mim. Um erro resolvido com nova tentativa não conta. Se vários passos podem ser recusados e cada recusa leva a um caminho, orquestre.
2. **A ordem importa?** Sequência e condições pedem orquestração. Reações independentes pedem coreografia.
3. **Alguém vai perguntar "em que pé está?"** Se o suporte precisa responder isso ao cliente, um dono do fluxo sai mais barato.
4. **O que muda mais: os passos ou os interessados?** Passos, orquestração. Interessados, coreografia.
5. **O volume ou a latência exigem que os passos andem em paralelo, sem um ponto central?** Aí a coreografia ganha força. Mas meça antes: muitos fluxos de negócio nunca chegam perto do limite de um orquestrador.

No estorno, as três primeiras apontam para orquestração, pelo menos até a nota fiscal. Do ERP em diante, a resposta muda.

## Misturar os dois

É por isso que o desenho que eu escolheria é um híbrido: **orquestrar os passos cujo resultado muda o fluxo e publicar um evento para quem só precisa saber**.

```ruby
def perform(refund)
  return if refund.completed? || refund.rejected?

  key = "refund-#{refund.id}"

  bank = BankingClient.refund(
    charge_id: refund.charge_id,
    amount_cents: refund.amount_cents,
    idempotency_key: key
  )
  raise BankStillProcessing if bank.processing?
  return RejectRefund.new.call(refund, reason: bank.reason) if bank.refused?

  ConfirmRefund.new.call(refund) # publica payment.refunded: ERP e notificações reagem

  invoice = InvoicesClient.cancel(charge_id: refund.charge_id, idempotency_key: key)
  if invoice.refused?
    FiscalTask.create_or_find_by!(refund_id: refund.id) { |task| task.reason = invoice.reason }
  end

  refund.update!(status: "completed")
end
```

ERP e notificações saíram do orquestrador. O pagador é avisado assim que o dinheiro volta, mesmo que Notas fiscais esteja fora do ar, e o antifraude pode se inscrever quando quiser. Em troca, `completed` agora significa "dinheiro devolvido e nota resolvida ou encaminhada". Se o ERP falhar, quem precisa perceber é o time do ERP, com alerta na própria DLQ. Escreva essa fronteira no ADR, porque é ela que vai ser esquecida.

Outra mistura comum segue as fronteiras dos domínios: orquestração dentro de um domínio e coreografia entre domínios. A [documentação da Microsoft](https://learn.microsoft.com/en-us/azure/architecture/patterns/choreography) sugere algo parecido, com a ressalva de que depende da complexidade e da preferência do time. É um bom ponto de partida, mas não uma regra: o nosso estorno cruza domínios e, ainda assim, precisa de um dono.

### Cuidado com o comando disfarçado

Um híbrido ruim costuma nascer assim: o time adota eventos, mas continua precisando mandar. Surge então o `invoice.cancellation_needed`, publicado num tópico na esperança de que Notas fiscais faça a sua parte. É o que o Fowler chama de usar evento como um comando passivo-agressivo. O fluxo tem um dono que não se assume, e você fica com o acoplamento da orquestração e a visibilidade da coreografia.

Para detectar, pergunte: **se ninguém reagir a este evento, quem publicou tem um problema?** Se sim, é um comando. Envie-o como comando, para um destinatário certo, e trate a resposta.

## Como sair da escolha errada

**De coreografia para orquestração.** O sinal é precisar de uma reunião para explicar o fluxo, ou de um script para achar operações paradas. Dá para migrar aos poucos:

1. Coloque o mesmo identificador (aqui, `refund_id`) em todos os eventos e meça quantos fluxos não terminam.
2. Crie um componente que só escuta e registra o andamento. Ele ainda não manda em nada, mas já responde "onde parou?".
3. Passe para ele uma decisão por vez, começando pela que mais falha. Troque a assinatura do evento por um comando, só para fluxos novos, e deixe os antigos terminarem no caminho anterior.

Durante a troca, os dois caminhos podem acionar o mesmo passo. A chave de idempotência de negócio é o que impede uma devolução dupla.

**De orquestração para coreografia.** O sinal é o orquestrador mudar toda vez que alguém quer ser avisado. Comece pelo fim do fluxo: publique o evento de negócio e retire, uma a uma, as chamadas cujo resultado ele ignora.

**E antes de adotar uma ferramenta?** Temporal, Camunda e AWS Step Functions cuidam de espera, retentativa e histórico de execução. Valem o investimento quando há vários fluxos longos. Para um estorno com dois passos externos, um job e uma tabela resolvem, com menos uma plataforma para operar.

## Resumindo

Orquestração torna o fluxo explícito e concentra a responsabilidade. Coreografia distribui a responsabilidade e deixa o fluxo implícito. A pergunta mais útil não é "qual desacopla mais?", e sim **"quando este fluxo parar no meio, quem vai perceber e quem vai decidir?"**. Se a resposta precisa ser uma pessoa ou um serviço específico, dê um dono ao fluxo. Se cada um consegue cuidar da própria parte, deixe que reajam.

## Próximo post

Duas pontas ficaram soltas. A primeira é onde guardar o andamento do fluxo e o que fazer com o erro que ninguém está esperando: é o tema do próximo post, **[Explicit vs. Implicit Workflow State + Workflow Event](/2027/02/02/explicit-vs-implicit-workflow-state-workflow-event/)**. A segunda, desfazer passos que já foram confirmados, vem depois, em [Compensating Updates](/2027/02/09/compensating-updates/).

## Referências

- Mark Richards, Neal Ford e Raju Gandhi, *Software Architecture Patterns, Antipatterns, and Pitfalls* (O'Reilly, 2026).
- Neal Ford, Mark Richards, Pramod Sadalage e Zhamak Dehghani, *Software Architecture: The Hard Parts* (O'Reilly, 2021), [capítulo 11, sobre workflows distribuídos](https://www.oreilly.com/library/view/software-architecture-the/9781492086888/ch11.html).
- Martin Fowler, [What do you mean by "Event-Driven"?](https://martinfowler.com/articles/201701-event-driven.html), 2017.
- Bernd Rücker, [How to tame event-driven microservices](https://www.infoworld.com/article/2260429/how-to-tame-event-driven-microservices.html), InfoWorld, sobre equilibrar comandos e eventos.
- Microsoft, [Choreography pattern](https://learn.microsoft.com/en-us/azure/architecture/patterns/choreography), Azure Architecture Center.
