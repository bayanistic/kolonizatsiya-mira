import { Injectable, ServiceUnavailableException } from "@nestjs/common";
import type { PoolClient } from "pg";

interface PopulationProfile {
  total: number;
  workforce_total: number;
  housing_capacity: number;
}

interface BuildingProfileItem {
  code: string;
  level?: number;
  status?: "planned" | "constructing" | "active";
}

interface InventoryProfileItem {
  code: string;
  quantity: number;
  quality: number;
  produced_tick?: number | null;
  expires_tick?: number | null;
  storage_code?: string;
}

interface StartProfile {
  id: string;
  version: number;
  population: PopulationProfile;
  buildings: BuildingProfileItem[];
  inventory: InventoryProfileItem[];
  starting_currency: string;
}

@Injectable()
export class SettlementInitializationService {
  async initialize(client: PoolClient, settlementId: string): Promise<void> {
    const existing = await client.query(
      "SELECT settlement_id FROM game.settlement_initializations WHERE settlement_id = $1",
      [settlementId],
    );
    if (existing.rowCount) return;

    // Use the repository's versioned launch profile unless an operator explicitly selects another one.
    const profileCode = process.env.START_PROFILE_CODE?.trim() || "frontier_v1";

    const profileResult = await client.query<StartProfile>(
      `SELECT id, version, population, buildings, inventory, starting_currency::text
       FROM game.settlement_start_profiles
       WHERE code = $1 AND status = 'active' AND balance_status IN ('simulated', 'approved')
       ORDER BY version DESC
       LIMIT 1
       FOR SHARE`,
      [profileCode],
    );
    const profile = profileResult.rows[0];
    if (!profile) {
      throw new ServiceUnavailableException("No active, balance-verified settlement start profile is available");
    }

    const population = profile.population;
    if (
      !population ||
      !Number.isInteger(population.total) || population.total < 0 ||
      !Number.isInteger(population.workforce_total) || population.workforce_total < 0 ||
      population.workforce_total > population.total ||
      !Number.isInteger(population.housing_capacity) || population.housing_capacity < population.total
    ) {
      throw new Error("Starting profile contains invalid population or housing values");
    }

    await client.query(
      `INSERT INTO game.settlement_population
       (settlement_id, population_total, workforce_total, housing_capacity)
       VALUES ($1, $2, $3, $4)`,
      [settlementId, population.total, population.workforce_total, population.housing_capacity],
    );

    await client.query(
      `INSERT INTO game.population_events
       (settlement_id, event_type, population_delta, workforce_delta, housing_capacity_delta,
        source_type, source_id, idempotency_key, metadata)
       VALUES ($1, 'initialization', $2, $3, $4, 'start_profile', $5, $6, $7::jsonb)`,
      [
        settlementId,
        population.total,
        population.workforce_total,
        population.housing_capacity,
        profile.id,
        `settlement-init:${settlementId}:population`,
        JSON.stringify({ profile_version: profile.version }),
      ],
    );

    const owner = await client.query<{ id: string }>(
      "INSERT INTO game.asset_owners (owner_type, settlement_id) VALUES ('settlement', $1) RETURNING id",
      [settlementId],
    );
    const ownerId = owner.rows[0]?.id;
    if (!ownerId) throw new Error("Settlement asset owner creation returned no row");

    const storageIds = new Map<string, string>();
    const storageCodes = new Set((profile.inventory ?? []).map((item) => item.storage_code ?? "main"));
    if (storageCodes.size === 0) storageCodes.add("main");
    for (const code of storageCodes) {
      const storage = await client.query<{ id: string }>(
        `INSERT INTO game.storage_locations
         (asset_owner_id, code, name, storage_type)
         VALUES ($1, $2, $3, 'warehouse')
         RETURNING id`,
        [ownerId, code, code === "main" ? "Основной склад" : code],
      );
      const storageId = storage.rows[0]?.id;
      if (!storageId) throw new Error("Storage location creation returned no row");
      storageIds.set(code, storageId);
    }

    for (const item of profile.buildings ?? []) {
      const type = await client.query<{ id: string }>(
        "SELECT id FROM game.building_types WHERE code = $1 AND status = 'available' FOR SHARE",
        [item.code],
      );
      const buildingTypeId = type.rows[0]?.id;
      if (!buildingTypeId) throw new Error(`Starting building type is unavailable: ${item.code}`);
      await client.query(
        `INSERT INTO game.settlement_buildings (settlement_id, building_type_id, level, status)
         VALUES ($1, $2, $3, $4)`,
        [settlementId, buildingTypeId, item.level ?? 1, item.status ?? "active"],
      );
    }

    for (const item of profile.inventory ?? []) {
      if (!Number.isFinite(item.quantity) || item.quantity <= 0 ||
          !Number.isFinite(item.quality) || item.quality < 0) {
        throw new Error(`Starting inventory item is invalid: ${item.code}`);
      }
      const good = await client.query<{ id: string; quality_min: string; quality_max: string }>(
        "SELECT id, quality_min::text, quality_max::text FROM game.goods_catalog WHERE code = $1 AND status = 'available' FOR SHARE",
        [item.code],
      );
      const goodRow = good.rows[0];
      if (!goodRow) throw new Error(`Starting good is unavailable: ${item.code}`);
      if (item.quality < Number(goodRow.quality_min) || item.quality > Number(goodRow.quality_max)) {
        throw new Error(`Starting good quality is outside catalog bounds: ${item.code}`);
      }
      const storageId = storageIds.get(item.storage_code ?? "main");
      if (!storageId) throw new Error("Starting inventory references an unknown storage location");
      const batch = await client.query<{ id: string }>(
        `INSERT INTO game.inventory_batches
         (storage_location_id, good_id, quantity, quality, produced_tick, expires_tick,
          source_type, source_id, idempotency_key)
         VALUES ($1, $2, $3, $4, $5, $6, 'start_profile', $7, $8)
         RETURNING id`,
        [
          storageId,
          goodRow.id,
          item.quantity,
          item.quality,
          item.produced_tick ?? null,
          item.expires_tick ?? null,
          profile.id,
          `settlement-init:${settlementId}:good:${item.code}:${item.storage_code ?? "main"}`,
        ],
      );
      const batchId = batch.rows[0]?.id;
      if (!batchId) throw new Error("Starting inventory batch creation returned no row");
      await client.query(
        `INSERT INTO game.inventory_movements
         (batch_id, movement_type, quantity_delta, source_type, source_id, idempotency_key)
         VALUES ($1, 'receipt', $2, 'start_profile', $3, $4)`,
        [
          batchId,
          item.quantity,
          profile.id,
          `settlement-init:${settlementId}:receipt:${item.code}:${item.storage_code ?? "main"}`,
        ],
      );
    }

    // Currency is deliberately not credited until the wallet and monetary ledger
    // are implemented. The profile field remains metadata, not spendable balance.
    if (Number(profile.starting_currency) !== 0) {
      throw new Error("Starting currency cannot be granted before the monetary ledger is implemented");
    }

    await client.query(
      `INSERT INTO game.settlement_initializations
       (settlement_id, profile_id, idempotency_key, result)
       VALUES ($1, $2, $3, $4::jsonb)`,
      [
        settlementId,
        profile.id,
        `settlement-init:${settlementId}:v${profile.version}`,
        JSON.stringify({
          profile_code: profileCode,
          profile_version: profile.version,
          buildings_created: profile.buildings.length,
          inventory_batches_created: profile.inventory.length,
        }),
      ],
    );
  }
}
