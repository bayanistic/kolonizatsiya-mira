try { process.loadEnvFile(); } catch (error) { if (error.code !== "ENOENT") throw error; }
const assert = require("node:assert/strict");
const { randomBytes } = require("node:crypto");
const { Pool } = require("pg");

async function expectUniqueViolation(client, query, values) {
  await client.query("SAVEPOINT expected_constraint");
  try {
    await client.query(query, values);
    throw new Error("Expected unique constraint violation was not raised");
  } catch (error) {
    if (error.code !== "23505") throw error;
    await client.query("ROLLBACK TO SAVEPOINT expected_constraint");
  }
  await client.query("RELEASE SAVEPOINT expected_constraint");
}

async function expectSqlState(client, expectedCode, query, values) {
  await client.query("SAVEPOINT expected_sql_state");
  try {
    await client.query(query, values);
    throw new Error("Expected SQLSTATE " + expectedCode + " was not raised");
  } catch (error) {
    if (error.code !== expectedCode) throw error;
    await client.query("ROLLBACK TO SAVEPOINT expected_sql_state");
  }
  await client.query("RELEASE SAVEPOINT expected_sql_state");
}

async function main() {
  if (!process.env.DATABASE_URL) throw new Error("DATABASE_URL is required");
  const pool = new Pool({ connectionString: process.env.DATABASE_URL, max: 2 });
  const client = await pool.connect();
  try {
    const required = [
      "worlds", "players", "player_identities", "settlements",
      "player_world_memberships", "world_time_configs", "world_clocks",
      "scheduled_jobs", "outbox_events", "audit_events", "player_sessions",
      "settlement_population", "population_events", "building_types",
      "settlement_buildings", "goods_catalog", "asset_owners",
      "storage_locations", "inventory_batches", "inventory_movements",
      "inventory_reservations", "inventory_transfers", "settlement_start_profiles", "settlement_initializations",
      "production_recipes", "production_recipe_inputs", "production_recipe_outputs",
      "production_cycles", "production_cycle_reservations", "production_cycle_outputs",
      "financial_account_reservations", "financial_reservation_consumptions", "financial_reservation_releases",
      "market_orders", "market_order_inventory_reservations", "market_trades",
    ];
    const result = await client.query(
      "SELECT table_name FROM information_schema.tables WHERE table_schema = 'game' AND table_type = 'BASE TABLE'",
    );
    const present = new Set(result.rows.map((row) => row.table_name));
    const missing = required.filter((name) => !present.has(name));
    if (missing.length) throw new Error("Missing core tables: " + missing.join(", "));
    const marketOrderConstraints = await client.query(
      "SELECT count(*)::int AS total FROM information_schema.table_constraints WHERE table_schema = 'game' AND table_name = 'market_orders' AND constraint_type = 'CHECK'",
    );
    assert.ok(marketOrderConstraints.rows[0].total >= 4, "market orders must enforce side, positive price, lot counts and state consistency");
    const marketTradeImmutable = await client.query(
      "SELECT 1 FROM pg_trigger WHERE tgrelid = 'game.market_trades'::regclass AND tgname = 'market_trades_immutable' AND NOT tgisinternal",
    );
    assert.equal(marketTradeImmutable.rowCount, 1, "market trade history must be immutable");
    const marketOrderGuard = await client.query(
      "SELECT 1 FROM pg_trigger WHERE tgrelid = 'game.market_orders'::regclass AND tgname = 'market_orders_guard' AND NOT tgisinternal",
    );
    assert.equal(marketOrderGuard.rowCount, 1, "market order identity and fill progress must be guarded");
    const marketTradeIntegrity = await client.query(
      "SELECT 1 FROM pg_trigger WHERE tgrelid = 'game.market_trades'::regclass AND tgname = 'market_trades_integrity' AND NOT tgisinternal",
    );
    assert.equal(marketTradeIntegrity.rowCount, 1, "market trades must validate their orders, inventory transfer and financial ledger");
    const marketReservationSync = await client.query(
      "SELECT 1 FROM pg_trigger WHERE tgrelid = 'game.inventory_reservations'::regclass AND tgname = 'inventory_reservation_market_order_sync' AND NOT tgisinternal",
    );
    assert.equal(marketReservationSync.rowCount, 1, "market sell-order reservation balances must follow inventory reservation balances");
    const marketReservationLinkGuard = await client.query(
      "SELECT 1 FROM pg_trigger WHERE tgrelid = 'game.market_order_inventory_reservations'::regclass AND tgname = 'market_order_inventory_reservations_guard' AND NOT tgisinternal",
    );
    assert.equal(marketReservationLinkGuard.rowCount, 1, "sell-order inventory links must validate ownership, good and lot quantity");
    const marketReservationAggregateGuard = await client.query(
      "SELECT 1 FROM pg_trigger WHERE tgrelid = 'game.market_order_inventory_reservations'::regclass AND tgname = 'market_sell_order_inventory_total_check' AND NOT tgisinternal AND tgdeferrable AND tginitdeferred",
    );
    assert.equal(marketReservationAggregateGuard.rowCount, 1, "multi-batch sell orders must be fully reserved at transaction commit");
    const sellOrderReservationRequired = await client.query(
      "SELECT 1 FROM pg_trigger WHERE tgrelid = 'game.market_orders'::regclass AND tgname = 'market_sell_order_requires_inventory_reservation' AND NOT tgisinternal AND tgdeferrable AND tginitdeferred",
    );
    assert.equal(sellOrderReservationRequired.rowCount, 1, "sell orders cannot commit without full inventory backing");
    const marketOrderPlacementFunction = await client.query(
      "SELECT 1 FROM pg_proc WHERE pronamespace = 'game'::regnamespace AND proname = 'place_market_order' AND pronargs = 9",
    );
    assert.equal(marketOrderPlacementFunction.rowCount, 1, "market order placement must use the server-side collateralized database function");
    const marketLotColumn = await client.query(
      "SELECT 1 FROM information_schema.columns WHERE table_schema = 'game' AND table_name = 'goods_catalog' AND column_name = 'market_lot_size'",
    );
    assert.equal(marketLotColumn.rowCount, 1, "goods catalog must define market lot size");
    const marketLotCatalog = await client.query(
      "SELECT count(*)::int AS total, count(*) FILTER (WHERE market_lot_size = 1)::int AS unit_lots FROM game.goods_catalog WHERE status = 'available'",
    );
    assert.ok(marketLotCatalog.rows[0].total > 0, "available goods must exist");
    assert.equal(
      marketLotCatalog.rows[0].unit_lots,
      marketLotCatalog.rows[0].total,
      "initial market lot size is one catalog unit for every available good",
    );


    await client.query("BEGIN");
    await expectSqlState(client, "22023",
      "SELECT * FROM game.place_market_order(NULL, NULL, NULL, 'invalid', NULL, NULL, NULL, NULL, NULL)",
    );
    const world = (await client.query(
      "INSERT INTO game.worlds (slug, name) VALUES ($1, $2) RETURNING id",
      ["ci-world-" + Date.now(), "CI Test World"],
    )).rows[0].id;
    const player1 = (await client.query("INSERT INTO game.players DEFAULT VALUES RETURNING id")).rows[0].id;
    const player2 = (await client.query("INSERT INTO game.players DEFAULT VALUES RETURNING id")).rows[0].id;
    const settlement1 = (await client.query(
      "INSERT INTO game.settlements (world_id, name) VALUES ($1, $2) RETURNING id",
      [world, "CI Settlement One"],
    )).rows[0].id;
    const settlement2 = (await client.query(
      "INSERT INTO game.settlements (world_id, name) VALUES ($1, $2) RETURNING id",
      [world, "CI Settlement Two"],
    )).rows[0].id;

    await client.query(
      "INSERT INTO game.player_world_memberships (world_id, player_id, settlement_id) VALUES ($1, $2, $3)",
      [world, player1, settlement1],
    );

    await client.query(
      "INSERT INTO game.settlement_population (settlement_id, population_total, workforce_total, assigned_workers, housing_capacity) VALUES ($1, 10, 6, 2, 12)",
      [settlement1],
    );
    const population = await client.query(
      "SELECT population_total, available_workforce FROM game.settlement_population WHERE settlement_id = $1",
      [settlement1],
    );
    assert.equal(population.rows[0].population_total, 10);
    assert.equal(population.rows[0].available_workforce, 4, "available workforce is derived from total and assigned workers");

    const populationEvent = await client.query(
      "INSERT INTO game.population_events (settlement_id, event_type, population_delta, workforce_delta, source_type, idempotency_key) VALUES ($1, 'initialization', 10, 6, 'ci', $2) RETURNING id",
      [settlement1, "ci-population-" + Date.now()],
    );
    await expectSqlState(client, "55000",
      "UPDATE game.population_events SET population_delta = 11 WHERE id = $1",
      [populationEvent.rows[0].id],
    );

    const buildingType = await client.query(
      "INSERT INTO game.building_types (code, name, category, max_per_settlement, status) VALUES ($1, 'CI test building', 'test', 1, 'available') RETURNING id",
      ["ci-building-" + Date.now()],
    );
    await client.query(
      "INSERT INTO game.settlement_buildings (settlement_id, building_type_id, status) VALUES ($1, $2, 'active')",
      [settlement1, buildingType.rows[0].id],
    );
    await expectSqlState(client, "23514",
      "INSERT INTO game.settlement_buildings (settlement_id, building_type_id, status) VALUES ($1, $2, 'active')",
      [settlement1, buildingType.rows[0].id],
    );
    await expectUniqueViolation(client,
      "INSERT INTO game.player_world_memberships (world_id, player_id, settlement_id) VALUES ($1, $2, $3)",
      [world, player1, settlement2],
    );
    await expectUniqueViolation(client,
      "INSERT INTO game.player_world_memberships (world_id, player_id, settlement_id) VALUES ($1, $2, $3)",
      [world, player2, settlement1],
    );

    const telegramSubject = "ci-telegram-" + Date.now();
    await client.query(
      "INSERT INTO game.player_identities (player_id, provider, provider_subject) VALUES ($1, 'telegram', $2)",
      [player1, telegramSubject],
    );
    await expectUniqueViolation(client,
      "INSERT INTO game.player_identities (player_id, provider, provider_subject) VALUES ($1, 'telegram', $2)",
      [player2, telegramSubject],
    );

    const sessionHash = randomBytes(32);
    await client.query(
      "INSERT INTO game.player_sessions (player_id, token_hash, expires_at) VALUES ($1, $2, now() + interval '1 day')",
      [player1, sessionHash],
    );
    await expectUniqueViolation(client,
      "INSERT INTO game.player_sessions (player_id, token_hash, expires_at) VALUES ($1, $2, now() + interval '1 day')",
      [player2, sessionHash],
    );

    const testGood = await client.query(
      "INSERT INTO game.goods_catalog (code, name, category, unit_code, status) VALUES ($1, 'CI inventory test', 'test', 'unit', 'available') RETURNING id",
      ["ci-inventory-" + Date.now()],
    );
    const testOwner = await client.query(
      "INSERT INTO game.asset_owners (owner_type, settlement_id) VALUES ('settlement', $1) RETURNING id",
      [settlement1],
    );
    const testStorage = await client.query(
      "INSERT INTO game.storage_locations (asset_owner_id, code, name, storage_type) VALUES ($1, 'ci', 'CI storage', 'warehouse') RETURNING id",
      [testOwner.rows[0].id],
    );
    const testBatch = await client.query(
      `INSERT INTO game.inventory_batches
       (storage_location_id, good_id, quantity, quality, source_type, idempotency_key)
       VALUES ($1, $2, 10, 0.8, 'ci', $3) RETURNING id`,
      [testStorage.rows[0].id, testGood.rows[0].id, "ci-batch-" + Date.now()],
    );
    const batchId = testBatch.rows[0].id;
    const receipt = await client.query(
      "SELECT * FROM game.post_inventory_movement($1, 'receipt', 10, 'ci', NULL, $2)",
      [batchId, "ci-receipt-" + Date.now()],
    );
    assert.equal(receipt.rows[0].applied, true);
    assert.equal(Number(receipt.rows[0].resulting_balance), 10);

    const reserveKey = "ci-reserve-" + Date.now();
    const reserved = await client.query(
      "SELECT * FROM game.reserve_inventory($1, 6, 'ci_test', 'one', $2)",
      [batchId, reserveKey],
    );
    assert.equal(reserved.rows[0].applied, true);
    assert.equal(Number(reserved.rows[0].available_after), 4);
    const duplicateReserve = await client.query(
      "SELECT * FROM game.reserve_inventory($1, 6, 'ci_test', 'one', $2)",
      [batchId, reserveKey],
    );
    assert.equal(duplicateReserve.rows[0].applied, false, "reservation retry is idempotent");

    await expectSqlState(client, "23514",
      "SELECT * FROM game.reserve_inventory($1, 5, 'ci_test', 'two', $2)",
      [batchId, "ci-over-reserve-" + Date.now()],
    );
    await expectSqlState(client, "23514",
      "SELECT * FROM game.post_inventory_movement($1, 'consumption', -5, 'ci', NULL, $2)",
      [batchId, "ci-over-consume-" + Date.now()],
    );

    const consumed = await client.query(
      "SELECT * FROM game.resolve_inventory_reservation($1, 'consume', $2)",
      [reserved.rows[0].reservation_id, "ci-consume-" + Date.now()],
    );
    assert.equal(consumed.rows[0].status, "consumed");
    assert.equal(Number(consumed.rows[0].resulting_balance), 4);
    const duplicateConsumption = await client.query(
      "SELECT * FROM game.resolve_inventory_reservation($1, 'consume', $2)",
      [reserved.rows[0].reservation_id, "ci-consume-retry-" + Date.now()],
    );
    assert.equal(duplicateConsumption.rows[0].applied, false, "reservation cannot be consumed twice");

    const walletOne = await client.query(
      "INSERT INTO game.financial_accounts (world_id, account_type, player_id) VALUES ($1, 'player_wallet', $2) RETURNING id",
      [world, player1],
    );
    const walletTwo = await client.query(
      "INSERT INTO game.financial_accounts (world_id, account_type, player_id) VALUES ($1, 'player_wallet', $2) RETURNING id",
      [world, player2],
    );
    const issuanceAccount = await client.query(
      "INSERT INTO game.financial_accounts (world_id, account_type, system_code) VALUES ($1, 'system', 'ci_issuance') RETURNING id",
      [world],
    );
    const grant = await client.query(
      "INSERT INTO game.financial_transactions (world_id, transaction_type, idempotency_key, request_fingerprint, source_type) VALUES ($1, 'system_issuance', $2, $3, 'ci') RETURNING id",
      [world, "ci-grant-" + Date.now(), "ci-grant-fingerprint"],
    );
    await client.query(
      "INSERT INTO game.financial_postings (transaction_id, account_id, side, amount) VALUES ($1, $2, 'debit', 1000), ($1, $3, 'credit', 1000)",
      [grant.rows[0].id, issuanceAccount.rows[0].id, walletOne.rows[0].id],
    );
    await client.query(
      "UPDATE game.financial_transactions SET status = 'posted', posted_at = now() WHERE id = $1",
      [grant.rows[0].id],
    );
    const transferKey = "ci-transfer-" + Date.now();
    const transfer = await client.query(
      "SELECT * FROM game.transfer_player_silver($1, $2, 600, $3, $4, 'ci-transfer-fingerprint', 'CI transfer')",
      [walletOne.rows[0].id, walletTwo.rows[0].id, player1, transferKey],
    );
    assert.equal(transfer.rows[0].applied, true);
    assert.equal(Number(transfer.rows[0].sender_balance), 400);
    assert.equal(Number(transfer.rows[0].recipient_balance), 600);
    const duplicateTransfer = await client.query(
      "SELECT * FROM game.transfer_player_silver($1, $2, 600, $3, $4, 'ci-transfer-fingerprint', 'CI transfer retry')",
      [walletOne.rows[0].id, walletTwo.rows[0].id, player1, transferKey],
    );
    assert.equal(duplicateTransfer.rows[0].applied, false, "financial transfer retry is idempotent");
    await expectSqlState(client, "23505",
      "SELECT * FROM game.transfer_player_silver($1, $2, 600, $3, $4, 'different-fingerprint', 'invalid retry')",
      [walletOne.rows[0].id, walletTwo.rows[0].id, player1, transferKey],
    );
    await expectSqlState(client, "23514",
      "SELECT * FROM game.transfer_player_silver($1, $2, 500, $3, $4, 'ci-overdraft-fingerprint', 'overdraft')",
      [walletOne.rows[0].id, walletTwo.rows[0].id, player1, "ci-overdraft-" + Date.now()],
    );
    await expectSqlState(client, "55000",
      "UPDATE game.financial_transactions SET description = 'tampered' WHERE id = $1",
      [transfer.rows[0].transaction_id],
    );
    await expectSqlState(client, "55000",
      "INSERT INTO game.financial_postings (transaction_id, account_id, side, amount) VALUES ($1, $2, 'debit', 1)",
      [transfer.rows[0].transaction_id, walletOne.rows[0].id],
    );
    await expectSqlState(client, "55000",
      "UPDATE game.financial_accounts SET player_id = $2 WHERE id = $1",
      [walletOne.rows[0].id, player2],
    );

    const fundsReservationKey = "ci-funds-reserve-" + Date.now();
    const fundsReservation = await client.query(
      "SELECT * FROM game.reserve_player_silver($1, $2, 250, 'ci_market_buy', 'order-one', $3, 'ci-funds-reserve-fingerprint')",
      [walletOne.rows[0].id, player1, fundsReservationKey],
    );
    assert.equal(fundsReservation.rows[0].applied, true);
    assert.equal(Number(fundsReservation.rows[0].available_after), 150);
    const duplicateFundsReservation = await client.query(
      "SELECT * FROM game.reserve_player_silver($1, $2, 250, 'ci_market_buy', 'order-one', $3, 'ci-funds-reserve-fingerprint')",
      [walletOne.rows[0].id, player1, fundsReservationKey],
    );
    assert.equal(duplicateFundsReservation.rows[0].applied, false, "financial reservation retry is idempotent");
    await expectSqlState(client, "23514",
      "SELECT * FROM game.transfer_player_silver($1, $2, 200, $3, $4, 'ci-reserved-overdraft', 'must preserve reserved funds')",
      [walletOne.rows[0].id, walletTwo.rows[0].id, player1, "ci-reserved-overdraft-" + Date.now()],
    );
    const reservedSpend = await client.query(
      "INSERT INTO game.financial_transactions (world_id, transaction_type, idempotency_key, request_fingerprint, source_type) VALUES ($1, 'purchase', $2, $3, 'ci_market') RETURNING id",
      [world, "ci-reserved-spend-" + Date.now(), "ci-reserved-spend-fingerprint"],
    );
    await client.query(
      "INSERT INTO game.financial_postings (transaction_id, account_id, side, amount) VALUES ($1, $2, 'debit', 100), ($1, $3, 'credit', 100)",
      [reservedSpend.rows[0].id, walletOne.rows[0].id, walletTwo.rows[0].id],
    );
    await client.query(
      "UPDATE game.financial_transactions SET status = 'posted', posted_at = now() WHERE id = $1",
      [reservedSpend.rows[0].id],
    );
    const consumedFunds = await client.query(
      "SELECT * FROM game.consume_financial_reservation($1, $2, 100)",
      [fundsReservation.rows[0].reservation_id, reservedSpend.rows[0].id],
    );
    assert.equal(consumedFunds.rows[0].applied, true);
    assert.equal(Number(consumedFunds.rows[0].remaining_amount), 150);
    const duplicateFundsConsumption = await client.query(
      "SELECT * FROM game.consume_financial_reservation($1, $2, 100)",
      [fundsReservation.rows[0].reservation_id, reservedSpend.rows[0].id],
    );
    assert.equal(duplicateFundsConsumption.rows[0].applied, false, "reservation consumption retry is idempotent");
    await expectSqlState(client, "23505",
      "SELECT * FROM game.consume_financial_reservation($1, $2, 90)",
      [fundsReservation.rows[0].reservation_id, reservedSpend.rows[0].id],
    );
    const partialReleaseKey = "ci-funds-partial-release-" + Date.now();
    const partialReleasedFunds = await client.query(
      "SELECT * FROM game.release_financial_reservation_amount($1, 50, $2)",
      [fundsReservation.rows[0].reservation_id, partialReleaseKey],
    );
    assert.equal(partialReleasedFunds.rows[0].applied, true);
    assert.equal(Number(partialReleasedFunds.rows[0].remaining_amount), 100);
    const duplicatePartialRelease = await client.query(
      "SELECT * FROM game.release_financial_reservation_amount($1, 50, $2)",
      [fundsReservation.rows[0].reservation_id, partialReleaseKey],
    );
    assert.equal(duplicatePartialRelease.rows[0].applied, false, "partial financial release retry is idempotent");
    await expectSqlState(client, "23505",
      "SELECT * FROM game.release_financial_reservation_amount($1, 40, $2)",
      [fundsReservation.rows[0].reservation_id, partialReleaseKey],
    );
    const releasedFunds = await client.query(
      "SELECT * FROM game.release_financial_reservation($1)",
      [fundsReservation.rows[0].reservation_id],
    );
    assert.equal(releasedFunds.rows[0].applied, true);
    assert.equal(Number(releasedFunds.rows[0].released_amount), 100);
    const retryReleaseFunds = await client.query(
      "SELECT * FROM game.release_financial_reservation($1)",
      [fundsReservation.rows[0].reservation_id],
    );
    assert.equal(retryReleaseFunds.rows[0].applied, false, "financial reservation release is idempotent");
    await expectSqlState(client, "55000",
      "UPDATE game.financial_account_reservations SET amount = 999 WHERE id = $1",
      [fundsReservation.rows[0].reservation_id],
    );

    const initialized = await client.query(
      "SELECT game.initialize_world_clock($1, 21600) AS initialized",
      [world],
    );
    await expectSqlState(client, "55000",
      "UPDATE game.world_time_configs SET change_reason = 'tamper' WHERE world_id = $1 AND version = 1",
      [world],
    );
    assert.equal(initialized.rows[0].initialized, true, "new world clock initializes once");
    const duplicateInitialization = await client.query(
      "SELECT game.initialize_world_clock($1, 21600) AS initialized",
      [world],
    );
    assert.equal(duplicateInitialization.rows[0].initialized, false, "world clock cannot be initialized twice");

    // Exercise real market order placement with funded wallets and reserved stock.
    await client.query(
      "INSERT INTO game.player_world_memberships (world_id, player_id, settlement_id) VALUES ($1, $2, $3)",
      [world, player2, settlement2],
    );
    const secondGrant = await client.query(
      "INSERT INTO game.financial_transactions (world_id, transaction_type, idempotency_key, request_fingerprint, source_type) VALUES ($1, 'system_issuance', $2, $3, 'ci') RETURNING id",
      [world, "ci-market-grant-" + Date.now(), "ci-market-grant-fingerprint"],
    );
    await client.query(
      "INSERT INTO game.financial_postings (transaction_id, account_id, side, amount) VALUES ($1, $2, 'debit', 500), ($1, $3, 'credit', 500)",
      [secondGrant.rows[0].id, issuanceAccount.rows[0].id, walletTwo.rows[0].id],
    );
    await client.query(
      "UPDATE game.financial_transactions SET status = 'posted', posted_at = now() WHERE id = $1",
      [secondGrant.rows[0].id],
    );

    const buyKey = "ci-market-buy-" + Date.now();
    const buyFingerprint = "b".repeat(64);
    const buyOrder = await client.query(
      "SELECT * FROM game.place_market_order($1, $2, $3, 'buy', 100, 2, 'gtc', $4, $5)",
      [player2, world, testGood.rows[0].id, buyKey, buyFingerprint],
    );
    assert.equal(buyOrder.rows[0].applied, true, "buy order is created with full silver reservation");
    const buyReservation = await client.query(
      "SELECT remaining_amount FROM game.financial_account_reservations WHERE id = (SELECT financial_reservation_id FROM game.market_orders WHERE id = $1)",
      [buyOrder.rows[0].order_id],
    );
    assert.equal(Number(buyReservation.rows[0].remaining_amount), 200);
    const buyRetry = await client.query(
      "SELECT * FROM game.place_market_order($1, $2, $3, 'buy', 100, 2, 'gtc', $4, $5)",
      [player2, world, testGood.rows[0].id, buyKey, buyFingerprint],
    );
    assert.equal(buyRetry.rows[0].applied, false, "buy order retry is idempotent");
    await expectSqlState(client, "23505",
      "SELECT * FROM game.place_market_order($1, $2, $3, 'buy', 100, 2, 'gtc', $4, $5)",
      [player2, world, testGood.rows[0].id, buyKey, "c".repeat(64)],
    );
    await expectSqlState(client, "23514",
      "SELECT * FROM game.place_market_order($1, $2, $3, 'buy', 1000, 1, 'gtc', $4, $5)",
      [player2, world, testGood.rows[0].id, "ci-market-buy-insufficient-" + Date.now(), "d".repeat(64)],
    );

    const sellKey = "ci-market-sell-" + Date.now();
    const sellFingerprint = "e".repeat(64);
    const sellOrder = await client.query(
      "SELECT * FROM game.place_market_order($1, $2, $3, 'sell', 10, 2, 'gtc', $4, $5)",
      [player1, world, testGood.rows[0].id, sellKey, sellFingerprint],
    );
    assert.equal(sellOrder.rows[0].applied, true, "sell order is created with full multi-batch-capable inventory reservation");
    const sellReservation = await client.query(
      "SELECT COALESCE(sum(remaining_quantity), 0)::numeric AS quantity FROM game.market_order_inventory_reservations WHERE order_id = $1",
      [sellOrder.rows[0].order_id],
    );
    assert.equal(Number(sellReservation.rows[0].quantity), 2);
    const sellRetry = await client.query(
      "SELECT * FROM game.place_market_order($1, $2, $3, 'sell', 10, 2, 'gtc', $4, $5)",
      [player1, world, testGood.rows[0].id, sellKey, sellFingerprint],
    );
    assert.equal(sellRetry.rows[0].applied, false, "sell order retry is idempotent");
    await expectSqlState(client, "23514",
      "SELECT * FROM game.place_market_order($1, $2, $3, 'sell', 10, 3, 'gtc', $4, $5)",
      [player1, world, testGood.rows[0].id, "ci-market-sell-insufficient-" + Date.now(), "f".repeat(64)],
    );

    const paused = await client.query(
      "SELECT * FROM game.reconfigure_world_clock($1, 21600, true, NULL, 'CI pause test')",
      [world],
    );
    const pausedTick = await client.query(
      "SELECT game.current_world_tick($1, clock_timestamp() + interval '3 hours') AS tick",
      [world],
    );
    assert.equal(Number(pausedTick.rows[0].tick), Number(paused.rows[0].preserved_game_tick), "paused world time remains frozen");

    await client.query(
      "SELECT * FROM game.reconfigure_world_clock($1, 21600, false, NULL, 'CI resume test')",
      [world],
    );
    const resumedTick = await client.query(
      "SELECT game.current_world_tick($1, clock_timestamp() + interval '3 hours') AS tick",
      [world],
    );
    assert.equal(
      Number(resumedTick.rows[0].tick) - Number(paused.rows[0].preserved_game_tick),
      720,
      "resumed clock advances at configured rate without a discontinuity",
    );
    const clock = await client.query(
      "SELECT game.current_world_tick($1) AS tick",
      [world],
    );

    // Production start reserves inputs and workers; cancellation releases both.
    const outputGood = await client.query(
      "INSERT INTO game.goods_catalog (code, name, category, unit_code, status) VALUES ($1, 'CI production output', 'test', 'unit', 'available') RETURNING id",
      ["ci-production-output-" + Date.now()],
    );
    const recipe = await client.query(
      `INSERT INTO game.production_recipes
       (code, version, name, building_type_id, workers_required, duration_ticks, status)
       VALUES ($1, 1, 'CI production recipe', $2, 3, 10, 'active') RETURNING id`,
      ["ci-production-recipe-" + Date.now(), buildingType.rows[0].id],
    );
    await client.query(
      "INSERT INTO game.production_recipe_inputs (recipe_id, good_id, quantity) VALUES ($1, $2, 3)",
      [recipe.rows[0].id, testGood.rows[0].id],
    );
    await client.query(
      "INSERT INTO game.production_recipe_outputs (recipe_id, good_id, quantity) VALUES ($1, $2, 2)",
      [recipe.rows[0].id, outputGood.rows[0].id],
    );

    const firstCycle = await client.query(
      "SELECT * FROM game.start_production_cycle($1, $2, $3, $4)",
      [settlement1, (await client.query("SELECT id FROM game.settlement_buildings WHERE settlement_id = $1 AND building_type_id = $2", [settlement1, buildingType.rows[0].id])).rows[0].id, recipe.rows[0].id, "ci-production-cancel-" + Date.now()],
    );
    assert.equal(firstCycle.rows[0].status, "running");
    assert.equal(firstCycle.rows[0].applied, true);
    const reservedDuringCycle = await client.query(
      "SELECT game.inventory_batch_balance($1) - game.inventory_batch_reserved($1) AS available FROM game.inventory_batches WHERE id = $2",
      [batchId, batchId],
    );
    assert.equal(Number(reservedDuringCycle.rows[0].available), 1, "production start reserves required input stock");
    const workersDuringCycle = await client.query(
      "SELECT assigned_workers, available_workforce FROM game.settlement_population WHERE settlement_id = $1",
      [settlement1],
    );
    assert.equal(workersDuringCycle.rows[0].assigned_workers, 5);
    assert.equal(workersDuringCycle.rows[0].available_workforce, 1);

    const cancelledCycle = await client.query(
      "SELECT * FROM game.cancel_production_cycle($1, 'CI cancellation')",
      [firstCycle.rows[0].cycle_id],
    );
    assert.equal(cancelledCycle.rows[0].status, "cancelled");
    const workersAfterCancel = await client.query(
      "SELECT assigned_workers, available_workforce FROM game.settlement_population WHERE settlement_id = $1",
      [settlement1],
    );
    assert.equal(workersAfterCancel.rows[0].assigned_workers, 2, "cancellation releases allocated workers");
    assert.equal(workersAfterCancel.rows[0].available_workforce, 4);
    assert.equal(Number((await client.query(
      "SELECT game.inventory_batch_balance($1) AS balance FROM game.inventory_batches WHERE id = $2",
      [batchId, batchId],
    )).rows[0].balance), 4, "cancellation releases input reservations without consuming stock");

    const secondCycle = await client.query(
      "SELECT * FROM game.start_production_cycle($1, $2, $3, $4)",
      [settlement1, (await client.query("SELECT id FROM game.settlement_buildings WHERE settlement_id = $1 AND building_type_id = $2", [settlement1, buildingType.rows[0].id])).rows[0].id, recipe.rows[0].id, "ci-production-complete-" + Date.now()],
    );
    // Accelerate only this isolated CI world so the due-game-tick guard is
    // exercised without violating the production cycle's positive-duration invariant.
    await client.query(
      "SELECT * FROM game.reconfigure_world_clock($1, 0.001, false, NULL, 'CI accelerated production completion')",
      [world],
    );
    const completedCycle = await client.query(
      "SELECT * FROM game.complete_production_cycle($1)",
      [secondCycle.rows[0].cycle_id],
    );
    assert.equal(completedCycle.rows[0].status, "completed");
    assert.equal(completedCycle.rows[0].applied, true);
    // The test invokes completion directly rather than through the worker, so
    // neutralize its queued job before the independent scheduler assertion.
    await client.query(
      "UPDATE game.scheduled_jobs SET status = 'cancelled', updated_at = clock_timestamp() WHERE id = (SELECT scheduled_job_id FROM game.production_cycles WHERE id = $1)",
      [secondCycle.rows[0].cycle_id],
    );
    const duplicateCycleCompletion = await client.query(
      "SELECT * FROM game.complete_production_cycle($1)",
      [secondCycle.rows[0].cycle_id],
    );
    assert.equal(duplicateCycleCompletion.rows[0].applied, false, "production completion is idempotent");
    const remainingInput = await client.query(
      "SELECT game.inventory_batch_balance($1) AS balance FROM game.inventory_batches WHERE id = $2",
      [batchId, batchId],
    );
    assert.equal(Number(remainingInput.rows[0].balance), 1, "production consumes exactly the reserved input quantity");
    const producedOutput = await client.query(
      "SELECT COALESCE(SUM(game.inventory_batch_balance(batch.id)), 0) AS quantity FROM game.production_cycle_outputs output JOIN game.inventory_batches batch ON batch.id = output.batch_id WHERE output.cycle_id = $1",
      [secondCycle.rows[0].cycle_id],
    );
    assert.equal(Number(producedOutput.rows[0].quantity), 2, "production creates the configured output quantity");
    const workersAfterCompletion = await client.query(
      "SELECT assigned_workers, available_workforce FROM game.settlement_population WHERE settlement_id = $1",
      [settlement1],
    );
    assert.equal(workersAfterCompletion.rows[0].assigned_workers, 2, "completion releases allocated workers");
    assert.equal(workersAfterCompletion.rows[0].available_workforce, 4);

    // Partial inventory reservation consumption must preserve the unfilled hold.
    const partialBatch = (await client.query(
      "INSERT INTO game.inventory_batches (storage_location_id, good_id, quantity, quality, source_type, idempotency_key) SELECT storage_location_id, good_id, 2, 0.8, 'ci_partial_reservation', $2 FROM game.inventory_batches WHERE id = $1 RETURNING id",
      [batchId, "ci-partial-batch-" + Date.now()],
    )).rows[0].id;
    await client.query(
      "INSERT INTO game.inventory_movements (batch_id, movement_type, quantity_delta, source_type, source_id, idempotency_key) VALUES ($1, 'receipt', 2, 'ci', 'partial-reservation-fixture', $2)",
      [partialBatch, "ci-partial-receipt-" + Date.now()],
    );
    const partialReservation = await client.query(
      "SELECT * FROM game.reserve_inventory($1, 1.5, 'ci_market_sell', 'partial-order', $2)",
      [partialBatch, "ci-partial-reserve-" + Date.now()],
    );
    assert.equal(partialReservation.rows[0].applied, true);
    assert.equal(Number(partialReservation.rows[0].available_after), 0.5);
    const partialConsumptionKey = "ci-partial-consume-" + Date.now();
    const firstPartialConsumption = await client.query(
      "SELECT * FROM game.consume_inventory_reservation_quantity($1, 0.5, $2)",
      [partialReservation.rows[0].reservation_id, partialConsumptionKey],
    );
    assert.equal(firstPartialConsumption.rows[0].applied, true);
    assert.equal(Number(firstPartialConsumption.rows[0].remaining_quantity), 1);
    const duplicatePartialConsumption = await client.query(
      "SELECT * FROM game.consume_inventory_reservation_quantity($1, 0.5, $2)",
      [partialReservation.rows[0].reservation_id, partialConsumptionKey],
    );
    assert.equal(duplicatePartialConsumption.rows[0].applied, false, "partial inventory consumption retry is idempotent");
    assert.equal(Number(duplicatePartialConsumption.rows[0].remaining_quantity), 1);
    await expectSqlState(client, "23505",
      "SELECT * FROM game.consume_inventory_reservation_quantity($1, 0.4, $2)",
      [partialReservation.rows[0].reservation_id, partialConsumptionKey],
    );
    const secondPartialConsumption = await client.query(
      "SELECT * FROM game.consume_inventory_reservation_quantity($1, 0.5, $2)",
      [partialReservation.rows[0].reservation_id, "ci-partial-consume-second-" + Date.now()],
    );
    assert.equal(secondPartialConsumption.rows[0].applied, true);
    assert.equal(Number(secondPartialConsumption.rows[0].remaining_quantity), 0.5);
    const releasedPartialReservation = await client.query(
      "SELECT * FROM game.resolve_inventory_reservation($1, 'release', $2)",
      [partialReservation.rows[0].reservation_id, "ci-partial-release-" + Date.now()],
    );
    assert.equal(releasedPartialReservation.rows[0].status, "released");
    assert.equal(releasedPartialReservation.rows[0].applied, true);
    assert.equal(
      Number((await client.query("SELECT game.inventory_batch_reserved($1) AS reserved", [partialBatch])).rows[0].reserved),
      0,
      "partial reservation release frees only the remaining hold",
    );

    // Reserved goods transfer between settlement-owned stores with provenance intact.
    const buyerOwner = (await client.query(
      "INSERT INTO game.asset_owners (owner_type, settlement_id) VALUES ('settlement', $1) RETURNING id",
      [settlement2],
    )).rows[0].id;
    const buyerStorage = (await client.query(
      "INSERT INTO game.storage_locations (asset_owner_id, code, name, storage_type) VALUES ($1, 'ci-market-store', 'CI Market Store', 'warehouse') RETURNING id",
      [buyerOwner],
    )).rows[0].id;
    const transferReservation = await client.query(
      "SELECT * FROM game.reserve_inventory($1, 0.75, 'market_sell', 'ci-market-order', $2)",
      [partialBatch, "ci-market-reserve-" + Date.now()],
    );
    assert.equal(transferReservation.rows[0].applied, true);
    const marketTransferKey = "ci-market-transfer-" + Date.now();
    const transferred = await client.query(
      "SELECT * FROM game.transfer_reserved_inventory($1, 0.75, $2, $3)",
      [transferReservation.rows[0].reservation_id, buyerStorage, marketTransferKey],
    );
    assert.equal(transferred.rows[0].applied, true);
    const duplicateMarketTransfer = await client.query(
      "SELECT * FROM game.transfer_reserved_inventory($1, 0.75, $2, $3)",
      [transferReservation.rows[0].reservation_id, buyerStorage, marketTransferKey],
    );
    assert.equal(duplicateMarketTransfer.rows[0].applied, false, "inventory transfer retry is idempotent");
    assert.equal(duplicateMarketTransfer.rows[0].destination_batch_id, transferred.rows[0].destination_batch_id);
    await expectSqlState(client, "23505",
      "SELECT * FROM game.transfer_reserved_inventory($1, 0.5, $2, $3)",
      [transferReservation.rows[0].reservation_id, buyerStorage, marketTransferKey],
    );
    assert.equal(
      Number((await client.query("SELECT game.inventory_batch_balance($1) AS balance", [partialBatch])).rows[0].balance),
      0.25,
      "seller batch is debited by the transferred quantity",
    );
    assert.equal(
      Number((await client.query("SELECT game.inventory_batch_balance($1) AS balance", [transferred.rows[0].destination_batch_id])).rows[0].balance),
      0.75,
      "buyer receives a traceable batch with the transferred quantity",
    );
    const transferredBatch = await client.query(
      "SELECT good_id, quality, produced_tick, expires_tick, source_type FROM game.inventory_batches WHERE id = $1",
      [transferred.rows[0].destination_batch_id],
    );
    const sourceBatchMetadata = await client.query(
      "SELECT good_id, quality, produced_tick, expires_tick FROM game.inventory_batches WHERE id = $1",
      [partialBatch],
    );
    assert.deepEqual(transferredBatch.rows[0], {
      ...sourceBatchMetadata.rows[0],
      source_type: "market_transfer",
    }, "transferred batch preserves good, quality and lifecycle metadata");
    await expectSqlState(client, "55000",
      "UPDATE game.inventory_transfers SET quantity = 0.5 WHERE id = $1",
      [transferred.rows[0].transfer_id],
    );

    await client.query(
      "INSERT INTO game.scheduled_jobs (world_id, job_type, payload, due_game_tick, idempotency_key) VALUES ($1, 'ci.verify', '{}'::jsonb, $2, $3)",
      [world, Number(clock.rows[0].tick), "ci-job-" + Date.now()],
    );
    const claimed = await client.query(
      "SELECT * FROM game.claim_scheduled_jobs('ci-worker-a', 10, 60)",
    );
    assert.equal(claimed.rowCount, 1, "due job is claimed");
    const renewed = await client.query(
      "SELECT game.renew_scheduled_job_lease($1, 'ci-worker-a', 60) AS renewed",
      [claimed.rows[0].id],
    );
    assert.equal(renewed.rows[0].renewed, true, "active lease owner can renew lease");
    const wrongOwnerRenewal = await client.query(
      "SELECT game.renew_scheduled_job_lease($1, 'ci-worker-b', 60) AS renewed",
      [claimed.rows[0].id],
    );
    assert.equal(wrongOwnerRenewal.rows[0].renewed, false, "other workers cannot renew lease");
    const secondClaim = await client.query(
      "SELECT * FROM game.claim_scheduled_jobs('ci-worker-b', 10, 60)",
    );
    assert.equal(secondClaim.rowCount, 0, "leased job cannot be claimed by another worker");

    const completed = await client.query(
      "SELECT game.complete_scheduled_job($1, 'ci-worker-a') AS ok",
      [claimed.rows[0].id],
    );
    assert.equal(completed.rows[0].ok, true, "lease owner can complete job");
    const duplicateCompletion = await client.query(
      "SELECT game.complete_scheduled_job($1, 'ci-worker-a') AS ok",
      [claimed.rows[0].id],
    );
    assert.equal(duplicateCompletion.rows[0].ok, false, "completed job cannot be completed twice");

    await client.query("ROLLBACK");

    // Exercise true concurrency with two independent PostgreSQL sessions.
    // Two 700-coin debits race against one 1,000-coin wallet: exactly one may win.
    const raceWorld = (await client.query(
      "INSERT INTO game.worlds (slug, name) VALUES ($1, $2) RETURNING id",
      ["ci-race-world-" + Date.now(), "CI Concurrent Ledger World"],
    )).rows[0].id;
    const racePlayers = await client.query(
      "INSERT INTO game.players DEFAULT VALUES RETURNING id",
    );
    const racePlayerA = racePlayers.rows[0].id;
    const racePlayerB = (await client.query(
      "INSERT INTO game.players DEFAULT VALUES RETURNING id",
    )).rows[0].id;
    const racePlayerC = (await client.query(
      "INSERT INTO game.players DEFAULT VALUES RETURNING id",
    )).rows[0].id;
    const raceWalletA = (await client.query(
      "INSERT INTO game.financial_accounts (world_id, account_type, player_id) VALUES ($1, 'player_wallet', $2) RETURNING id",
      [raceWorld, racePlayerA],
    )).rows[0].id;
    const raceWalletB = (await client.query(
      "INSERT INTO game.financial_accounts (world_id, account_type, player_id) VALUES ($1, 'player_wallet', $2) RETURNING id",
      [raceWorld, racePlayerB],
    )).rows[0].id;
    const raceWalletC = (await client.query(
      "INSERT INTO game.financial_accounts (world_id, account_type, player_id) VALUES ($1, 'player_wallet', $2) RETURNING id",
      [raceWorld, racePlayerC],
    )).rows[0].id;
    const raceIssuance = (await client.query(
      "INSERT INTO game.financial_accounts (world_id, account_type, system_code) VALUES ($1, 'system', 'ci_race_issuance') RETURNING id",
      [raceWorld],
    )).rows[0].id;
    const raceGrant = (await client.query(
      "INSERT INTO game.financial_transactions (world_id, transaction_type, idempotency_key, request_fingerprint, source_type) VALUES ($1, 'system_issuance', $2, $3, 'ci_race') RETURNING id",
      [raceWorld, "ci-race-grant-" + Date.now(), "ci-race-grant-fingerprint"],
    )).rows[0].id;
    await client.query(
      "INSERT INTO game.financial_postings (transaction_id, account_id, side, amount) VALUES ($1, $2, 'debit', 1000), ($1, $3, 'credit', 1000)",
      [raceGrant, raceIssuance, raceWalletA],
    );
    await client.query(
      "UPDATE game.financial_transactions SET status = 'posted', posted_at = now() WHERE id = $1",
      [raceGrant],
    );

    const raceKey = "ci-race-" + Date.now();
    const attempts = await Promise.allSettled([
      pool.query(
        "SELECT * FROM game.transfer_player_silver($1, $2, 700, $3, $4, 'race-fingerprint-a', 'concurrent debit A')",
        [raceWalletA, raceWalletB, racePlayerA, raceKey + "-a"],
      ),
      pool.query(
        "SELECT * FROM game.transfer_player_silver($1, $2, 700, $3, $4, 'race-fingerprint-b', 'concurrent debit B')",
        [raceWalletA, raceWalletC, racePlayerA, raceKey + "-b"],
      ),
    ]);
    const raceSuccesses = attempts.filter((result) => result.status === "fulfilled");
    const raceFailures = attempts.filter((result) => result.status === "rejected");
    assert.equal(raceSuccesses.length, 1, "only one concurrent debit can spend the 1,000-coin balance");
    assert.equal(raceFailures.length, 1, "the competing debit must fail");
    assert.equal(raceFailures[0].reason.code, "23514", "the losing debit fails for insufficient funds");
    const raceBalances = await client.query(
      "SELECT account_id, balance FROM game.financial_account_balances WHERE account_id = ANY($1::uuid[])",
      [[raceWalletA, raceWalletB, raceWalletC]],
    );
    const balanceByAccount = new Map(raceBalances.rows.map((row) => [row.account_id, Number(row.balance)]));
    assert.equal(balanceByAccount.get(raceWalletA), 300, "source wallet cannot be overspent under concurrency");
    assert.equal(
      [balanceByAccount.get(raceWalletB), balanceByAccount.get(raceWalletC)].filter((balance) => balance === 700).length,
      1,
      "exactly one recipient receives the concurrent transfer",
    );

    process.stdout.write("Database verification passed: ownership, identity and session-token uniqueness; immutable clock history; pause/resume continuity; durable job lease renewal; competing claim rejection; idempotent completion; inventory invariants; double-entry ledger; idempotent transfers; reservation-aware available silver; partial reservation consumption and release; idempotent partial financial hold release; concurrent overspend protection; staffed production reservation, cancellation and offline completion.\n");
  } catch (error) {
    try { await client.query("ROLLBACK"); } catch {}
    throw error;
  } finally {
    client.release();
    await pool.end();
  }
}

main().catch((error) => {
  process.stderr.write(String(error.stack || error) + "\n");
  process.exitCode = 1;
});
