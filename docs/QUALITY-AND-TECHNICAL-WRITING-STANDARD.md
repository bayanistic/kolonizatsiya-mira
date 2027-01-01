# Quality and Technical Writing Standard

Status: Active project standard
Scope: All game systems, database migrations, API contracts, client interfaces, operational documentation and automated tests.
Reference: Principles of ASD-STE100 Simplified Technical English. This document adapts those principles to a Russian-language game project. It does not claim formal ASD-STE100 compliance.

## 1. Normative language

Use these terms with one meaning:

- MUST: mandatory requirement. A change that does not meet it must not be merged.
- MUST NOT: prohibited behavior.
- SHOULD: recommended requirement. A deviation requires a documented reason.
- MAY: permitted behavior.

Do not use vague words in requirements. Avoid terms such as "normally", "quickly", "sufficient", "appropriate", "soon" and "as needed" unless the document defines a measurable value.

Every critical requirement MUST have a stable identifier and a verification method.

## 2. Language and terminology

1. Use one term for one domain concept.
2. Do not use synonyms for the same database entity or state.
3. Define a term before first use.
4. Use short sentences. Put one main instruction or condition in each sentence.
5. State the actor, action, object and result.
6. State conditions before the action that depends on them.
7. Use active voice when the actor is known.
8. Do not hide a rule in an example or an interface tooltip.
9. Use exact units for every quantity.
10. Distinguish zero, missing, unknown and not applicable values.

The Russian language is the primary language for player-facing text and project documentation. English identifiers in code MUST remain consistent with the domain glossary.

## 3. Domain glossary

The following terms have fixed meanings:

| Term | Definition |
|---|---|
| World | A shared game instance with one economy and one game clock. |
| Player | An authenticated game participant. |
| Settlement | The player's primary owned settlement. |
| Population | All residents of a settlement. Population is not a tradable good. |
| Workforce | Residents available for assignment to work. |
| Good | A catalogued type of item that can exist in inventory. |
| Inventory batch | A recorded quantity of one good with provenance and optional expiry. |
| Inventory reservation | A hold on a quantity from one inventory batch. |
| Silver | The integer-valued game currency. |
| Financial account | An account in the double-entry financial ledger. |
| Financial reservation | A hold on spendable funds. It is not a ledger posting. |
| Market order | A player's instruction to buy or sell a good at a limit price. |
| Market lot | The catalog-defined quantity represented by one integer market lot. |
| Market trade | An executed match between one buy order and one sell order. |

Do not use "region", "tile", "port", "route" or geographic distance as game mechanics. The game has no geographic trade map.

## 4. Requirements for every operation

Every state-changing operation MUST document:

1. Actor and ownership check.
2. Required input and exact units.
3. Preconditions.
4. State transition.
5. Database records that can change.
6. Financial and inventory effects.
7. Idempotency behavior.
8. Concurrency and lock behavior.
9. Failure behavior and rollback boundary.
10. Audit and outbox events.
11. Automated verification.

A failed operation MUST NOT leave a partial business result.

## 5. Data and transaction integrity

1. Money MUST use integer silver coins.
2. Financial postings MUST balance.
3. Posted financial history MUST be immutable.
4. Corrections MUST use compensating transactions.
5. Inventory movements MUST be recorded. Direct balance edits are prohibited.
6. Reservations MUST reduce available quantity or spendable funds.
7. A reservation MUST NOT create or destroy money or goods.
8. A trade MUST commit its financial postings, inventory transfer, order progress, trade record and outbox event in one database transaction.
9. A retry with the same idempotency key and same request MUST return the original result.
10. Reuse of an idempotency key with different request data MUST fail.
11. Ownership and world scope MUST be checked on the server. Client-supplied owner identifiers are not authoritative.
12. Concurrent operations MUST use documented lock ordering or an equivalent serialization rule.

## 6. State machine requirements

Every state machine MUST list:
- all allowed states;
- all allowed transitions;
- the actor or process that can make each transition;
- the conditions for each transition;
- terminal states;
- retry behavior.

A database constraint or trigger MUST enforce critical invariants. Application checks alone are not sufficient for financial, inventory or ownership invariants.

## 7. API and interface language

1. API field names MUST have one stable meaning.
2. Quantities MUST include units in documentation and user-facing labels.
3. Errors MUST identify the failed condition without exposing secrets or internal stack traces.
4. The interface MUST distinguish available quantity from reserved quantity.
5. The interface MUST distinguish wallet balance from spendable balance.
6. The interface MUST show whether an order is open, partially filled, filled, cancelled or expired.
7. The interface MUST NOT imply that an asynchronous action is complete before the server confirms it.
8. Player-facing text SHOULD state what happened and what the player can do next.

## 8. Testing and release gates

A change that affects economy, inventory, identity, ownership, market or world time MUST include tests for:

- valid operation;
- invalid input;
- missing ownership;
- duplicate request;
- idempotency-key conflict;
- insufficient resources;
- concurrent requests;
- rollback after an injected failure;
- immutable history;
- cross-world isolation.

CI MUST pass database migrations, database verification, type checking, build and automated tests before a change is considered complete.

A successful CI run verifies the tested commit only. It does not mean that production infrastructure has been deployed.

## 9. Balance and design decisions

Do not invent or silently activate:
- starting silver;
- market prices;
- production coefficients;
- population growth or mortality rates;
- game-day duration;
- taxes, fees or credit rules.

A balance change MUST include a written rationale, simulation or test evidence, and a versioned decision record.

## 10. Review checklist

Before merge, the reviewer MUST answer:

- Are all terms consistent with the glossary?
- Are requirements measurable?
- Are ownership and world boundaries enforced?
- Can a retry duplicate the operation?
- Can concurrent requests violate an invariant?
- Can a failure leave money or goods in an intermediate state?
- Is the operation auditable?
- Are all important failure cases tested?
- Does the documentation describe the actual implementation?
- Does CI pass on the exact commit?
