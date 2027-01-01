import assert from "node:assert/strict";
import { createHmac, randomInt, randomUUID } from "node:crypto";
import { test } from "node:test";
import { UnauthorizedException } from "@nestjs/common";
import { DatabaseService } from "../src/modules/database/database.service";
import { TelegramAuthService } from "../src/modules/auth/telegram-auth.service";
import { TelegramInitDataService } from "../src/modules/auth/telegram-init-data.service";
import { SettlementInitializationService } from "../src/modules/auth/settlement-initialization.service";
import { FinanceService } from "../src/modules/finance/finance.service";

const enabled = process.env.RUN_DB_INTEGRATION_TESTS === "true" && Boolean(process.env.DATABASE_URL);

function signedInitData(botToken: string, telegramId: number): string {
  const params = new URLSearchParams({
    auth_date: String(Math.floor(Date.now() / 1_000)),
    user: JSON.stringify({ id: telegramId, first_name: "Integration", last_name: "Player" }),
  });
  const dataCheckString = [...params.entries()]
    .sort(([left], [right]) => left < right ? -1 : left > right ? 1 : 0)
    .map(([key, value]) => `${key}=${value}`)
    .join("\n");
  const secretKey = createHmac("sha256", "WebAppData").update(botToken).digest();
  params.set("hash", createHmac("sha256", secretKey).update(dataCheckString).digest("hex"));
  return params.toString();
}

test("Telegram onboarding is idempotent under concurrent requests and sessions can be revoked", {
  skip: !enabled,
}, async () => {
  const botToken = "integration-bot-token";
  process.env.TELEGRAM_BOT_TOKEN = botToken;
  process.env.TELEGRAM_INIT_DATA_MAX_AGE_SECONDS = "3600";
  process.env.PLAYER_SESSION_DAYS = "30";

  const database = new DatabaseService();
  try {
    const slug = `integration-${randomUUID()}`;
    const world = await database.query<{ id: string }>(
      "INSERT INTO game.worlds (slug, name, status) VALUES ($1, 'Integration World', 'active') RETURNING id",
      [slug],
    );
    const worldId = world.rows[0]?.id;
    assert.ok(worldId);
    await database.query("SELECT game.initialize_world_clock($1, 21600)", [worldId]);
    process.env.DEFAULT_WORLD_ID = worldId;

    const profileCode = `integration-start-${randomUUID()}`;
    const buildingCode = `integration-camp-${randomUUID()}`;
    const goodCode = `integration-grain-${randomUUID()}`;
    await database.query(
      "INSERT INTO game.building_types (code, name, category, max_per_settlement, status) VALUES ($1, 'Integration camp shelter', 'camp', 1, 'available')",
      [buildingCode],
    );
    await database.query(
      "INSERT INTO game.goods_catalog (code, name, category, unit_code, status) VALUES ($1, 'Integration grain', 'food', 'kg', 'available')",
      [goodCode],
    );
    await database.query(
      `INSERT INTO game.settlement_start_profiles
       (code, version, status, balance_status, population, buildings, inventory, starting_currency)
       VALUES ($1, 1, 'active', 'simulated', $2::jsonb, $3::jsonb, $4::jsonb, 0)`,
      [
        profileCode,
        JSON.stringify({ total: 10, workforce_total: 6, housing_capacity: 12 }),
        JSON.stringify([{ code: buildingCode, level: 1, status: "active" }]),
        JSON.stringify([{ code: goodCode, quantity: 50, quality: 0.8 }]),
      ],
    );
    process.env.START_PROFILE_CODE = profileCode;

    const telegramId = randomInt(1_000_000, 2_000_000_000);
    const initData = signedInitData(botToken, telegramId);
    const service = new TelegramAuthService(database, new TelegramInitDataService(), new SettlementInitializationService());

    const [first, second] = await Promise.all([
      service.login(initData),
      service.login(initData),
    ]);

    assert.equal(first.playerId, second.playerId);
    assert.equal(first.settlementId, second.settlementId);

    const playerState = await service.getPlayerState(first.playerId);
    assert.equal(playerState.settlementId, first.settlementId);
    assert.equal(playerState.developmentStage, "expedition_camp");

    const initialized = await database.query<{ count: string }>(
      "SELECT count(*)::text AS count FROM game.settlement_initializations WHERE settlement_id = $1",
      [first.settlementId],
    );
    assert.equal(Number(initialized.rows[0]?.count), 1, "starter profile is applied exactly once");

    const population = await database.query<{ population_total: number; available_workforce: number }>(
      "SELECT population_total, available_workforce FROM game.settlement_population WHERE settlement_id = $1",
      [first.settlementId],
    );
    assert.equal(population.rows[0]?.population_total, 10);
    assert.equal(population.rows[0]?.available_workforce, 6);

    const starterStock = await database.query<{ count: string; total: string }>(
      `SELECT count(*)::text AS count, COALESCE(sum(batch.quantity), 0)::text AS total
       FROM game.inventory_batches batch
       JOIN game.storage_locations storage ON storage.id = batch.storage_location_id
       JOIN game.asset_owners owner ON owner.id = storage.asset_owner_id
       WHERE owner.settlement_id = $1`,
      [first.settlementId],
    );
    assert.equal(Number(starterStock.rows[0]?.count), 1);
    assert.equal(Number(starterStock.rows[0]?.total), 50);

    const buildingCount = await database.query<{ count: string }>(
      "SELECT count(*)::text AS count FROM game.settlement_buildings WHERE settlement_id = $1",
      [first.settlementId],
    );
    assert.equal(Number(buildingCount.rows[0]?.count), 1);

    const membershipCount = await database.query<{ count: string }>(
      "SELECT count(*)::text AS count FROM game.player_world_memberships WHERE world_id = $1 AND player_id = $2",
      [worldId, first.playerId],
    );
    assert.equal(Number(membershipCount.rows[0]?.count), 1);

    const walletState = await database.query<{ count: string; balance: string }>(
      `SELECT count(*)::text AS count, COALESCE(max(balance), 0)::text AS balance
       FROM game.financial_account_balances
       WHERE world_id = $1 AND account_type = 'player_wallet' AND player_id = $2`,
      [worldId, first.playerId],
    );
    assert.equal(Number(walletState.rows[0]?.count), 1, "player receives exactly one wallet per world");
    assert.equal(Number(walletState.rows[0]?.balance), 0, "wallet provisioning does not mint starting currency");

    const finance = await new FinanceService(database).getOverview(first.playerId);
    assert.equal(finance.balance, "0", "finance overview exposes the authoritative zero wallet balance");
    assert.deepEqual(finance.transactions, [], "new wallet has no fabricated financial history");

    const firstSession = await service.authenticate(first.sessionToken);
    assert.equal(firstSession.playerId, first.playerId);
    await service.revoke(firstSession.sessionId, first.playerId);
    await assert.rejects(
      () => service.authenticate(first.sessionToken),
      UnauthorizedException,
    );

    const secondSession = await service.authenticate(second.sessionToken);
    assert.equal(secondSession.playerId, second.playerId);
  } finally {
    await database.onModuleDestroy();
  }
});
