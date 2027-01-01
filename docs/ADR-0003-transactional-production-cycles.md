# ADR-0003: Transactional production cycles

- Status: Accepted for implementation; production recipe balance remains unapproved.
- Date: 2027-01-01

## Context

Production must be a player-initiated economic action, not an automatic resource generator. A cycle must remain consistent if the player leaves the Mini App, the worker restarts, two requests race, or a request is retried.

The existing economy foundation already provides population aggregates, storage batches, immutable inventory movements, reservations, game-time ticks, durable scheduled jobs, audit events and a transactional outbox.

## Decisions

1. **Manual start only.** A player explicitly starts each cycle. Completion never automatically starts another cycle.
2. **Recipe-driven.** A versioned recipe defines its building type, worker requirement, duration in game ticks, inputs and outputs. Numerical recipes are not activated until economy simulations approve them.
3. **Building validation.** Only an active building in the player's settlement can run a recipe for its building type. One active cycle per building.
4. **Staffing is allocated at start.** The settlement population row is locked; the cycle can start only when available workforce is sufficient. Assigned workers remain allocated for the cycle duration and are released on completion or cancellation.
5. **Inputs are reserved, not immediately consumed.** Stock is selected from unexpired batches in FEFO order. Reservations prevent the same stock from being promised to another cycle or consumed by another operation.
6. **Completion is atomic.** The worker completes a due cycle in one database transaction: consume reservations, create output batches and immutable receipt movements, release workers, mark the cycle complete, and write audit/outbox events.
7. **Offline progress.** Completion is scheduled against world game ticks and handled by the durable worker queue. The client does not need to remain open.
8. **Cancellation.** A running cycle releases input reservations and workers. It does not consume inputs or create output.
9. **Idempotency.** Cycle start uses a caller idempotency key; scheduled completion is keyed by cycle ID; completed cycles cannot produce output twice.
10. **No balance guesses.** Recipe quantities, worker counts and durations are data, not hard-coded UI constants. No recipe is seeded as active in this change.

## Consequences

- API routes are authenticated and derive the settlement from the active player membership; clients cannot choose a settlement owner.
- Worker handlers call a database transition function; business state changes remain inside PostgreSQL transactions.
- Inventory and population changes can be reconciled from their authoritative records.
- Production is not playable until an approved active recipe and sufficient stock/building/workforce are provisioned.
- Recipe immutability, database-role privilege hardening, production UI, balance simulations and a broader lifecycle test matrix remain follow-up work.

## Rejected alternatives

- Consuming materials at start: rejected because cancellation would require compensating inventory movements and players would lose flexibility.
- Releasing workers immediately after start: rejected because it would allow the same workforce to staff overlapping cycles.
- Completing cycles from client timers: rejected because the client can close, lie, retry or lose connectivity.
- Automatically chaining another cycle: rejected because production must be an explicit player decision.
