# Envio Liquid pela carteira — desenho (P5) rev.12

Desenho para revisão externa antes de código (money path; plano
`~/plans/ibirapay/wallet-liquid-2026-11-20.md`, §ENVIO). Roda 1 = REVISE (3 bloqueadores, 10
maiores); rev.2 = REVISE (2 maiores no
fix do B2; `round-2-design-review-happy-rocket.md`); rev.3 = REVISE (máquina de estados sem
terminais; `round-3-design-review-modular-firefly.md`); rev.4 = REVISE (C1: o laboratório estava
no modo Bitcoin; C2: RECUSADA cortava o rebuild e podia pagar em dobro;
`round-4-design-review-melodic-wolf.md`; **uma segunda ronda 4 correu em paralelo sobre a rev.4**
— qtp = quick-typed-pony, resumo `~/advisor-out/p5-send-design-review-4.md`; **mapeamento dos
rótulos do doc para os números do qtp**: F1=qtp#1 estado do registo, F2=qtp#3 auto-check do
troco, F3=qtp#5 saída 0-conf, F4=qtp#4 código not-found do gate, F7=qtp#7 nits; qtp#2 já vivia
na rev.5 como C2; o qtp#6 é a porta de testes §7.6; a proposta de autor "libertar reservas na
RECUSADA" não era finding e foi SUBSTITUÍDA pelo desenho da ronda 5 — terminais só para a UI,
lookup entre intenções, saída self-send); rev.5 = REVISE (N1: reservas atravessam
intenções e o `lookup` só
via as variantes da intenção actual → caminho de duplo pagamento; N2/N3 + 2 NOTs;
`round-5-design-review-mossy-peacock.md`); rev.6 = REVISE (3 MAJOR na zona N1/F1 onde os dois
autores escreveram: B pode ficar `verificando` para sempre quando o hit é de outra intenção; só a
1ª variante era escrita antes do POST; a promoção directa a `CONFIRMADA` contradiz ≥2 conf e abre
X-pago-duas-vezes; `round-6-diff-check-async-wind.md` — texto completo em
`~/advisor-out/p5-send-design-review-6.md`); rev.7 = REVISE (1 MAJOR: a TERCEIRA resposta do
`/tx` — encontrada com `confirmations < 0` — não estava classificada, e congelava a carteira no
cenário N1; + 4 MINOR/5 NIT de zonas de junção; texto completo em
`~/advisor-out/p5-send-design-review-7.md`); rev.8 = REVISE (0 MAJOR — todas as walks terminam; a
re-verificação pré-envio estava escrita como blocklist, e um 404 de deploy leria "limpo" e reabria
o pagar-em-dobro; + 2 MINOR/4 NIT de junção; texto completo em
`~/advisor-out/p5-send-design-review-8.md`); rev.9 = REVISE (0 MAJOR; a cláusula "até o `/tx`
resolver o dono" não definia o desfecho SEM DONO — um gasto externo duma seed restaurada noutro
lado congelava os envios para sempre; + 3 NIT; texto completo em
`~/advisor-out/p5-send-design-review-9.md`); rev.10 = REVISE (0 MAJOR; a minha frase de libertação
por `conf < 0` estava errada — `conf < 0` descreve a tx, não os inputs, e libertar por outpoint
removia a guarda doutra intenção e reabria o pagar-em-dobro; + 2 NIT; texto completo em
`~/advisor-out/p5-send-design-review-10.md`); rev.11 = REVISE (0 MAJOR; a frase e os NIT aplicados,
faltava só o TESTE da walk R10 — o único que apanha libertação por outpoint depois do lookup; + 2
NIT de contagem de entradas permanentes e ordem do fixture 2ª-intenção; texto completo em
`~/advisor-out/p5-send-design-review-11.md`). Esta rev.12 aplica a ronda 11. Factos marcados
**[medido]** vêm do nosso nó/binário/regtest Elements local; **[a verificar no P6]** é derivado e
tem de ser medido no regtest antes de se contar como verdade.

Verificações próprias de 11-22 que a ronda 2 não conseguia fazer (SSH negado ao revisor), agora **medidas**:
- linha de comando real do processo (via `cat /proc/1/cmdline` dentro do container, como a review
  pediu): **`elementsd -datadir=/data`** — o entrypoint da imagem não acrescenta flags; e o grep ao
  conf inclui agora `discount|relayfee|dustrelay|blockminfee|incremental`: **(nenhum)**. Nota honesta
  (R3-4): esse padrão **não** apanhava `minrelaytxfee`/`blockmintxfee` ("relayfee" ≠ "relaytxfee") —
  essa lacuna é fechada pela prova runtime abaixo, não pelo grep. Defaults Confirmados.
  **[medido no host]**
- prova runtime no nó VIVO pelo caminho admin (`podman exec elementsd elements-cli`, sem tocar no
  whitelist nem reiniciar): `getmempoolinfo` → **`minrelaytxfee = mempoolminfee = 0.00000100`**
  (piso 100 sat/kvB em vigor), `getnetworkinfo` → versão 230304. O que a ronda 3 corrigiu: a prova
  runtime **não** precisa de regtest nem de whitelist novo. **[medido no nó]**
- smoke direto como `walletapi` (⚠ não foi "do /send" — essa rota ainda não existe): hex-lixo →
  **`−26 bad-txns-vin-empty`, não 403** — o whitelist chega ao `sendrawtransaction`. Nuance que a
  ronda 3 afinou: `−22` é para hex que **não descodifica**; a minha hex descodificou (0 inputs) e
  foi recusada como `−26`. Continua a provar o que precisava: **o código não classifica nada**.
  **[medido]**
- Aritmética da ronda 3 sobre a nossa tx medida (re-computada pelo revisor, toda certa **exceto uma
  unidade**, corrigida aqui): base 503 B; `discountweight 1569 = 1340+110+111+8`; rangeproofs
  4 174 B; fee 52 sats = **0,0138 sat/vB nominal** = **0,13 sat/vB = 132 sat/kvB sob desconto** —
  acima do piso de 100 sat/kvB. Cobrar por `vsize` seria 9,6× errado. **[aritmética sobre números
  medidos no nosso nó]**
- **Laboratório regtest local (elementsd 23.3.4 verificado; ⚠ a 1ª tentativa estava na chain
  ERRADA — ver abaixo).** Na chain Elements certa (`-chain=elementregtest`; NOTAS: `-regtest` a
  sozinha = modo **Bitcoin**, sem CT; a coinbase do elementregtest tem subsídio 0, funding com
  `-con_blocksubsidy=<sats>`):
  - **LAB CHECK verde:** qualquer envio da wallet tem **exatamente um output de fee explícito**
    (`scriptPubKey.type:"fee"`, asset = policy) — a ausência de fee implícita é real numa chain
    Elements; a nossa "aceitação com fee implícita" de ontem era artefacto do modo Bitcoin e está
    RETIRADA. Uma tx raw não-cega é recusada (`−25 "Transaction output has nonce, but is not
    blinded"`);
  - `estimatesmartfee` em mempool vazio → `errors:["Insufficient data or no feerate found"]` — o
    caminho `null` do `/fees` confirmado agora na chain Elements;
  - **`discountvsize 257` vs `vsize 2491`** numa wallet-send de 1 input (9,7× — mesma ordem dos
    9,6× medidos na tx real do mainnet);
  - **policy asset do elementregtest = `e4fcd08d270c…f139`** (é o que o plano FFI explícito do §6
    leva); coinbase outputs são EXPLÍCITOS (asset/value sem commitment); `listunspent` expõe
    `amountblinder`/`assetblinder` mesmo para UTXOs explícitos;
  - armadilhas do oráculo: o output de fee detecta-se por **`scriptPubKey.type:"fee"`**, não por um
    campo `fee` no vout; não há `createconfidentialaddress` (há `createblindedaddress`); o
    elementregtest usa endereços confidenciais `el1qqt…` por omissão da wallet.
  - **REGRA DE LABORATÓRIO para o P6 (C1):** o nó de teste só é válido depois de um envio de
    wallet decodar com **exatamente um** output `type:"fee"` **em asset policy e com os campos
    `discount*` presentes** — sem esse check, uma chain errada produz "medições" falsas como as de
    ontem.
  **[medido 11-22 no regtest local]**

Marcas de facto que a rev.1 corrigiu e que ficam aqui, porque são o chão do resto:
- **A fee é um output explícito** (asset = L-BTC, `scriptPubKey` vazio). O Elements não tem fee
  implícita: sem esse output a tx não balanceia e o nó recusa (`bad-txns-in-ne-out`; o nosso nó tem
  os textos "Transaction can only have one fee output"). **[medido: a tx de funding do P4 tem
  exatamente esse output — `type:"fee"`, 52 sats L-BTC, spk vazio]**
- **Range/surjection proofs vivem na *witness* do output**; commitments de valor/asset e o nonce são
  não-witness; **blinders nunca são serializados**. Consequência útil: o txid não depende das proofs.
- **O sighash usa o `amountcommitment` (33 B) do prevout, não o `value_sat`** (no BIP-143 o campo
  `amount` é o valor confidencial) + o `hashIssuance` próprio do Elements. Assinar pelo valor
  explícito dá assinatura inválida. **[a verificar no P6: um dos golden vectors negativos é
  justamente uma tx assinada pelo valor explícito, que o nó tem de recusar]**
- Não há `ConfidentialState`. A API real do `rust-elements` que usamos: `TxOut::new_not_last_confidential`
  / `new_last_confidential` (cegar — **só o último output *cegado* usa `new_last_confidential`**;
  o output de fee **não tem fatores de cegamento** e vai por `TxOut::new_fee`, R3-2), `TxOutSecrets`,
  `SighashCache::segwitv0_sighash` (assinar), `Transaction::verify_tx_amt_proofs` (verificar),
  `TxOut::unblind` (reler com a **chave privada** de blinding) e `RangeProof::rewind` (reler do lado
  do remetente pelo segredo ECDH — R3-7).
- **Não precisamos de `witness_utxo`** (o nó não tem txindex e não é preciso): gastar precisa de
  `(script, amountcommitment, assetcommitment, value, asset, vbf, abf)` — o `/utxos` entrega tudo
  **menos o `script`**, que a app deriva localmente do programa P2WPKH (é o nosso script; nunca se
  pede ao gate). **[lido no código: liquid.rs não devolve `script`]**

## 1. Fluxo

O telemóvel tem a chave de despesa (`m/84'/1776'/0'/0/0`) e a blinder SLIP-77 (`liquidAccount`);
o nó é watchonly e **nunca assina**.

1. `GET /utxos` (existe) → todas as linhas, incl. 0/1-conf; **é a app que filtra `<2 conf`** para a
   seleção (o `pending` existe para mostrar, nunca para gastar).
2. Seleção + política em Dart (§4) → *tx plan*.
3. Construção + cegamento + assinatura **locais** no crate Rust `liquid-send` (§6), com auto-checks
   antes de devolver o hex.
4. Persistir o **registo da intenção** (todas as variantes: hex, txid, outpoints, valor,
   destinatário, fee) — **cada variante é gravada antes do SEU próprio POST**, não só a primeira
   (R6-MAJOR: o rebuild automático de 2× faz um segundo POST; morrer entre esse POST e o registo
   deixava a variante aceite desconhecida no restart, e o `lookup` não a encontraria)
   (§4 "Estado de um envio").
5. `POST /api/liquid/send {address, hex}` → o nó via `sendrawtransaction`.
6. Confirmação = **o nosso txid com ≥2 confirmações**, lido em `GET /api/liquid/tx` (§3.3). O
   `/txs` **não** serve para isto: com label, o `listtransactions` do Elements devolve só entradas
   *recebidas* **[medido: é o texto de ajuda do próprio binário]**, logo um envio nunca lá aparece e
   o nosso troco apareceria como "recebido". O histórico de envios vem dos registos locais; os
   recebidos continuam a vir do `/txs`.

## 2. A transacção — invariantes

- Campos fixos: `version=2`, `nSequence=0xffffffff`, `locktime=0`, só `SIGHASH_ALL`, sem issuance nem
  peg-in. **O Rust recusa qualquer plano fora disto.**
- Inputs P2WPKH nossos; sighash BIP-143 com o `amountcommitment` (acima); testemunho real
  (assinatura DER + pubkey de 33 B), assinado com **low-R** para o tamanho ser previsível.
- Conservação **por asset, incluindo o output de fee**: `Σin = Σout + fee_output`, com exatamente um
  output de fee, explícito, em L-BTC. Assertado no Dart antes de assinar e re-assertado no Rust.
- Cada output confidencial traz **rangeproof** (52 bits, expoente 0 — o default do Elements **[medido
  no binário]**; não parametrizamos: um valor não-default fingerprinta a carteira e não ajuda o
  recebedor) e **surjectionproof** com a procedência do asset dos inputs.
- **Troco: cegado à NOSSA blinding pubkey `B = G·blinder`** (os 33 B dentro do nosso `lq1`), com um
  *nonce efémero* `E` novo por output e a chave do rangeproof por ECDH(`e`, **B**); `vbf`/`abf`
  aleatórios. O caminho de envio só precisa de **`B`** (público); o escalar `blinder` só é usado no
  auto-check local (§6). O script do troco e `B` derivam do seed **no processo** — nunca do gate, de
  um input ou de um texto colado.
- Isto não é cosmético: um output no nosso script cegado a uma chave que não temos é invisível ao
  `listunspent` para sempre e **não o podemos gastar** (gastar precisa de `value`+blinder para provar
  o excedente) — foi o que o P4 mediu. "Não o podemos gastar" ≠ "não é gastável": quem o cegou sabe
  os segredos. Por isso o P8 exige primeiro um DePix que **nós** abrimos (regra M9 no plano, §P4/§P8:
  endereços do vetor público `abandon×11 about` não entram em testes vivos).
- **≥1 output cegado obrigatório**: uma tx que gasta inputs cegados e só tem outputs explícitos é
  recusada — ⚠ a string "has blinded inputs but no blinded outputs" vem do **código de PSBT**, não
  dum refuse do node (R3 nit); a recusa a nível de consenso/relay é **[a medir no regtest P6]**
  (na chain Elements, uma raw não-cegada já foi recusada com `−25 "output has nonce, but is not
  blinded"` — medido 11-22). A ideia de que "txs totalmente explícitas passam com fee implícita"
  era do modo Bitcoin (`-regtest` a mais), **retirada**: na chain Elements toda tx da wallet tem
  output de fee explícito. Regra de código: nunca "dobrar" no fee o último output cegado.
- **Nunca criar pó**: o limiar de "dobrar no fee" é `taxa × (dvsize do output de troco + dvsize do
  futuro input)` — dezenas de sats, nunca uma constante maior. **O troco DePix nunca se dobra** (o
  output de fee só pode ser L-BTC): existe sempre, de qualquer valor ≥1 unidade.
- Endereços `ex1`: **fora do v1** (decisão M6/§8.4 abaixo). Se um dia voltarem, as regras são: valor explícito,
  a invariante do parágrafo acima, e sweep para `ex1` recusado.

## 3. Gate: 3 endpoints novos; o resto já existe

O whitelist do nosso nó **já tem** `sendrawtransaction`, `estimatesmartfee` e `gettransaction`
**[medido: é a linha `rpcwhitelist=walletapi:` no conf]** — o P7 não precisa de mexer no nó.

### 3.1 `POST /api/liquid/send {address, hex}`
Token, allowlist e rate-limit como no caminho de leitura, mas **bucket próprio para o POST**
(padrão `btc_post_hits` do `main.rs`) — um loop de retries não pode esgotar o bucket de leitura.
O `rpc()` do gate **continua a não reencaminhar bodies do nó** (invariante do read path); `/send`
tem **caminho de erro próprio** (o padrão de `main.rs`) que extrai `{code, reason}` e monta o
`{status,…}` do §3.2. `DefaultBodyLimit` ~100 KB é só guarda: 20 inputs ≈ 33 KB de hex, o limite só é tocado perto de
240 inputs. O gate valida a **forma** do hex antes de chamar o nó e **nunca escreve o hex em logs**
(o Cloudflare termina a TLS e vê o body; o token prova a chave de *visualização*, por isso é
anti-abuso, não segurança). O `reason` do nó é reencaminhado com **tamanho limitado** (como já faz
 `main.rs` no caminho BTC). O gate **não valida semântica de dinheiro**: é stateless e não re-deriva
blinders. A recusa do gate **antes** do nó (hex que não descodifica/trunca) tem de chegar à app
como **`definitiva` com reason próprio do gate** (ex. `gate-shape-refusal`), nunca como `unknown`
— se não, a app re-POSTa para sempre a mesma hex malformada (F-nit da ronda 4 paralela).

### 3.2 Mapeamento de respostas (N1/R3-6: classifica o GATE, pelo `reason`, nunca pelo código)
O código numérico do JSON-RPC **não classifica** o desfecho: `−26` cobre desde `bad-txns-vin-empty`
(a minha hex-lixo descodificou como 0 inputs — o `−22` "TX decode failed" é para hex que **não
descodifica**) até "min relay fee not met", `bad-txns-in-ne-out` e script inválido; `−25` cobre
desde maxfeerate a double-spend real. O classificador `btc_already_known`/`btc_bitcoind_refusal`/
`btc_broadcast` **já é Rust, no gate** (main.rs) — a app não re-classifica nada; o `/send` reusa o
padrão mas **difere dele de propósito num ponto: `txn-mempool-conflict` é `lookup`, não recusa**
(aqui um conflito é informação sobre o estado, não um erro do utilizador). O `/send` do P7
devolve **`{status, rpc_code?, reason?, txid?}`** com `status` em quatro valores:
- **`delivered`** — txid em resposta, `txn-already-in-mempool`, `txn-already-known`, "Transaction
  already in block chain" → sucesso com o txid.
- **`lookup`** — `bad-txns-inputs-missingorspent`, `txn-mempool-conflict`,
  `txn-same-nonwitness-data-in-mempool` (mesmo txid sem witness, outra variante da mesma
  intenção — está no binário, medido por `strings`) → a app consulta `/tx`
  para **todos os txids das variantes de TODAS as intenções que reservaram algum dos inputs em
  falta** (N1: as reservas atravessam intenções; procurar só as variantes da intenção actual deixa
  escapar a hex antiga duma `RECUSADA` anterior que volte a valer); **um hit pertence à intenção
  dona daquela variante, nunca à que fez o lookup** (R6-MAJOR): se o hit for de OUTRA intenção,
  essa outra intenção volta a `verificando` (a hex antiga dela validou — a máquina normal trata-a:
  ≥2 conf ⇒ `CONFIRMADA`, 0-conf ⇒ F3) e a intenção actual conta como "sem hit em nenhuma variante
  sua"; só então, com o not-found do gate (§3.3) e leitura `/utxos` ok, vai para **GASTA-FORA**
  (§4) e **não** se reconstrói com outros coins. **Hit = encontrada com `confirmations ≥ 0`;
  `conf < 0` conta como not-found (§3.3, terceira resposta)** — sem isso, a variante própria
  "encontrada, −1" bloqueia o GASTA-FORA e a intenção loopa para sempre (R7-MAJOR). Sem esta
  atribuição, a intenção B do cenário N1
  ficava `verificando` para sempre — todos os seus desfechos falham quando o único hit é alheio.
- **`definitiva`** — **para erros do nó, só com `rpc_code ∈ {−22, −25, −26}** e reason não
  reconhecido acima; a única `definitiva` **sem** `rpc_code` é a recusa de forma do próprio gate
  (§3.1, definida ali uma só vez). Qualquer **outro** código ou erro do nó → `unknown`, nunca
  `definitiva` (R3-6: falhar em aberto é mais barato que fechar mal). **Reconstruir só quando o
  reason é um dos min-fee** ("mempool min fee not met" / "min relay fee not met" — tokens exactos
  a confirmar no regtest, §7.4): dispara a regra de 2× do §4. **Qualquer outra `definitiva` não
  tem reconstrução** — um −26 irreconhecido de um bug de assinatura ou a recusa de forma do gate
  vai para `RECUSADA` pelo guard (R6-minor: sem esta divisão, "pode reconstruir" vira loop ou
  "em verificação" para sempre).
- **`unknown`** (5xx / timeout / unreachable / body malformado, e o 4xx ambíguo do Cloudflare) →
  a app consulta `/tx`; **se não encontrar, re-POSTA a mesma hex** e usa o `status` novo — que pode
  ser outra vez `unknown` (a intenção fica `verificando`; o fecho vem dos guards dos estados
  terminais e do descarte do utilizador, não de um único re-POST). Nunca reconstruir às cegas.
- `/tx` com `confirmations < 0` (tx conflituada) = esta variante perdeu → **não é hit**; conta
  como not-found (§3.3) para todos os desfechos, e para `lookup` como sempre.
- O gate decide "recusado **antes** do nó" pelo **code no body** que ele próprio emite, não pelo
  HTTP status: o Cloudflare emite 4xx próprios, e o read path já traduz `−5` do nó — no `/watch`
  para 400 e no guard de leitura para 404 (`liquid.rs`) — portanto um 4xx visto pela app **não**
  prova que o POST não chegou ao nó.
**[a verificar no P6: medir todos os tokens de reason no regtest antes de fixar a tabela — foi assim
que o P2 apanhou as nossas suposições erradas sobre o Elements]**

### 3.3 `GET /api/liquid/tx?address=&txid=` (novo, sem estado)
`gettransaction`, protegido por token. Devolve **só `{confirmations, blockheight}`** — nunca
valores: a watch wallet é partilhada por todas as lojas, e o `rpc()` do gate nunca reencaminha
bodies do nó. É isto que resolve o UNKNOWN e é o que a UI usa para "confirmado".

**"Toca o address" define-se por script, não pelas `details` do `gettransaction`** (N2): nas
`details`, os `send` trazem o **destino** e o output de fee é ignorado — num sweep sem troco ou
num DePix exato com a fee a comer o L-BTC todo, não há nenhuma entrada com o nosso endereço, e a
versão óbvio recusaria exatamente os envios que deixam o estado pendurado. Regra:
- obter o spk de A pelo `guard()` do read path (já o deriva; `liquid.rs`);
- aceitar se o spk aparece **num `decoded.vout`**, **ou** no **prevout de um `decoded.vin`**, lido
  com `gettransaction(prev, true, true)` — o whitelist só vê o nome do método, portanto este call é
  sempre permitido; mas o "prev é sempre tx da wallet" só vale para envios **nossos**: noutras
  wallets partilhadas, coinbase, peg-ins ou coins abaixo do `RESCAN_FLOOR`, o prevout pode não ser
  da wallet;
- **limite do scan: no máximo ~20 `vin` por tx — o MESMO número do teto de inputs da política
  (§4), um só valor nos dois lados — e `vin` coinbase são
  saltados sem lookup** — o custo do `/tx` fica limitado pela mesma política da seleção;
- **um `−5` nesse lookup de prevout significa "não é daqui, continua" — nunca 502** (R3-5: um 502 aí
  reabria o oráculo de pertença que o N2 fechou);
- responder o **mesmo 404** para `−5` da tx pedida (não é tx da wallet) e para "não toca A" — para
  o `/tx` não ser um oráculo de pertença de tx alheias. Nunca `getrawtransaction` (não há txindex).
- **"não encontrada", para a máquina de estados, define-se uma só vez aqui**: o **código próprio do
  gate** no body (padrão `BTC_NOT_FOUND` de `main.rs`, que já separa `BTC_NOT_FOUND` de
  `BTC_UPSTREAM_404`) **mais uma leitura `/utxos` bem-sucedida no mesmo passo** — nunca um 404 de
  rota/Cloudflare nem um deploy do gate (R6-minor: durante um deploy, o `/tx` responde 404 de
  infra enquanto a variante está no mempool → GASTA-FORA falso → paga em dobro). **TODAS as paths
  que perguntam ao `/tx`** (§3.2 lookup, guard da `RECUSADA`, `GASTA-FORA`, restart, re-check
  pré-envio) usam esta definição, nenhuma re-inventa.
- **O `/tx` tem TRÊS respostas por txid, e só uma é um hit (R7-MAJOR)**: (a) não encontrada
  (= a definição acima); (b) encontrada com `confirmations ≥ 0` = **HIT**; (c) encontrada com
  `confirmations < 0` (tx conflituada minerada) = **NÃO é hit e trata-se exatamente como a (a)**
  — a variante perdeu, não vale, e os desfechos dela são os do not-found. Sem esta terceira
  classe, um "encontrada, −1" não cabe em lado nenhum: o GASTA-FORA exige o not-found, o hit é
  falso, e a intenção loopa `verificando` para sempre, congelando todos os envios seguintes.
  **O termo usado em todo o doc é NEGATIVO = (a) OU (c)** — o par que autoriza terminalização
  (R9-nit: sem o nome, cada sítio reinventava quais das duas aceitava).
- 401 num `/tx` (tokens vivem em memória; restart do gate limpa-os) → **re-`/watch` e retomar a
  resolução do mesmo registo**, não dar o envio por perdido.

### 3.4 `GET /api/liquid/fees?conf=N`
Devolve **200** com `{feerate_sat_per_kvB | null, errors}` — **inteiro em sat/kvB, arredondado por
excesso**, para o Dart nunca fazer aritmética de fee em float. O `estimatesmartfee` responde
`errors:["Insufficient data or no feerate found"]` num mempool quase vazio **[medido 11-22 no
elementregtest local; comum no Liquid]** — e um `502` aqui **bloquearia envios**. ⚠ A **base de
tamanho** que o estimador usa (vsize ou discountvsize) **não é medida** — hoje o clamp ao piso
esconde isso, mas sob congestão uma base errada paga ~10× a menos. **[medir no regtest do P6 e
fixar aqui a conversão]** Política é da app (§4).

## 4. Seleção de moedas e fee (Dart, testável, antes de assinar)

**Base do tamanho e da fee: `discountvsize`, não `vsize`.** No `liquidv1`, `acceptdiscountct` está
ligado por omissão **[medido no binário; o nosso conf não sobrescreve nada de fee]** e o nó responde
`discountvsize`/`discountweight` **[medido no nosso nó: a tx de funding do P4 tem `vsize 3767` mas
`discountvsize 393` — 9,6×]**. Contar pelo tamanho serializado deita fora ~5–10× em fee.
- `fee = ceil(taxa_sat_per_kvB × discountvsize / 1000)`, em inteiros.
- **Dois asserts de tamanho em cada golden vector (N3), não um de igualdade:**
  (a) o `discountweight` calculado no **Rust da tx final** == `decoderawtransaction.discountweight`
  do nó — exato em *weight*, para o arredondamento não esconder 1–3 WU;
  (b) o `dvsize` estimado pela Dart **antes** de assinar satisfaz `dvsize(nó) ≤ est ≤ dvsize(nó) +
  ⌈n_in/2⌉` — com placeholders de 73 B e low-R (≤71 B) a estimação é maior que o final por
  construção, logo igualdade é impossível.
- Teto de sobre-pagamento testado: `fee ≤ taxa × dvsize(nó) + folga`, com a **`taxa` do tecto ser a
  taxa-alvo dessa variante** (para um rebuild de 2× absoluto: `fee_alvo / dvsize` — R6-nit: com a
  taxa clampada do estimate, o 2× absoluto legítimo falhava o próprio tecto), e com **folga =
  limiar de pó
  (≈14 sat ao piso) + slack dos placeholders (⌈n_in/2⌉ × taxa) + 1 sat** — definida, não arbitrária.
- Min relay / dust / block-min no Liquid: **0,1 sat/vB = 100 sat/kvB** **[default medido no binário;
  o nosso nó não sobrepõe nada — ver cabeçalho]**.

**Taxa:** `taxa = clamp(estimate ?? floor, floor = 100 sat/kvB, ceiling ≈ 1000 sat/kvB)` + **teto
absoluto de fee = 2 000 sat** mostrado na folha de confirmação (a forma máxima à ceiling — ~20
inputs, troco, DePix — fica em ~1,6 k sat; o teto só apanha estimativas envenenadas). Se o nó
responder um dos reasons min-fee ("mempool min fee not met" / "min relay fee not met", §3.2 —
tokens exactos a confirmar no regtest) (DEFINITIVA em §3.2), reconstrói com 2× (mesmos inputs) até ao
teto. **O 2× é na taxa com clamp no ceiling; se a taxa estimada JÁ está no ceiling, o 2× passa a
ser no `fee` absoluto (até ao teto de 2 000 sat)** — doubling de uma taxa já clampada produziria a
mesma hex e o loop nunca pararia (F-nit da ronda 4 paralela). Se nem assim a fee muda (já no teto
absoluto), não há reconstrução possível → `RECUSADA`. Nada de `getmempoolinfo` no v1 — e não está
no whitelist do nó, o que fecha o assunto.

**Tamanho (forma fechada, não iteração):** com o desconto ligado, **as proofs não são cobradas** —
o witness de cada output conta 2 B seja qual for o rangeproof (medido: os 4 174 B de prova da nossa
tx não entram nos 393 dvB). Logo `dvsize` é **função dos números** (nº de inputs, outputs,
tamanhos de script), não dos bytes das provas. A única variável é a assinatura DER (71–72 B com
low-R): estimar com placeholder de 73 B e ficar nos ±0,5 dvB por input. Não há "ciclos de
reconstrução de tamanho"; só seleção ↔ fee iteram, e param quando `fee ≥ taxa × dvsize(plano)` com
o dvsize do plano já exato.

**Seleção:**
- **descartar L-BTC com `valor ≤ custo do input`** — só linhas L-BTC: o custo (≈ 69 dvB × taxa,
  pois um input P2WPKH com os 3 campos de witness vazios do Elements são 274 WU = 68,5 dvB) é em
  **sats**, e comparar isso com unidades DePix não faz sentido (N5). Mostrar essas linhas como
  "retidas";
- por asset, do maior para o menor, até cobrir o alvo (+ fee, se L-BTC);
- **todo envio de DePix inclui ≥1 input L-BTC** (a fee);
- teto de ~20 inputs como **política** (folha de confirmação legível, fee limitada) — não pelo body
  do gate, que só apertaria perto de 240 inputs;
- seleção ↔ fee iteradas até ponto fixo;
- "máximo" L-BTC = `Σ elegíveis − fee da forma sem troco`; **"máximo" DePix = `Σ DePix
  elegíveis`** (a fee sai sempre do L-BTC).

**Estado de um envio — máquina com estados terminais (B2/N4/R3-1).** Uma resposta UNKNOWN acontece
por: timeout da app, timeout do próprio gate para o nó, app morta a meio do POST, 5xx do Cloudflare.
Se o nó aceitou, os inputs deixam de aparecer no `/utxos` e o troco tem `<2 conf` — um "tentar de
novo" que reconstrua escolhe **outros** coins e paga uma segunda vez. Regras:
- **um registo por *intenção*, não por tentativa**: guarda **todas as variantes** (hex+txid+inputs+
  valor+destinatário) — **cada variante é gravada antes do SEU próprio POST** e já em
  `verificando` (a 1ª nasce com POST pendente; o rebuild automático de 2× também — R6-MAJOR: só a
  1ª estar escrita deixava a variante V2 aceite e desconhecida no restart, o lookup não a acharia
  e a intenção ia `GASTA-FORA` enquanto V2 pagava). Sobrevive a restart: a resolução retoma onde
  estava. **Não existe
  registo em `rascunho`** — `rascunho` vive só em memória, antes de haver registo (F1=qtp#1: um
  registo gravado como "rascunho" e a app morta depois de o nó aceitar — caso que o
  próprio doc lista — faria o restart tratar o envio como plano novo: escolher outras coins e pagar
  em dobro, ou descartar o registo e perder a prova dum envio entregue);
- **restart com variante nunca reconhecida**: primeiro **consulta `/tx` para cada variante
  gravada**; "reconhecida" = houve `delivered`/`lookup` OU existe hit no `/tx` (R7-minor: sem
  este check, a kill-(b) — nó aceitou V1, app morreu antes da resposta — acordava com V1 a 0-conf
  no mempool e a app ainda PERGUNTAVA se re-POSTava, e o F3 automático contradizia a pergunta).
  Com hit: a máquina normal (≥2 conf / F3), sem pergunta. **`conf < 0` numa variante, ou um input
  que já não está no `/utxos`, ⇒ `lookup` sobre os inputs — nunca pergunta** (R8-nit: com o app
  morto nasceu um bloco que conflituou, e perguntar "reenvio?" sobre moedas provadamente gastas é
  a pergunta errada; erro do `/tx` aqui ⇒ repetir a consulta, não perguntar). Só com not-found do
  gate de TODAS as variantes **e todos os inputs ainda no `/utxos`** (POST pode nunca ter chegado)
  a app **pergunta ao utilizador antes de re-POSTar** — entre a
  gravação e o POST pode ter passado uma tarde e o pagamento ter sido feito por outro meio; o
  guarda anti-duplo-pagamento já torna o descarte seguro, a escolha não é da máquina (R6-nit).
- **estados não-terminais**: `rascunho` (em memória, nada gravado; um plano impossível — fee acima
  do teto, L-BTC insuficiente — morre aqui sem deixar registo, **nunca** vira "envio em
  verificação"), `verificando` (≥1 variante gravada, POST enviado ou pendente, sem desfecho);
- **estados terminais (R3-1/C2 — sem eles o envio pode bloquear para sempre; com eles mal
  definido, pode pagar em dobro):**
  - `CONFIRMADA` — qualquer variante atinge ≥2 conf;
  - `RECUSADA` — entra-se **quando nenhuma reconstrução é possível** (a fee **já está no teto
    absoluto e o 2× não a consegue mover**, ou L-BTC não chega, ou uma `definitiva` **não**-min-fee,
    que não tem reconstrução — §3.2) **ou o utilizador descarta** — NÃO
    é "todas as variantes deram `definitiva`" (isso
    é verdade no instante da primeira recusa, antes do rebuild automático de 2×/superconjunto).
    **Guarda anti-duplo-pagamento (C2): só se entra aqui se TODOS os inputs ainda aparecem no
    `/utxos` (leitura `ok`, não erro) e o `/tx` respondeu o NEGATIVO do §3.3 para todas as
    variantes (not-found do gate OU `confirmations < 0`; não um 404 de
    rota/Cloudflare — F4=qtp#4: `main.rs` já separa `BTC_NOT_FOUND` de `BTC_UPSTREAM_404`, a app não
    terminaliza sobre um 404 de infra)** — uma entrada em falta na tabela de reasons leria como
    recusa um gasto real, e nesse caso vai-se para `lookup`;
  - `GASTA-FORA` — `lookup` sem nenhum hit nas variantes próprias (not-found do gate OU
    `confirmations < 0`, §3.3): os inputs foram gastos noutro lado (ex. o seed restaurado noutra
    wallet); terminal para a UI, que explica em vez de repetir o erro
    para sempre. **A tela diz o
    que o lookup descobriu**: se o hit que gastou os inputs pertence a OUTRA intenção nossa
    (cenário N1), o dono do hit é **persistido no registo de B como `gasto_por: <A>`** (R8-nit:
    sem gravar, um restart perdia a explicação), e a mensagem é "não foi pago: as moedas saíram no
    envio A" — nunca "gasto noutra carteira", que faria o utilizador desconfiar duma seed roubada
    quando fomos nós (R7-minor).
    ⚠ Risco residual registado: se essa outra tx for **expulsa** do mempool depois, os
    inputs voltam a aparecer não-gastos no `/utxos` — a app **mantém o registo da reserva e volta a
    forçar esses inputs em qualquer envio futuro** (N3: não é "re-POST automático sem o utilizador";
    é a mesma máquina de reservas, e a decisão de pagar volta a ser do utilizador);
- **`RECUSADA` e `GASTA-FORA` são terminais só para a UI (N1)** — a máquina continua a ouvir: um hit
  posterior do `/tx` em qualquer variante **devolve a intenção dona dela a `verificando`** (R6-
  MAJOR: nunca directo a `CONFIRMADA` — isso contradiz a régua de ≥2 conf e deixaria um 0-conf
  "confirmado"; a máquina normal trata-la-á: ≥2 conf ⇒ `CONFIRMADA`, 0-conf ⇒ F3). O hit é sempre
  **atribuído à intenção dona da variante** (§3.2), e **antes de aceitar qualquer intenção nova, a
  app re-verifica pelo `/tx` as variantes das intenções terminais** (regra da ronda 5 que a rev.6
  deixou cair — R6-MAJOR: sem ela, A1 cai a 0-conf, o utilizador abre B antes de qualquer poll, B
  é montado com coins frescas e X é pago duas vezes). **Ordem fixa (R8-minor): a re-verificação
  corre DEPOIS da última leitura `/utxos` que o plano usa** — é um par check-then-act; ao contrário,
  um bloco do Liquid entre os dois (1 min) deixava o re-check "limpo" e os inputs fora do `/utxos`
  sem serem forçados, e X era pago em dobro na mesma. **Um input reservado ausente dessa leitura
  bloqueia a nova intenção até o `/tx` resolver o dono dele — e "resolvido" tem DOIS desfechos
  (R9-minor): (1) HIT numa variante nossa ⇒ a intenção dona volta a `verificando` e bloqueia; ou
  (2) NEGATIVO do §3.3 em TODAS as variantes de TODAS as intenções que reservaram esse input ⇒
  **CADA** intenção que reservou esse input vai para `GASTA-FORA` (R10-nit: se A e B foram
  forçados sobre `a`, ambas terminalizam — deixar uma mostrar "recusada" com as moedas gastas é
  a mensagem errada) e **esse input deixa de bloquear**; a allowlist abaixo continua a valer para
  as restantes intenções.** Sem o desfecho (2), uma despesa doutra carteira com a mesma seed congela todos os
  envios para sempre, self-send incluído. A re-verificação cobre só terminais
  que ainda têm reservas e **ABRE por allowlist, não por blocklist (R8-minor): a nova intenção abre
  SE TODAS as variantes dessas intenções responderem o NEGATIVO do §3.3 (ver §3.3: not-found do
  gate OU `conf < 0`); qualquer outra resposta — 5xx, 429, timeout, 404 de rota/deploy, 401 antes do
  re-`/watch` — BLOQUEIA.** Nota honesta de teto (R9-nit): ficam entradas permanentes no
  conjunto de re-verificação — uma por evento de gasto externo, **variante nossa vista ou não**
  (R11-nit: com `conf < 0` a não libertar nada, até a B da walk R10 fica reservada para sempre em
  `c`; raro por evento). **`conf < 0` NÃO é sinal de libertação (R10-minor): `conf < 0` descreve a
  transação, não os inputs — basta UM input duplo-gasto para a conflituarem, os outros podem
  estar vivos; o que ela prova é só que ESSA variante nunca confirma.** A única libertação é a
  regra base, §4 "reservas duram até…": o outpoint aparecer gasto on-chain; se reaparecer no
  `/utxos`, a regra N3 re-força e a entrada fica onde sempre esteve. Assim o `conf < 0` duma
  variante da intenção B (ex. gasta `c` doutra phone com a mesma seed) **não** liberta a reserva
  que a intenção A pôs sobre o mesmo outpoint `a` — liberar por outpoint em vez de por intenção
  tirava A do conjunto de re-verificação, A1 re-surgia e X era pago em dobro (a walk R10). A
  entrada fica, e a tela do `GASTA-FORA` diz
  exatamente: "os fundos saíram por outro gasto nosso ou doutro aparelho com esta seed; o envio
  seguinte pode não conseguir usar algumas moedas — a carteira resolve isso com o tempo". Cada
  entrada extra é um risco de 429 a bloquear envios — aceitamos esse teto, documentado. Estando
  uma intenção de volta a `verificando`, a regra do `verificando` já bloqueia novas intenções,
  self-send incluído.
- **o congelamento por reservas é deliberado**: um conjunto forçado pode tornar impossível qualquer
  plano novo (L-BTC dos forçados não cobre a fee, ou o plano passaria do teto de ~20 inputs). Isso
  é um freeze intencional, não um bug — a saída documentada é um **self-send do próprio conjunto
  forçado** (pagamos a nós mesmos, os outpoints ficam gastos, as reservas libertam-se);
- **reservas duram até os outpoints aparecerem gastos on-chain — `RECUSADA` NÃO liberta reservas**
  (C2: libertá-las deixaria o retry natural do utilizador fugir ao conflito que a regra do
  superconjunto garante; o que liberta é a UI voltar a aceitar pedidos, não a memória do que já
  foi enviado). Só entram forçados no próximo envio de qualquer intenção os inputs reservados
  **ainda visíveis no `/utxos`**; um input reservado que não aparece no `/utxos` e não tem variante
  no `/tx` é exatamente o caminho `GASTA-FORA`. **Input reservado está isento da regra de descarte
  por pó** — a 2× a taxa, um input L-BTC de 7–13 sats passaria a "não elegível" e o rebuild
  deixaria de ser superconjunto dos mesmos inputs;
- enquanto uma intenção está em `verificando`, a UI mostra "envio em verificação" e não se abre
  outra; **uma variante PRÓPRIA que o polling ler com `conf < 0` ⇒ `lookup` sobre os seus inputs**
  (R8-nit: um `delivered` não tem desfecho not-found, e um poller que só trata ≥2-conf e 0-conf
  ignoraria o −1);
- **variante aceite mas não minerada (F3=qtp#5)**: se o `/tx` mostrar **a variante que tem hit com
  `confirmations == 0`** (R7-minor: não "a mais recente" — no cenário N1 a variante viva é a
  antiga A1 a 0-conf e a mais recente é not-found; com "mais recente" o F3 nunca disparava)
  durante > ~5 min de relógio (~5 blocos do Liquid, mas o `/tx` não devolve altura da chain a
  0-conf, por isso conta-se em tempo), a app **re-POSTa a mesma hex** — sempre
  seguro, já-conhecida responde `delivered`. Sem isto, um aceite pelo NOSSO nó que a rede nunca
  minerar fica parado até o wallet re-propagar, o que não é garantido. `confirmations < 0` →
  não-hit, como §3.3. **[a verificar no P6: a cadência de re-propagação do wallet Core-based —
  pode tornar o re-POST redundante, nunca errado]**;
- toda reconstrução de tentativa `definitiva` gasta **superconjunto dos inputs** anteriores
  (conflito por construção: uma hex antiga que tenha escapado não pode confirmar ao lado da nova).

**Histórico (N7):** o `/txs` vai listar o nosso **troco como "recebimento"** com o txid do envio
(o `listtransactions` com label só vê recebimentos) — a app **rende uma linha do `/txs` cujo txid
bate com um registo local de envio como o troco desse envio**, não como entrada nova. O histórico de
envios em si vem dos registos locais; **num reinstale de app esse histórico perde-se** (os fundos
não), dizê-lo.

**UI:** depois de cada envio o troco fica bloqueado ~2 min (até ≥2 conf). Dizê-lo no ecrã, ou parece
dinheiro perdido.

## 5. Validação de endereço no app (antes da folha de confirmação)

**v1: só `lq1` (blech32, HRP `lq`, witness v0, programa de 20 ou 32 bytes).** Cortar `ex1` e base58
legado, cada um com a sua mensagem. Custo conhecido e aceite: não se paga a contas legadas `VJL…`.
Formato do DePix: **resolvido por documentação (§9) — a rail deles só aceita `lq1`** (e os QR de
checkout são `lq1`); o único `ex1` que existe no ecossistema DePix é o endereço de fee do off-ramp,
que o v1 não usa. Se a medição do depósito contradizer a docs, re-abre-se `ex1` com as regras de
M6/§2.

O descodificador **é código novo no caminho do dinheiro**: `lib/blech32.dart` só codifica **[medido]**.
O HRP é **parâmetro vindo do plano** (o mesmo objeto que o §6 passa ao Rust) — assim os testes do
regtest passam `el1`/`tlq` pelo MESMO código; a política da app continua a ser só `lq` (R5-nit).
Spec (a codificação do P1 ao contrário, com todas as recusas):
- HRP da rede **vindo do plano** (mesma rede explícita do §6): produção = `lq`; os testes do P6
  usam `el1`/`tlq` do regtest — o descodificador valida o HRP **contra o plano**, não contra uma
  constante; rejeitar misto de maiúsculas/minúsculas; limite de comprimento;
- constante de checksum `1` para v0; **rejeitar v0 com checksum blech32m**;
- comprimento do programa 20 ou 32; padding estrito;
- blinding pubkey com prefixo `02/03` e **ponto na curva**.
Testes: os vetores do `blech32_tests.cpp` do Elements; o nosso próprio `lq1` tem de dar round-trip
para `liquidAccount` (programa e `G·blinder`); mutações de um caractere; mensagens específicas para
`tlq1…`/`el1…` (outras redes), `bc1…`/`tb1…`/`bcrt1…` ("é Bitcoin, não Liquid" — o erro que mais
dinheiro queima em carteira multi-rede), base58 de Bitcoin `1…`/`3…`, e `lnbc…` (a app tem rail
Lightning). Legado Liquid (`VJL…`/`VT…` confidencial; `Q…`/`G…`/`H…` unconfidential) existe só como
mensagem de erro no v1.

`liquidnetwork:` URIs: `assetid` tem de ser igual ao hex do asset escolhido; `amount` só pré-preenche
o campo. A folha mostra o nome da rail ("Bitcoin na Liquid (L-BTC)" / "DePix") e 8 decimais só na
exibição.

## 6. Crate Rust, FFI e oráculo de teste

- `rust-elements` + `rust-secp256k1-zkp` (o mesmo C do Elements), versões pinadas no `Cargo.lock` do
  commit do P6. Integrado por **cargokit, o mesmo caminho do SDK Spark** (`cargokit_options.yaml` já
  força build de fonte). **Nenhuma dependência Dart nova.**
- Superfície FFI mínima: `build_and_sign(plan_json) -> tx_hex`. O plano leva **a rede explícita**
  (asset de política, HRP) — o regtest tem HRP e política diferentes. **Revisão PR#23 ronda 1
  (11-23):** o registo de intenção leva o **txid de cada variante** (é propriedade do hex, nunca
  resposta do gate), e em Elements o txid **não** se recorta do hex sem um parser CT completo
  (marker/flag `01 01`, e proofs de valor confidencial vão no witness) — logo o FFI devolve
  `{"hex":..,"txid":..}`, com o txid recalculado a partir do PRÓPRIO hex devolvido (re-parse: o
  par não pode divergir). Medido em `probe_ffi.py` (ctypes na cdylib real): o txid do FFI **é** o
  txid que o nó aceita, e `getrawtransaction` por esse txid devolve o mesmo hex; erros mantêm
  `ERROR:<CODE>`. O oráculo `sign_plan` (hex só) não muda.
- **Antes de devolver o hex, o Rust verifica (N6/R3-7 + F2 da ronda 4 paralela, fecha o B3 por
  completo):** recomputa os commitments dos **inputs** a partir dos segredos e compara com os que o
  gate deu; e **re-abre todos os outputs confidenciais**, com a primitiva certa para cada lado:
  - **troco / outputs nossos**: `TxOut::unblind` com a **nossa blinder SLIP-77** — é a privada do
    destinatário, logo o check prova que o output ficou cegado à NOSSA chave. Um
    `RangeProof::rewind` pelo segredo ECDH que o próprio passo de cegamento devolve **não prova
    nada sobre a chave**: um bug que cegassemos à chave errada passava no check e o troco ficava
    invisível e ingastável para nós — exatamente o falhanço do P4 que este check existe para
    impedir;
  - **outputs alheios**: `RangeProof::rewind` pelo segredo ECDH do **remetente**, com `B_dest`
    re-descodificado do endereço confirmado (`TxOut::unblind` exige a privada do destinatário, que
    não temos para outputs alheios — R3-7);
  e em ambos asserta `(valor, asset, vbf, abf)` iguais aos que quisemos codificar, e recomputa os
  commitments desses segredos. É o auto-check que evita o erro do P4 contra nós
  próprios, **em todos os outputs** (troco e destinatário), não só no troco. Corre ainda
  `verify_tx_amt_proofs`, verifica cada assinatura e confirma que o output de fee é do asset de
  política. Aleatoriedade de `OsRng`; RNG com seed só em testes.
- Na **folha de confirmação**, antes de assinar: a app **re-codifica o destinatário descodificado**
  (programa + `B_r`) e compara com a string colada/escaneada — um self-unblind não apanha uma
  blinding pubkey mal extraída do endereço.
- Oráculo: `elementsd 23.3.4` em **regtest Elements de verdade** — `-chain=elementregtest` (⚠
  `-regtest` a sozinho é o modo **Bitcoin**, sem CT: foi o erro do nosso 1º laboratório, C1; usamos
  o nome de chain `elementregtest` — ⚠ **não é um dos nomes reservados do binário** (a lista é
  `main|test|signet|regtest|liquidv1|liquidv1test|liquidtestnet`); é um nome custom, e qualquer
  nome custom roda — o que fixa a policy asset é o nome escolhido, por isso ela vai EXPLÍCITA no
  plano FFI), com as flags reais do lab a correr — `-acceptdiscountct=1 -validatepegin=0
  -initialfreecoins=2100000000000000 -con_blocksubsidy=5000000000 -fallbackfee=0.00001
  -rpcport=18443 -bind=127.0.0.1:18443 -prune=0` (lidas de `/proc`; sem `-fallbackfee` a wallet
  não tem como taxa de envio própria, e o `probe6.py` fala com a porta 18443 — um lab reconstruído
  sem estas falha o LAB CHECK; o subsídio do elementregtest é 0 por omissão, daí o
  `-con_blocksubsidy`). **LAB CHECK
  obrigatório antes de qualquer medição:** um envio da wallet tem de decodar com exatamente um
  output `scriptPubKey.type:"fee"` em asset policy **e com os campos `discount*` presentes** — sem esse
  check, a chain errada produz "factos" falsos. O plano FFI leva a **policy asset id explícita**
  (elementregtest: `e4fcd08d270c…f139`; mainnet Liquid: `6f02…3030`). Cada golden vector passa por
  `testmempoolaccept` **e é minerado**; e há um wallet
  **recebedor** no regtest que tem de ver o valor e o asset exatos (o teste de B3: `testmempoolaccept`
  só prova que as proofs validam, não que o recebedor as abre — uma prova com mensagem errada, um
  extra-commit errado ou um nonce ECDH errado dão tx aceite cujo destinatário não vê nem gasta: é o
  P4 infligido a quem recebe).

## 7. Porta de testes do P6 (antes da UI do P7)

1. **L-BTC**: 2–3 inputs; e um sweep para `lq1` sem troco.
2. **DePix**: inputs DePix+L-BTC → destinatário DePix + troco DePix + troco L-BTC + fee (3 outputs
   cegados); valor DePix exato sem troco DePix; fee a comer todo o L-BTC (sem troco L-BTC).
3. **Recusas e round-trip**: a Dart recusa quando o L-BTC não cobre a fee; **gastar o troco** (uma
   segunda tx da app a partir de linhas no formato do `/utxos` — prova que os campos do P2 chegam);
   unblind pelo recebedor (§6).
4. **Oracle negativo**: output de fee adulterado → recusado; tx assinada pelo valor explícito →
   recusada; fee do piso aceite e `piso − 1 sat` recusado (é um `−26` "min relay fee" — alimenta a
   tabela N1); teto de sobre-pagamento. **Asserts de peso (N3)**: `discountweight` do Rust == do nó,
   e o sandwich do dvsize estimado, em **cada** vector.
5. Política em Dart: clamp de taxa, "L-BTC não cobre a fee", limiar de pó, exclusão de `<2 conf`,
   "troco DePix nunca dobrado", ≥1 output cegado, descarte só de linhas L-BTC (N5).
6. Estado: cada variante gravada antes do SEU POST; enquanto uma intenção está em `verificando` a
   UI não abre outra; intenção terminal (`RECUSADA`/`GASTA-FORA`) com reservas não libertadas força
   os inputs que reapareçam no `/utxos` no próximo envio; restart retoma a resolução e **pergunta
   antes de re-POSTar variante nunca reconhecida**; o teste do kill-(b) asserá que NENHUMA
   pergunta é feita quando V1 aparece a 0-conf no `/tx` (F3 automático, R8-nit); **novo teste
   (R9-nit, fixture especificado pela R10): kill-(b) + **bloco conflituoso = A1 duma intenção A
   nossa (forma N1)** minerado com o app morto ⇒ restart lê `conf < 0` de V1, faz `lookup` SEM
   PERGUNTAR; o lookup acha o HIT de A1, **A volta a `verificando`** e B termina `GASTA-FORA` com
   **`gasto_por` = A** gravado — com bloco externo alheio o `gasto_por` não existe, por isso o
   fixture é na forma N1**; reconstrução gasta
   superconjunto de inputs; **cada token de reason medido no regtest e classificado na tabela**
   (`delivered`/`lookup`/`definitiva`/`unknown`, incl. re-POST da mesma hex após `unknown` sem hit
   no `/tx`, e `txn-same-nonwitness-data-in-mempool` → `lookup`); **regressões de estado (R3-1/N1/
   N2/R6)**: plano impossível morre em `rascunho` sem deixar registo (nunca "verificando"
   eterno); `RECUSADA` só pelo gatilho certo (sem rebuild possível / descarte) e **só com o guard**
   — input em falta no `/utxos` ou variante COM HIT no `/tx` ⇒ `lookup`, nunca `RECUSADA`;
   input gasto noutra wallet ⇒ `GASTA-FORA` alcançável; reserva atravessa intenções (B forçado a
   levar inputs duma `RECUSADA` A) e a **scenario N1 (R6-corrigida)**: hex antiga A1 de A minerada
   antes do POST de B ⇒ o lookup de B acha A1, **A volta a `verificando`** e **B termina** em
   `GASTA-FORA` (o hit é alheio; afirmar só "B não fica presa" passa com B pendurada — tem de se
   asserir o estado terminal de B); **e o mesmo para A (R8-minor): minerar A1 até 2 conf e asserir
   A = `CONFIRMADA` e que uma intenção NOVA se abre em seguida** — um poller parado quando a
   intenção ficou terminal passaria nos testes, deixava A em `verificando` para sempre e bloqueava
   tudo; a tela de B **nomeia A** via `gasto_por` persistido (R8-nit); **hit duma variante terminal
   devolve ESSA intenção a
   `verificando`, nunca directo a `CONFIRMADA`** (0-conf não se confirma), e **abrir qualquer
   intenção nova exige re-verificação prévia das variantes terminais, pela allowlist do §4**
   (testes: A1 a 0-conf, B ainda não aberta → B bloqueia; **re-check sob 5xx e sob 404 de rota ⇒
   B NÃO abre** — R8-minor, o blocklist passava nestes dois; re-check depois da última leitura
   `/utxos` — fixture com bloco entre as duas leituras); **caso SEM DONO (R9-minor): A
   `RECUSADA` reserva `a`, uma tx externa JÁ MINERADA gasta `a`, e nenhuma variante de A foi
   vista ⇒ o lookup dá NEGATIVO em todas, A termina `GASTA-FORA` e uma intenção nova (self-send
   incluído) ABRE — **e, depois de a primeira chegar a `CONFIRMADA` (minerar 2 blocos), uma
   SEGUNDA intenção nova também abre** (R11-nit: "logo a seguir" falharia numa implementação
   correta — a primeira ainda está em `verificando` e a regra do `verificando` bloqueia a
   segunda): a entrada fica no
   conjunto, logo o segundo envio corre o desfecho (2) sobre uma intenção JÁ `GASTA-FORA`; uma
   implementação que só codificar a transição `RECUSADA`→`GASTA-FORA` e bloquear o resto passa no
   primeiro teste e congela no segundo (R10-nit)** — sem o desfecho (2) da regra, este fixture
   congela a carteira e nenhum dos outros testes o apanha); input reservado sobrevive ao descarte por pó
   (rebuild a 2× continua superconjunto); self-send do conjunto forçado liberta o freeze;
   **re-aparição N3**: tx gasta noutra carteira expulsa do mempool ⇒ inputs voltam ao `/utxos` e
   são re-forçados, sem re-POST automático — **[a verificar no P6: um wallet watch Core-based pode
   reter a tx expulsa a depth 0 e os inputs talvez nunca reapareçam no `/utxos`; o fixture pode
   precisar de `abandontransaction` admin do lab — R7-nit]**.
   **Tests das regras F1/F3/F-nit (qtp):** o registo nasce em `verificando` e
   **nenhum registo é gravado em `rascunho`**; matar a app (a) antes do 1º POST, (b) depois de o
   nó aceitar e antes de gravar a resposta, e (c) **depois de o nó aceitar uma variante de REBUILD
   (V2)** e antes de a gravar — o restart resolve o MESMO registo, sem nova seleção,
   sem segundo pagamento; a variante COM HIT a `confirmations == 0` (não "a mais recente") por
   > ~5 min ⇒ re-POST da mesma hex é
   `delivered` (idempotência) — **fixture na forma N1: A1 antigo com hit a 0-conf e A2 recente
   not-found; um fixture de uma só variante passaria na regra antiga** (R8-nit); **`delivered` e depois a variante aparece conflituada no `/tx`
   (`conf < 0`) ⇒ a intenção TERMINA em `GASTA-FORA` e não reabre** — sem a terceira classe do
   §3.3 esta sequência loopa `verificando` para sempre (R7-MAJOR); **walk R10 (R11-minor): A
   `RECUSADA` reserva `a`; B forçado leva {a, c} e B1 é `delivered`; outra phone com a mesma seed
   gasta `c` e minera; B1 lê-se `conf < 0`, `lookup`, B ⇒ `GASTA-FORA` — asserir que A CONTINUA
   com a reserva sobre `a` e no conjunto de re-verificação, e que a intenção C sai FORÇADA sobre
   `a`. É o único teste que apanha uma implementação que liberta por outpoint DEPOIS do lookup:
   passa em todos os outros e aqui paga X em dobro**; `confirmations < 0` ⇒
   não-hit/descartada, `lookup` para o conflito; `−5` no lookup de prevout ⇒
   continua o scan, nunca 502 — fixture: tx recebida duma carteira externa, consultada com o
   endereço doutra loja; 401 no `/tx` ⇒ re-`/watch` e retoma o mesmo registo; **o NEGATIVO do
   §3.3 (not-found OU `conf < 0`) vale em TODAS as paths** — 404 de infra/deploy com a variante
   no mempool NÃO
   terminaliza a intenção; regra 2× com
   taxa já no ceiling ⇒ 2× no fee absoluto e **paragem** no teto (sem mudança possível ⇒
   `RECUSADA`); recusa de forma do próprio gate ⇒ `definitiva` com reason do gate, nunca `unknown`;
   `definitiva` não-min-fee ⇒ `RECUSADA` pelo guard, sem loop; **limite de ~20 `vin` no `/tx`**
   respeitado (tx com 21+ vins não rebenta o guard nem o custo).
7. Descodificador de endereço com os vetores do §5 (incl. round-trip com `liquidAccount`) **e um
   destinatário com programa de 32 bytes** (o comprimento do spk muda o dvsize — a conta tem de
   bater).
8. **`/tx` nos shapes sem troco (N2)**: sweep L-BTC e DePix-exato-com-fee-a-comer-o-L-BTC — o
   match por prevout do `decoded.vin` tem de resolver o estado; e o 404 igual para `−5`.
9. `/fees` no regtest: **base de tamanho do `estimatesmartfee`** (vsize vs dvsize) medida e fixada
   no §3.4.

## 8. Decisões (as 6 perguntas da rev.1, respondidas)

1. **Range proofs**: default do Elements, 52 bits / exp 0. Não parametrizar.
2. **O gate valida os inputs?** Não — relay puro + `/tx`. Com `SIGHASH_ALL` e o consenso, um gate
   mentiroso só causa envio falhado, nunca perda.
3. **Fee**: piso 100 sat/kvB (0,1 sat/vB, default do Liquid), teto ~1000 sat/kvB + teto absoluto em
   sats; `/fees` pode devolver `null` e a app usa o piso.
4. **Formatos no v1**: só `lq1` v0. A docs do DePix (§9) confirma `lq1` nos pagamentos; resta a
    medição do depósito real para fechar.
5. **RBF no v1**: não — os blocos do Liquid são de 1 minuto, o mempool está quase vazio, e uma
    máquina de estados mais simples é mais segura. Nota corrigida pela rev.1: substituir uma tx por
    outra que gasta os mesmos inputs **não** precisa de `abandontransaction` (a nota antiga dizia o
    contrário); ainda assim o v1 não faz RBF — a regra de 2× sobre "min fee not met" cobre o único
    caso real de substituição.
6. **Como o DePix cega**: medir com **endereço nosso, duma loja pinada, com o nosso seed** — o
   endereço-vetor usa o seed público `abandon×11 about` e foi funded por alguém com esse seed público;
   não diz nada sobre o DePix e **não entra em nenhum teste vivo**. Ordem do P8: depósito DePix real
   → `/balance` mostra DePix confirmado com `unreadable_outputs=0` → só então o envio de volta.

## 9. O que o parceiro DePix exige (documentado 11-22 em `depixapp.com/docs.md`; **não** confirmado
no nosso node — isso é o P4)

- **Receber DePix exige endereço confidencial `lq1`**: a ativação da rail recusa qualquer outro
  formato (`depix_address_unsupported`) e **valida a *view key* (blinding key) contra o endereço**
  (`invalid_blinding_key`). Consequência para o passo do dono: ativar a rail exige dar o **par
  `lq1 + blinder`**, não só o endereço. E a expectativa documental é que os depósitos venham cegados
  à blinding pubkey do endereço — **o P4 mede isso**: se vierem com nonce aleatório, o
  `unreadable_outputs` do `/balance` diz-lo logo.
- O pagamento é identificado **pelo valor exato**, com recorte de até 99 centavos para baixo para o
  tornar único entre cobranças abertas: nunca re-computar o valor, usar sempre o que a API devolve.
- `asset_id` do DePix = a nossa constante `02f22f8d…`, 8 decimais; o `uri` `liquidnetwork:` traz
  `amount`, `assetid` e `depixid` (o §5 valida `assetid`; `depixid` é ignorado por carteiras BIP21 e
  serve para a app do DePix reler a cobrança — por isso uma URI escrita por outro é recusada).
- Confirmações do DePix: `approved` = 1, `completed` = 2 — coerente com a nossa régua de ≥2 conf para
  considerar gasto; nada muda.
- **Fora do v1, mas registado porque interage com o §2**: o off-ramp (DePix → Pix) pede-nos para
  construir uma tx com um **output DePix EXPLÍCITO (não cegado) para o `ex1q…` de fee deles**, além do
  valor ao `depositAddress` (um `lq1`); cegar esse output de fee, ou pagar asset errado, "pode perder
  o dinheiro". Compatível com a invariante "≥1 output cegado" (o output ao `depositAddress` cumpre-a)
  e mais uma razão para o troco DePix nunca ser dobrado na fee.

