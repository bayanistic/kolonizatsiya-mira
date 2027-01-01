# ADR-0002: Double-entry financial ledger

- Status: Accepted for implementation
- Date: 2027-01-01
- Scope: Core monetary accounting for the persistent game world

## Context

The game needs player, settlement, organization, market, NPC and treasury payments. A mutable wallet balance is not sufficient: retries, concurrent requests and partial failures could create or destroy currency. The inventory domain already uses immutable movements, idempotency keys and database transactions; monetary accounting must provide at least the same guarantees.

## Decision

1. Silver coin is the initial and only player-facing currency. Do not introduce denominations or exchange rates in this stage.
2. Store monetary amounts as integer minor accounting units (whole silver coins); no fractional coins until a separate design decision.
3. Every posted transaction has at least two postings and total debits equal total credits.
4. Wallet balances are derived from immutable postings, never directly edited. A cached balance may be introduced only as a rebuildable projection, not as the source of truth.
5. Every transaction has a globally unique idempotency key and a canonical request fingerprint. Reusing a key with different parameters is an error; retrying the same request returns the original result.
6. Posting locks all affected accounts in deterministic UUID order, checks account status and available funds, writes the transaction and postings, and commits atomically.
7. Posted transactions and postings are immutable. Corrections use compensating/reversal transactions; no UPDATE/DELETE of financial history.
8. The ledger records source type/id, actor, world, reason and structured metadata. External effects use the transactional outbox.
9. Currency issuance and destruction are explicit, privileged system operations against dedicated system accounts. Ordinary game services cannot mint currency.
10. Player/settlement account ownership must use real foreign keys. Do not use a polymorphic owner_id. Organization accounts are added when organization tables exist.
11. The database is authoritative. The client never submits a trusted balance or selects arbitrary system accounts.

## Initial account model

- Player wallet: one account per player and world.
- Settlement treasury: separate account per settlement and world, if/when settlement-owned funds are required.
- System accounts: explicit seeded accounts for issuance, sinks and accounting control. System accounts are not exposed as player wallets.

A player wallet and a settlement treasury are distinct legal/economic owners. Transfers between them are explicit ledger transactions.

## Required invariants and tests

- Every posted transaction balances exactly.
- No posted transaction has fewer than two postings.
- Wallet available balance cannot become negative.
- Duplicate idempotency key + same request does not post twice.
- Duplicate idempotency key + different request is rejected.
- Two concurrent debits cannot spend the same funds.
- A failed transaction leaves no partial postings.
- Posted transactions and postings reject mutation/deletion.
- Reversal is a new balanced transaction linked to the original.
- Sum of issuance, sinks and outstanding wallet liabilities reconciles.
- Integration tests use concurrent PostgreSQL sessions, not only sequential assertions.

## Not decided here

- Starting capital and its amount.
- NPC budgets, taxes, fees, loans, interest or banking policy.
- Whether players can transfer funds between player and settlement accounts.
- Monetary supply schedule and balance coefficients. These require economy simulation.
