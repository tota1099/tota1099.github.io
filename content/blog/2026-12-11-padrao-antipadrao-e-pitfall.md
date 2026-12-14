---
title: "Padrão, antipadrão e pitfall: qual a diferença?"
slug: padrao-antipadrao-e-pitfall
date: 2026-12-11T09:00:00-03:00
description: "Três palavras que todo dev sênior usa e quase ninguém separa direito: padrão, antipadrão e pitfall em arquitetura, com exemplos em Ruby on Rails."
categories:
  - Arquitetura
tags:
  - serie-arquitetura
  - arquitetura-de-software
  - padrões
  - antipadrões
  - pitfalls
  - ruby-on-rails
---

{{< callout type="info" >}}
Este post faz parte da série sobre padrões, antipadrões e pitfalls de arquitetura de software. [Veja todos os posts da série](/tags/serie-arquitetura/).
{{< /callout >}}

Comecei a ler o *Fundamentos da Arquitetura de Software*, do Mark Richards e do Neal Ford, e decidi estudar em público. A série que começa aqui segue o catálogo do livro mais recente dos mesmos autores, *Software Architecture Patterns, Antipatterns, and Pitfalls* (escrito com o Raju Gandhi), que organiza esses conceitos um a um: de ACID vs. BASE até CQRS, Event Sourcing e BFF. Este é o primeiro post.

Antes de falar de qualquer um deles, preciso acertar o vocabulário. No dia a dia, "antipadrão" virou sinônimo de "coisa ruim", e "pitfall" quase ninguém usa. Só que as três palavras dizem coisas bem diferentes: **se a decisão fazia sentido**, **quando o problema aparece** e **se existe volta**.

## Padrão: uma solução com contexto

Um padrão é uma solução já testada para um problema que se repete, **dentro de um contexto**. A ideia vem do arquiteto (de prédios) Christopher Alexander, nos anos 70, e chegou ao software com o livro *Design Patterns*, da "Gangue dos Quatro", em 1994.

Todo padrão tem quatro partes, mesmo quando ninguém as escreve:

1. **Nome:** para conversar sem descrever tudo de novo. Dizer "cache aside" é mais rápido que explicar o fluxo inteiro.
2. **Problema:** o que ele resolve.
3. **Solução:** a forma geral, não um código pronto para copiar.
4. **Consequências:** o que melhora e o que piora.

A quarta parte é a mais importante e a mais esquecida. Um padrão não é uma "boa prática" universal; é uma troca. No livro mais recente dos autores, cada padrão vem com a lista das características que ele melhora e das que ele degrada.

### Exemplo: Cache Aside no Rails

Você provavelmente já usou esse padrão sem chamá-lo pelo nome:

```ruby
def exchange_rate(currency)
  Rails.cache.fetch("exchange_rate/#{currency}", expires_in: 5.minutes) do
    ExchangeRateApi.fetch(currency) # só roda se não estiver no cache
  end
end
```

A aplicação olha primeiro o cache. Se não encontrar, busca na fonte e guarda o resultado para a próxima vez.

- **Melhora:** desempenho e carga na API externa.
- **Piora:** consistência. Por até 5 minutos, você pode usar uma cotação desatualizada.

Para exibir a cotação num dashboard, é uma ótima troca. Para calcular o valor de uma operação de câmbio, talvez não. O padrão é o mesmo; o contexto decide se ele serve. (Ele volta num post futuro da série.)

## Antipadrão: o caminho florido que termina mal

O termo vem do Andrew Koenig, em 1995. A definição dele, que os autores retomam no *Building Evolutionary Architectures*, é: algo que **parece uma boa ideia quando você começa, mas te leva a problemas**. O Martin Fowler tem uma imagem ótima para isso: um caminho de jardim cheio de flores que termina numa masmorra cheia de dragões.

Repare no que essa definição exige. Um antipadrão não é só "uma coisa ruim". Ele tem duas partes:

1. **No começo, parecia uma boa decisão.** Alguém o escolheu por um bom motivo.
2. **Existe uma alternativa melhor conhecida**, ou seja, uma saída.

Por isso, o antipadrão costuma ser percebido só **em retrospectiva**: quando o sistema cresce, quando o time muda ou quando o problema já está em produção.

Duas outras características ajudam a reconhecê-lo:

- **É uma questão de dose.** Um pouco pode ser aceitável; muito vira problema.
- **Tem remediação.** Dá trabalho, mas existe um caminho de volta.

### Exemplo: Architecture Sinkhole (o "ralo")

Imagine um app Rails em que toda requisição é obrigada a passar por controller, service e repository, mesmo quando o service e o repository só repassam a chamada para o model. A requisição "escorre" pelas camadas sem que nenhuma lógica aconteça.

Separar em camadas foi uma boa ideia: isola a regra de negócio e facilita os testes. E algumas requisições de puro repasse são normais; toda arquitetura em camadas tem. O problema é a dose. Quando a maior parte das requisições só atravessa as camadas, você paga o custo delas (mais arquivos, mais indireção, mais tempo para entender o fluxo) sem receber o benefício. E existe saída: deixar as leituras simples irem direto ao model e reservar o service para onde há regra de verdade.

O Sinkhole tem um post só dele mais adiante na série, com código e com a regra que ajuda a medir a dose.

## Pitfall: nunca foi uma boa ideia

Pitfall (algo como "armadilha") é a categoria que o Neal Ford usa para separar o que é antipadrão do que é simplesmente erro. É algo que **nunca foi uma boa ideia, nem desde o início**. Pode até parecer bom à primeira vista, mas logo se revela um caminho ruim.

As diferenças para o antipadrão:

- **Não há contexto que justifique.** Não depende de o cenário mudar depois.
- **O problema aparece cedo**, em vez de surgir anos depois em produção.
- **Muitas vezes é irreversível**, ou tão caro de desfazer que equivale a reescrever.

### Exemplo de quem trabalha com pagamentos

O exemplo que os autores usam cai bem perto do meu trabalho: começar a construir um sistema de liquidação financeira sem pensar na arquitetura. Não existe cenário em que isso seja razoável. Consistência, auditoria, idempotência e disponibilidade são requisitos desde o primeiro dia.

Outro pitfall famoso do catálogo deles é o **Microservice All the Things**: quebrar tudo em microsserviços porque "é o jeito moderno", sem um motivo concreto. Ele volta no sexto post.

E, descendo para o nível do código, o pitfall mais clássico de quem mexe com dinheiro:

```ruby
0.1 + 0.2                             # => 0.30000000000000004
BigDecimal("0.1") + BigDecimal("0.2") # => 0.3e0
```

Guardar valor monetário em `Float` parece funcionar nos primeiros testes, mas nunca foi uma boa ideia: o erro de arredondamento está lá desde o primeiro centavo. A alternativa (centavos em inteiro ou `BigDecimal`) não é uma evolução que só passou a fazer sentido depois; era a resposta certa desde o início. E, quando o problema aparece, já existem dados gravados errados.

## Lado a lado

| | Padrão | Antipadrão | Pitfall |
|---|---|---|---|
| **Fazia sentido na origem?** | Sim, no contexto certo | Sim, parecia boa ideia | Não, nunca fez |
| **Quando o problema aparece** | Quando o contexto muda | Tarde, em retrospectiva | Cedo |
| **É questão de dose?** | Também: aplicado demais, vira antipadrão | Sim: um pouco pode ser aceitável | Não |
| **Tem volta?** | Não precisa: é a escolha certa no contexto | Sim, com esforço | Muitas vezes, não |
| **Exemplo** | Cache Aside | Architecture Sinkhole | Microservice All the Things |

## A mesma decisão, três rótulos

A parte que mais me ajudou a entender: o rótulo não é da tecnologia, é **da decisão dentro de um contexto**.

O exemplo dos autores é o Architecture by Implication: sair codando sem pensar em arquitetura. Um técnico de futebol infantil monta um site simples de inscrições com um gerador de scaffold. Para esse problema, não precisa de arquitetura, e a decisão é razoável. O site funciona tão bem que outros times passam a usá-lo, depois a federação estadual, depois uma associação nacional. Agora há milhares de usuários e requisitos de escala, tempo de resposta e disponibilidade que antes não existiam. O código continua o mesmo; o contexto mudou, e a decisão original virou antipadrão. (O Architecture by Implication também tem post próprio na série.)

No mundo Rails, dá para ver os três rótulos numa mesma decisão:

- Um **monólito Rails** para um produto novo, com um time pequeno: é o padrão. Rápido de evoluir e simples de operar.
- O mesmo monólito anos depois, com dez times mexendo nos mesmos models e nenhuma fronteira entre domínios: virou antipadrão. A saída existe: modularizar e extrair o que precisa ser extraído.
- Começar esse mesmo produto, com dois devs, já com quinze microsserviços: pitfall. Nunca fez sentido.

## Três perguntas para classificar

Quando alguém chamar algo de antipadrão, vale fazer três perguntas:

1. **Fazia sentido quando foi decidido?** Se não, é pitfall.
2. **O problema é a dose ou a existência?** Se um pouco era aceitável e o excesso estragou, é antipadrão.
3. **Existe alternativa conhecida e caminho de volta?** Se sim, é antipadrão, e vale planejar a saída. Se não, provavelmente é pitfall, e a lição fica para o próximo sistema.

Um último detalhe: os autores lembram que até um antipadrão pode ser aceito de forma consciente, quando o benefício compensa o custo. Arquitetura é escolher o conjunto de trocas menos ruim, não o perfeito. A diferença está em escolher sabendo, em vez de descobrir depois.

## Próximo post

O próximo post da série é sobre **ACID vs. BASE, Architecture Quantum e eventos vs. mensagens**, conceitos que vão aparecer em quase todos os padrões daqui para frente.

## Referências

- Mark Richards e Neal Ford, *Fundamentos da Arquitetura de Software*.
- Mark Richards, Neal Ford e Raju Gandhi, *Software Architecture Patterns, Antipatterns, and Pitfalls* (O'Reilly, 2026).
- Thoughtworks Technology Podcast, [Architecture antipatterns and pitfalls](https://www.thoughtworks.com/insights/podcasts/technology-podcasts/architecture-antipatterns-pitfalls).
- Neal Ford, Rebecca Parsons, Patrick Kua e Pramod Sadalage, *Building Evolutionary Architectures*, capítulo sobre pitfalls e antipadrões.
