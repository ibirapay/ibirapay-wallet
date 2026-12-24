# IBIRAPAY Carteira on Google Play: what is submitted and why

Drafts for the Play Console forms. Every claim below was read from the code (hosts: `lib/spark.dart`, `lib/chain_balances.dart`,
`lib/stable_send.dart`); re-check against the build before each submission. The OWNER submits; nothing here is sent anywhere.

## Listing
Titles and descriptions in pt-BR, en-US and es-ES are the F-Droid texts in `fastlane/metadata/android/<locale>/` (title.txt,
short_description.txt, full_description.txt): paste them from there so both stores say the same. The app itself speaks pt, en and es
(language chosen on the Carteira screen, default = the phone's). The pt-BR draft:

- Name: IBIRAPAY Carteira
- Short (80): Carteira Bitcoin Lightning, USDT e USDC. Só você guarda as 12 palavras.
- Full: Carteira para receber e enviar sats por Lightning e enviar USDT e USDC nas redes Polygon e Solana. A carteira é sua:
  as 12 palavras ficam só neste aparelho, a IBIRAPAY não tem como acessar, recuperar ou bloquear seus fundos. Anote as palavras
  em papel: sem elas, e sem o aparelho, ninguém recupera a carteira. PIN de 4 a 8 dígitos para abrir e para cada envio.
- Category: Finance. Content rating questionnaire: no violence/sex/drugs; "real money transactions" = yes (crypto).
- Target audience: 18+.

## Declarations
- **Financial features**: cryptocurrency software wallet, NON-CUSTODIAL (keys generated on device from the 12 words; the 12 words
  and the spending keys are never transmitted; the Liquid view-only keys are, see Data safety; no exchange, no custody, no fiat
  on/off ramp, no lending/staking). Re-read the "Cryptocurrency exchanges and software wallets" policy and its country list at
  submission time.
- **Ads**: none. **App access**: no login; reviewers create a new wallet (no funds needed to open every screen). **News/health/govt**: no.
- **Target API**: 36 (Flutter 3.47 default); native libraries 16 KB aligned (checked by `tool/build-aab.sh`); arm + arm64 in one bundle.
- **Permissions**: CAMERA only (scan payment QR codes, processed on device, nothing stored or sent); INTERNET.

## Data safety (what leaves the device, from the code)
Leaves the device, in transit over HTTPS, not sold, not used for ads/analytics, not shared except as below:
| Destination | What it receives | Why |
|---|---|---|
| so0/so1/so2.ibirapay.com, api.ibirapay.com and spark-so0/so1/so2/ssp.pagcoin.org (IBIRAPAY Spark operators + Lightning service, direct and through our relay) | Lightning wallet public identity key, transfer requests, payment amounts/invoices | Lightning balance, receive and send |
| rpc.pagcoin.org (IBIRAPAY relay: /api/rpc/polygon and /api/btc) | public Polygon address queries, signed transactions; Bitcoin chain reads (deposit addresses, fees, refund broadcast) | Polygon balance/send and on-chain Bitcoin deposits |
| public Polygon/Solana RPC nodes (publicnode, drpc, tenderly, solana.com) | public addresses, signed transactions | balance/send fallback and Solana |
| mempool.space (public API, only if our relay does not answer) | public Bitcoin addresses, fee queries, a signed refund transaction | on-chain Bitcoin fallback |
| rpc.pagcoin.org/api/liquid (IBIRAPAY Liquid gate) | Liquid account xpub and SLIP-77 master blinding key (view only), signed transactions. **The gate STORES the two keys** | Liquid balance, history, change notices, sends |

Never leaves the device: the 12 words, the PIN (Argon2id hash, local), the keys that can spend.

With the two Liquid keys the gate can see the account's Liquid addresses, balances, amounts and history; it cannot move funds.
Wiping the app does not remove that record.

Console answers to give (confirm against the form's wording): Data collected = Financial info (other financial info: the Liquid
viewing keys and what they reveal, public wallet addresses and payment amounts), stored, required, purpose = app functionality;
Device or other IDs = no, Location = no, Personal info = no. Data encrypted in transit = yes. Users can request deletion: yes,
by e-mail to suporte@ibirapay.com for the Liquid record (in-app "Apagar carteira" removes keys and local data; chain data is
public and cannot be deleted by us).
IP addresses are visible to the servers that answer (any network request); the relay keeps a per-IP rate counter in memory only.

## Privacy policy
URL for Play and the in-app link (`lib/privacy_link.dart`): https://ibirapay.com/pages/info/privacidade.html. The live page is the
only copy of the text (pt/es/en, wallet section updated 2026-12-24 to include the Liquid keys); do not keep a second one here.

## Reviewer notes (paste in App access)
"No login. Open the app, choose to create a new wallet, write the 12 words, set a PIN. Receive screens show a Lightning invoice and
Polygon/Solana addresses. The wallet is non-custodial: IBIRAPAY holds no spending keys and cannot move user funds."

## Owner to-do before submission
1. Play organization account (needs the D-U-N-S, requested 2026-11-07, estimated 2026-12-21).
2. `tool/make-upload-key.sh` (owner only), then back up `~/.config/ibirapay-wallet/upload-keystore.p12` + `.pass` off this disk.
3. Lawyer review of the privacy text still pending. Phone screenshots: 2-8, fresh wallet, never real balances or words. The
   icon in `fastlane/metadata/android/en-US/images/icon.png` is 192x192; Play needs 512x512.
4. Build: `tool/build-aab.sh` on main (release) or `--internal` (any branch) writes `dist/ibirapay-wallet-<ver>-<channel>.<sha>+<build>.aab`.
   First upload goes to the INTERNAL testing track, then closed/production. New personal accounts need 12 testers for 14 days
   before production; an organization account does not.
