---
title: "Frozen Caveman: quando um trauma antigo decide a arquitetura"
slug: frozen-caveman
date: 2027-01-19T09:00:00-03:00
description: "O antipadrão de quem projeta contra o último desastre: como o medo decide o tamanho dos serviços e como avaliar o risco com evidência, em Rails."
categories:
  - Arquitetura
tags:
  - serie-arquitetura
  - arquitetura-de-software
  - antipadrões
  - granularidade
  - microsserviços
  - risco
  - adr
  - ruby-on-rails
---

{{< callout type="info" >}}
Este post faz parte da série sobre padrões, antipadrões e pitfalls de arquitetura de software. [Veja todos os posts da série](/tags/serie-arquitetura/).
{{< /callout >}}

O [post anterior](/2027/01/12/microservice-all-the-things-grains-of-sand-swarm-of-gnats/) terminou com uma lista de critérios para dividir ou juntar serviços: transação, volatilidade, escala, tolerância a falhas. Parece que basta aplicar a lista e a resposta sai.

Só que quem aplica a lista é uma pessoa, e pessoas têm memória. Às vezes a decisão já está tomada antes da primeira pergunta:

- "Monólito, nunca mais. Você não viu o que eu vi."
- "Microsserviço, nunca mais. Passamos meses procurando pagamento perdido."

As duas frases podem vir de experiências reais e dolorosas. O problema é o "nunca mais", que transforma um incidente em lei. Esse é o assunto do **Frozen Caveman**, o "homem das cavernas congelado".

## O que é

O termo aparece no *Fundamentos da Arquitetura de Software*, do Mark Richards e do Neal Ford, como um **antipadrão comportamental**: o arquiteto que volta sempre à mesma preocupação irracional de estimação, em qualquer arquitetura. Em geral, é alguém que já se queimou com uma decisão ruim ou com um imprevisto e ficou cauteloso demais naquele ponto.

O exemplo do livro é ótimo. Num sistema com arquitetura centralizada, a cada proposta surgia a mesma pergunta: **"mas e se perdermos a Itália?"**. Anos antes, um problema raro de comunicação tinha impedido a sede do cliente de falar com as lojas de lá. A chance de aquilo se repetir era pequena, mas a pergunta continuava voltando.

Repare que a pergunta, feita uma vez, é boa. O antipadrão está em fazê-la sempre, sem aceitar a resposta.

Um aviso para quem for pesquisar: há sites que usam o mesmo nome para outra coisa, um time que se recusa a adotar tecnologias novas. Aqui uso o sentido do livro. O nosso homem das cavernas pode muito bem adorar tecnologia nova, desde que ela o proteja do desastre antigo.

### Por que é antipadrão, e não pitfall

Nas [definições da série](/2026/12/11/padrao-antipadrao-e-pitfall/), o antipadrão começa como uma boa ideia, e o pitfall nunca foi uma. Aprender com um incidente é uma boa ideia. Aumentar o cuidado depois dele, também. O que estraga é a dose: a lição perde o contexto em que nasceu e passa a valer para tudo.

### O que isso tem a ver com granularidade

O antipadrão é mais amplo do que o tamanho dos serviços: o trauma pode ser com um banco de dados, um fornecedor ou uma linguagem. Colocá-lo ao lado da granularidade é uma leitura minha, por um motivo prático. O tamanho das partes é uma decisão cara, difícil de medir antes e cheia de histórias de guerra, um lugar perfeito para o medo se passar por critério.

## Por que parece bom

- **Soa como experiência.** "Já vi isso dar errado" encerra discussões, sobretudo quando quem fala é a pessoa mais sênior da sala.
- **A assimetria protege quem tem medo.** Se o desastre acontece, a pessoa avisou. Se não acontece, parece que a proteção funcionou. Ninguém recebe a conta do que foi construído à toa.
- **O custo é difuso.** Um serviço a mais não derruba nada no dia do deploy. Ele cobra um pouco por semana, de todo mundo.

E às vezes quem tem o trauma está certo. Por isso a saída não pode ser ignorá-lo. Vamos ver primeiro como o medo vira código.

## O cenário

Continuamos na plataforma fictícia de pagamentos embutida em ERPs. Ela é um monólito modular em Rails, e confirmar um pagamento é uma única transação:

```ruby
class ConfirmPayment
  def call(charge, paid_at:)
    charge.with_lock do
      next if charge.paid?

      fee_cents = Fees.calculate(merchant_id: charge.merchant_id, amount_cents: charge.amount_cents)
      net_cents = charge.amount_cents - fee_cents

      charge.update!(status: "paid", paid_at: paid_at)
      Ledger.credit(merchant_id: charge.merchant_id, charge_id: charge.id, amount_cents: net_cents)
      OutboxEvent.create!(
        name: "payment.confirmed",
        payload: { charge_id: charge.id, net_cents: net_cents }
      )
    end
  end
end
```

Duas pessoas experientes entram no time, cada uma com o seu trauma. As duas são inventadas, assim como os números daqui para frente.

## Trauma 1: "monólito, nunca mais"

A primeira viu um relatório de fim de mês consumir todo o banco de um monólito. Os pagamentos pararam por horas. A lição que ela trouxe foi: "o extrato precisa ser um serviço separado, com banco próprio".

O time aceita. E, para ser justo, implementa direito:

```ruby
class ConfirmPayment
  def call(charge, paid_at:)
    charge.with_lock do
      next if charge.paid?

      fee_cents = Fees.calculate(merchant_id: charge.merchant_id, amount_cents: charge.amount_cents)
      net_cents = charge.amount_cents - fee_cents

      charge.update!(status: "paid", paid_at: paid_at)
      PendingCredit.create!(charge: charge, amount_cents: net_cents) # antes: Ledger.credit
      OutboxEvent.create!(
        name: "payment.confirmed",
        payload: { charge_id: charge.id, net_cents: net_cents }
      )
    end
  end
end

# Uma rotina agenda este job para cada crédito pendente
class SendPendingCreditJob < ApplicationJob
  retry_on LedgerClient::Timeout, wait: 30.seconds, attempts: 10

  def perform(pending_credit_id)
    pending = PendingCredit.find(pending_credit_id)
    return if pending.sent_at?

    LedgerClient.credit( # HTTP, grava no banco do serviço de extrato
      merchant_id: pending.charge.merchant_id,
      charge_id: pending.charge_id,
      amount_cents: pending.amount_cents,
      idempotency_key: "credit-#{pending.id}" # timeout não diz se gravou: repetir precisa ser seguro
    )
    pending.update!(sent_at: Time.current)
  end
end
```

O código está certo: o crédito não se perde nem duplica. É por isso que esse antipadrão é difícil de ver em code review. **O problema não está na implementação, está no motivo.** Olhe o que veio junto:

- existe um intervalo em que a cobrança está paga e o extrato ainda não mostra o dinheiro, e o suporte precisa saber explicar isso;
- um estorno pode chegar ao extrato antes do crédito, e alguém precisa tratar essa ordem;
- quando as dez tentativas acabam, é preciso alerta, conciliação e uma pessoa para olhar;
- há mais um banco, um pipeline e um plantão.

E o relatório? Ele lê o extrato, então foi junto para o serviço novo. A confirmação ficou isolada, o que é um ganho real, mas a consulta pesada agora pode derrubar o extrato inteiro. **A causa original continua lá, em outro endereço.**

### A pergunta que faltou

Qual foi a causa daquele incidente? Não foi "ser um monólito". Foi uma consulta longa, sem limite, disputando recursos com os pagamentos. Para essa causa existe uma resposta bem menor:

```ruby
module Ledger
  class MonthlyStatement
    def self.rows(merchant_id:, period:)
      ActiveRecord::Base.connected_to(role: :reading) do # réplica de leitura
        ActiveRecord::Base.transaction do
          ActiveRecord::Base.connection.execute("SET LOCAL statement_timeout = '30s'") # PostgreSQL
          Entry.where(merchant_id: merchant_id, created_at: period)
               .order(:created_at)
               .pluck(:created_at, :charge_id, :amount_cents)
        end
      end
    end
  end
end
```

O relatório roda em outra máquina e tem prazo para terminar. A transação do pagamento fica intacta.

Também não é de graça: a réplica custa dinheiro, pode estar atrasada em relação ao banco principal e, no PostgreSQL, pode cancelar consultas longas que conflitem com a replicação. Para um extrato mensal, são trocas fáceis de aceitar. O mesmo não vale para decidir se o lojista tem saldo, que deve continuar no banco principal.

## Trauma 2: "serviço, nunca mais"

A segunda pessoa passou meses caçando pagamentos perdidos entre serviços. A lição dela é o espelho da primeira: "tudo no mesmo processo e na mesma transação, assim nada fica pela metade".

Para cobrança, tarifa e extrato, ela tem razão. O medo aparece quando a regra chega a um lugar em que não funciona, o registro da cobrança no banco emissor:

```ruby
class CreateCharge
  def call(merchant, amount_cents:, due_on:)
    Charge.transaction do
      charge = Charge.create!(merchant: merchant, amount_cents: amount_cents, due_on: due_on)

      # "Dentro da transação, para nunca ficar inconsistente"
      result = BankingClient.register(charge_id: charge.id, amount_cents: amount_cents)
      charge.update!(status: "registered", bank_reference: result.reference)
      charge
    end
  end
end
```

A transação do nosso banco de dados não alcança o sistema do banco emissor. Se ele registrar a cobrança e a resposta der timeout, a exceção desfaz tudo **do nosso lado**. Resultado: existe uma cobrança válida lá fora que não existe aqui. O medo da inconsistência criou a pior inconsistência possível, aquela que não deixa rastro.

E há um efeito colateral. Enquanto o banco não responde, a transação fica aberta e segura uma conexão. Num dia lento, as conexões acabam e param até as operações que não dependem de banco nenhum.

O caminho é aceitar que há dois sistemas e tornar o intervalo visível:

```ruby
class CreateCharge
  def call(merchant, amount_cents:, due_on:)
    Charge.transaction do
      charge = Charge.create!(
        merchant: merchant, amount_cents: amount_cents, due_on: due_on, status: "registering"
      )
      BankRegistration.create!(charge: charge) # um job lê esta tabela
      charge
    end
  end
end

class RegisterWithBankJob < ApplicationJob
  retry_on BankingClient::Timeout, wait: 30.seconds, attempts: 10

  def perform(charge_id)
    charge = Charge.find(charge_id)
    return unless charge.status == "registering"

    result = BankingClient.register( # fora de qualquer transação
      charge_id: charge.id,
      amount_cents: charge.amount_cents,
      idempotency_key: "charge-#{charge.id}"
    )

    charge.with_lock do
      next unless charge.status == "registering" # outra execução pode ter terminado antes

      charge.update!(status: "registered", bank_reference: result.reference)
    end
  end
end
```

Se der timeout, a cobrança continua em `registering`, e o job repete com a mesma chave. Isso só é seguro se o banco reconhecer a chave. Se não reconhecer, é preciso consultar pelo nosso identificador antes de reenviar. E, quando as tentativas acabam, alguém precisa ser avisado.

Note que nada disso exigiu um serviço novo. Mas a regra "serviço, nunca mais" também impede a pergunta seguinte: a integração bancária **deveria** ser um serviço? Já voltamos a ela.

## Como avaliar o risco de verdade

Os dois casos têm a mesma falha de raciocínio: foram do incidente direto para a estrutura. Faltaram os passos do meio.

![Fluxo de decisão que começa em "e se acontecer de novo?". Primeiro se busca a causa daquela vez e se pergunta se ela existe neste sistema. Se não, registrar e seguir; se não se sabe, medir ou testar; se sim, avaliar probabilidade e impacto e escolher entre aceitar e monitorar ou fazer a menor mudança que trata a causa. Todos os caminhos terminam num ADR](/media/diagramas/frozen-caveman-pt.svg)

**1. Separe a causa do cenário.** "O monólito caiu" é cenário. "Uma consulta sem limite esgotou o banco" é causa. Cenários assustam; causas podem ser procuradas no sistema atual.

**2. Procure evidência aqui.** Histórico de incidentes, métricas, um teste de carga. Para o relatório, basta rodá-lo em staging com o volume de um fim de mês, junto com confirmações de pagamento, e comparar a latência. Uma tarde de teste vale mais que uma hora de debate.

**3. Estime probabilidade e impacto, separados.** Não precisa ser exato, e "baixa, média, alta" costuma bastar. O importante é que o medo mistura as duas coisas: quanto pior o desastre, mais provável ele parece.

**4. Escolha a menor mudança que trata a causa.** E compare o custo dela com o do risco, incluindo a operação, que se paga todo mês.

Aplicado à plataforma:

| Risco | Probabilidade | Impacto | Evidência | Resposta |
|---|---|---|---|---|
| Relatório derruba os pagamentos | Média | Alto | Teste em staging dobrou a latência da confirmação | Réplica e tempo limite |
| Crédito perdido entre cobrança e extrato | Muito baixa, enquanto for uma transação | Alto | Conciliação sem divergências | Não separar os dois |
| Mudança em banco quebra outra parte | Alta | Médio | 26 dos últimos 40 deploys foram de integração bancária, 3 com rollback | Extrair a integração bancária |
| Perder a região inteira da nuvem | Muito baixa | Muito alto | Nenhum caso no histórico, o que prova pouco | Backup em outra região e restauração testada |

A última linha merece cuidado. **Multiplicar probabilidade por impacto funciona mal para eventos raros e catastróficos**: um número minúsculo vezes um enorme dá qualquer coisa, conforme o palpite. E a ausência de casos no histórico não prova que não vai acontecer. Nessas situações, troco a pergunta: "se acontecer, a empresa sobrevive?". Se a resposta for não, vale pagar por uma proteção mínima, mesmo com probabilidade baixa. Isso não é Frozen Caveman, porque a decisão foi avaliada, tem um custo proporcional e pode ser revista.

### A terceira linha da tabela

Aqui as duas pessoas perdem. A regra "separe tudo" teria tirado o extrato, que precisa ficar. A regra "não separe nada" teria mantido a integração bancária, que tem motivo para sair: ela muda toda semana, quando o resto quase não muda. É o critério da volatilidade do post anterior, agora com números ao lado.

Note que o pico de notificações no dia do vencimento, sozinho, talvez não bastasse. Receber a notificação, gravar numa tabela e processar numa fila já resolve boa parte dele, sem serviço novo. Cada motivo precisa passar pela pergunta "existe uma saída menor?".

E a extração não toca na transação importante. O serviço de bancos traduz e entrega a notificação; `ConfirmPayment` continua inteiro no monólito, e o `next if charge.paid?` cobre as entregas repetidas.

## Registre a decisão, e o que a mudaria

Sem registro, a discussão volta a cada seis meses. O **ADR** (Architecture Decision Record) é um texto curto que guarda uma decisão, com o contexto e as consequências. Para o extrato, ficaria assim:

```markdown
# ADR 14: manter o extrato no monólito

Status: aceito

## Contexto
Há receio de que o relatório mensal pare os pagamentos, como já ocorreu
em outro sistema. A causa lá foi uma consulta sem limite no banco principal.
Aqui, o teste em staging dobrou a latência da confirmação.

## Decisão
Rodar o relatório na réplica, com limite de 30 segundos.
Não extrair o extrato: ele divide a transação com a cobrança.

## Consequências
+ O crédito continua atômico com a confirmação.
- O relatório pode mostrar dados com alguns segundos de atraso.
- Extrato e pagamentos continuam escalando juntos.

## Revisar quando
- a escrita do extrato passar de 40% da carga do banco principal; ou
- um time separado assumir o extrato.
```

A seção "Revisar quando" é um acréscimo meu ao formato mais comum, e é a que descongela o homem das cavernas. Ela troca "e se?" por uma condição que dá para monitorar. Quem tem o receio não precisa mais repeti-lo em toda reunião, porque há um alarme cuidando dele.

O ADR também resolve uma versão pior do problema: a pessoa sai da empresa e a regra fica. Ninguém sabe por que "aqui não se usa fila", mas ninguém ousa mudar. O [texto do Michael Nygard](https://www.cognitect.com/blog/2011/11/15/documenting-architecture-decisions) que popularizou os ADRs descreve essa situação: sem conhecer o motivo, quem chega só pode aceitar às cegas ou mudar às cegas. É parente do [Lava Flow](/2026/12/29/architecture-sinkhole-lava-flow/), só que com regras no lugar de código.

## Como lidar com isso numa conversa

Dizer "isso é Frozen Caveman" para alguém não ajuda. É um rótulo sobre a pessoa, e ela tem um incidente real para mostrar. Funciona melhor investigar junto:

1. **"O que aconteceu, exatamente?"** Muitas vezes a causa aparece na própria história.
2. **"O que teria de ser verdade para acontecer aqui?"** Transforma o medo em hipótese.
3. **"Que resultado faria você mudar de ideia?"** Combine antes do teste. Se nada mudaria, a conversa não é sobre risco técnico.

A terceira vale também para o espelho. Quanto mais experiência, mais cicatrizes, e a nossa sempre parece bom senso. Um sinal de alerta: **se eu recomendo a mesma estrutura para problemas diferentes, talvez esteja respondendo ao meu passado, e não ao problema.**

Cuidado também com o exagero contrário. Descartar um alerta porque "é trauma" é tão preguiçoso quanto obedecer sem perguntar. Se a causa existe aqui, a pessoa acabou de poupar um incidente.

## Lado a lado

| | Frozen Caveman | Experiência bem usada | Ignorar o passado |
|---|---|---|---|
| **O incidente antigo vira** | Lei | Hipótese | Anedota |
| **Frase típica** | "Nunca mais" | "Isso pode acontecer aqui?" | "Com a gente é diferente" |
| **Evidência** | Uma história | Medidas do sistema atual | Nenhuma |
| **Resposta** | Uma estrutura inteira | A menor mudança que trata a causa | Nada |
| **Custo típico** | Complexidade permanente | Algum tempo de investigação | Repetir o incidente |
| **Quando revisa** | Nunca | Quando a condição do ADR ocorre | Depois do desastre |

## Fechando a parte de granularidade

Foram quatro problemas em dois posts. O Microservice All the Things divide por moda, o Grains of Sand divide demais, o Swarm of Gnats exagera nos eventos, e o Frozen Caveman decide pelo medo. Em todos, a resposta chegou antes da pergunta.

O que fica da parte inteira cabe numa frase: **o tamanho de um serviço precisa de um motivo escrito, com evidência deste sistema e uma condição para mudar de ideia.**

## Próximo post

Nossa plataforma agora tem serviços separados por bons motivos, como a integração bancária. Só que um estorno precisa passar por vários deles. Quem coordena? O próximo post abre a parte de workflow distribuído com [**Orchestration vs. Choreography**](/2027/01/26/orchestration-vs-choreography/).

## Referências

- Mark Richards, Neal Ford e Raju Gandhi, *Software Architecture Patterns, Antipatterns, and Pitfalls* (O'Reilly, 2026).
- Mark Richards e Neal Ford, *Fundamentos da Arquitetura de Software*, capítulo sobre pensamento arquitetural.
- Mark Richards, [Lesson 130: The Frozen Caveman AntiPattern](https://www.developertoarchitect.com/lessons/lesson130.html).
- Michael Nygard, [Documenting Architecture Decisions](https://www.cognitect.com/blog/2011/11/15/documenting-architecture-decisions).
- Neal Ford, Mark Richards, Pramod Sadalage e Zhamak Dehghani, *Software Architecture: The Hard Parts* (O'Reilly, 2021), [capítulo 7, sobre granularidade](https://www.thoughtworks.com/content/dam/thoughtworks/documents/books/bk_software_architecture_hard_parts_ch7_en.pdf).
