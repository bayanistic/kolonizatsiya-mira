import { createHash, randomBytes } from "node:crypto";
import { ForbiddenException, Injectable, ServiceUnavailableException, UnauthorizedException } from "@nestjs/common";
import { DatabaseService } from "../database/database.service";
import { TelegramInitDataService } from "./telegram-init-data.service";
import { SettlementInitializationService } from "./settlement-initialization.service";

export interface AuthenticatedPlayer {
  playerId: string;
  settlementId: string;
  settlementName: string;
  developmentStage: string;
  displayName: string;
  sessionToken: string;
  expiresAt: string;
}

@Injectable()
export class TelegramAuthService {
  constructor(
    private readonly database: DatabaseService,
    private readonly telegramInitData: TelegramInitDataService,
    private readonly settlementInitialization: SettlementInitializationService,
  ) {}

  async login(initData: string): Promise<AuthenticatedPlayer> {
    const telegramUser = this.telegramInitData.verify(initData);
    const worldId = process.env.DEFAULT_WORLD_ID;
    if (!worldId) throw new ServiceUnavailableException("Default game world is not configured");

    const rawToken = randomBytes(32).toString("base64url");
    const tokenHash = createHash("sha256").update(rawToken).digest();
    const sessionDays = Number(process.env.PLAYER_SESSION_DAYS ?? 30);
    if (!Number.isInteger(sessionDays) || sessionDays < 1 || sessionDays > 90) {
      throw new Error("PLAYER_SESSION_DAYS must be an integer between 1 and 90");
    }

    return this.database.transaction(async (client) => {
      await client.query(
        "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))",
        [`telegram:${telegramUser.id}`],
      );

      const identity = await client.query<{
        player_id: string;
        display_name: string | null;
        player_status: string;
      }>(
        `SELECT player.id AS player_id, player.display_name, player.status AS player_status
         FROM game.player_identities identity
         JOIN game.players player ON player.id = identity.player_id
         WHERE identity.provider = 'telegram' AND identity.provider_subject = $1
         FOR UPDATE OF player`,
        [String(telegramUser.id)],
      );

      let playerId: string;
      let displayName: string;
      const existing = identity.rows[0];
      if (existing) {
        if (existing.player_status !== "active") {
          throw new ForbiddenException("This player account is not active");
        }
        playerId = existing.player_id;
        displayName = existing.display_name ?? telegramUser.first_name;
      } else {
        displayName = [telegramUser.first_name, telegramUser.last_name]
          .filter(Boolean)
          .join(" ")
          .trim()
          .slice(0, 120);
        const created = await client.query<{ id: string }>(
          "INSERT INTO game.players (display_name) VALUES ($1) RETURNING id",
          [displayName],
        );
        const createdPlayer = created.rows[0];
        if (!createdPlayer) throw new Error("Player creation returned no row");
        playerId = createdPlayer.id;
        await client.query(
          "INSERT INTO game.player_identities (player_id, provider, provider_subject) VALUES ($1, 'telegram', $2)",
          [playerId, String(telegramUser.id)],
        );
      }

      const world = await client.query<{ status: string }>(
        "SELECT status FROM game.worlds WHERE id = $1 FOR SHARE",
        [worldId],
      );
      if (world.rows[0]?.status !== "active") {
        throw new ServiceUnavailableException("The configured game world is not active");
      }

      const membership = await client.query<{ settlement_id: string }>(
        "SELECT settlement_id FROM game.player_world_memberships WHERE world_id = $1 AND player_id = $2 FOR UPDATE",
        [worldId, playerId],
      );
      let settlementId = membership.rows[0]?.settlement_id;
      if (!settlementId) {
        const settlement = await client.query<{ id: string }>(
          "INSERT INTO game.settlements (world_id, name) VALUES ($1, 'Новое владение') RETURNING id",
          [worldId],
        );
        const createdSettlement = settlement.rows[0];
        if (!createdSettlement) throw new Error("Settlement creation returned no row");
        settlementId = createdSettlement.id;
        await client.query(
          "INSERT INTO game.player_world_memberships (world_id, player_id, settlement_id) VALUES ($1, $2, $3)",
          [worldId, playerId, settlementId],
        );
      }

      // Every player receives exactly one silver wallet per world.
      // Creating the account does not mint currency; the opening balance remains zero.
      await client.query(
        `INSERT INTO game.financial_accounts (world_id, account_type, player_id)
         VALUES ($1, 'player_wallet', $2)
         ON CONFLICT DO NOTHING`,
        [worldId, playerId],
      );
      const wallet = await client.query<{ id: string }>(
        `SELECT id FROM game.financial_accounts
         WHERE world_id = $1 AND account_type = 'player_wallet' AND player_id = $2`,
        [worldId, playerId],
      );
      if (!wallet.rows[0]) throw new Error("Player silver wallet could not be initialized");

      await this.settlementInitialization.initialize(client, settlementId);

      const settlementState = await client.query<{ name: string; development_stage: string }>(
        "SELECT name, development_stage FROM game.settlements WHERE id = $1",
        [settlementId],
      );
      const currentSettlement = settlementState.rows[0];
      if (!currentSettlement) throw new Error("Player settlement could not be loaded");

      const session = await client.query<{ expires_at: Date }>(
        `INSERT INTO game.player_sessions (player_id, token_hash, expires_at)
         VALUES ($1, $2, clock_timestamp() + make_interval(days => $3))
         RETURNING expires_at`,
        [playerId, tokenHash, sessionDays],
      );
      const createdSession = session.rows[0];
      if (!createdSession) throw new Error("Session creation returned no row");

      return {
        playerId,
        settlementId,
        settlementName: currentSettlement.name,
        developmentStage: currentSettlement.development_stage,
        displayName,
        sessionToken: rawToken,
        expiresAt: createdSession.expires_at.toISOString(),
      };
    });
  }

  async authenticate(token: string): Promise<{ playerId: string; sessionId: string }> {
    const tokenHash = createHash("sha256").update(token).digest();
    const result = await this.database.query<{ player_id: string; session_id: string }>(
      `UPDATE game.player_sessions session
       SET last_used_at = clock_timestamp()
       FROM game.players player
       WHERE session.token_hash = $1
         AND session.player_id = player.id
         AND session.revoked_at IS NULL
         AND session.expires_at > clock_timestamp()
         AND player.status = 'active'
       RETURNING session.player_id, session.id AS session_id`,
      [tokenHash],
    );
    const authenticated = result.rows[0];
    if (!authenticated) throw new UnauthorizedException("Session is invalid or expired");
    return { playerId: authenticated.player_id, sessionId: authenticated.session_id };
  }

  async getPlayerState(playerId: string) {
    const worldId = process.env.DEFAULT_WORLD_ID;
    if (!worldId) throw new ServiceUnavailableException("Default game world is not configured");
    const result = await this.database.query<{
      world_id: string;
      player_id: string;
      display_name: string;
      settlement_id: string;
      settlement_name: string;
      development_stage: string;
      game_tick: string;
    }>(
      `SELECT world.id AS world_id, player.id AS player_id,
              player.display_name, settlement.id AS settlement_id,
              settlement.name AS settlement_name,
              settlement.development_stage,
              game.current_world_tick(world.id)::text AS game_tick
       FROM game.players player
       JOIN game.player_world_memberships membership
         ON membership.player_id = player.id AND membership.world_id = $2
       JOIN game.settlements settlement
         ON settlement.id = membership.settlement_id AND settlement.world_id = membership.world_id
       JOIN game.worlds world ON world.id = membership.world_id
       WHERE player.id = $1 AND player.status = 'active' AND membership.status = 'active'`,
      [playerId, worldId],
    );
    const state = result.rows[0];
    if (!state) throw new UnauthorizedException("Player has no active membership in the configured world");
    return {
      worldId: state.world_id,
      playerId: state.player_id,
      displayName: state.display_name,
      settlementId: state.settlement_id,
      settlementName: state.settlement_name,
      developmentStage: state.development_stage,
      gameTick: state.game_tick,
    };
  }

  async getSettlementState(playerId: string) {
    const worldId = process.env.DEFAULT_WORLD_ID;
    if (!worldId) throw new ServiceUnavailableException("Default game world is not configured");
    const result = await this.database.query<{
      settlement_id: string;
      settlement_name: string;
      development_stage: string;
      population: unknown;
      buildings: unknown;
      inventory: unknown;
      food_needs: unknown;
      initialized_at: string | null;
      start_profile_version: number | null;
    }>(
      `SELECT settlement.id AS settlement_id,
              settlement.name AS settlement_name,
              settlement.development_stage,
              population.data AS population,
              buildings.data AS buildings,
              inventory.data AS inventory,
              food_needs.data AS food_needs,
              initialization.initialized_at::text AS initialized_at,
              profile.version AS start_profile_version
       FROM game.players player
       JOIN game.player_world_memberships membership
         ON membership.player_id = player.id AND membership.world_id = $2
       JOIN game.settlements settlement
         ON settlement.id = membership.settlement_id AND settlement.world_id = membership.world_id
       LEFT JOIN game.settlement_initializations initialization
         ON initialization.settlement_id = settlement.id
       LEFT JOIN game.settlement_start_profiles profile
         ON profile.id = initialization.profile_id
       LEFT JOIN LATERAL (
         SELECT jsonb_build_object(
           'populationTotal', population_total,
           'workforceTotal', workforce_total,
           'assignedWorkers', assigned_workers,
           'availableWorkforce', available_workforce,
           'housingCapacity', housing_capacity
         ) AS data
         FROM game.settlement_population WHERE settlement_id = settlement.id
       ) population ON true
       LEFT JOIN LATERAL (
         SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', building.id, 'code', type.code, 'name', type.name,
           'category', type.category, 'level', building.level, 'status', building.status
         ) ORDER BY type.category, type.name), '[]'::jsonb) AS data
         FROM game.settlement_buildings building
         JOIN game.building_types type ON type.id = building.building_type_id
         WHERE building.settlement_id = settlement.id AND building.status <> 'demolished'
       ) buildings ON true
       LEFT JOIN LATERAL (
         SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'code', stock.code, 'name', stock.name, 'unit', stock.unit_code,
           'quantity', stock.quantity, 'reserved', stock.reserved,
           'available', stock.quantity - stock.reserved
         ) ORDER BY stock.category, stock.name), '[]'::jsonb) AS data
         FROM (
           SELECT good.code, good.name, good.category, good.unit_code,
                  SUM(movement.quantity_delta) AS quantity,
                  COALESCE(SUM(reservation.remaining_quantity), 0) AS reserved
           FROM game.inventory_batches batch
           JOIN game.storage_locations storage ON storage.id = batch.storage_location_id
           JOIN game.asset_owners owner ON owner.id = storage.asset_owner_id
           JOIN game.goods_catalog good ON good.id = batch.good_id
           LEFT JOIN LATERAL (
             SELECT COALESCE(SUM(quantity_delta), 0) AS quantity
             FROM game.inventory_movements WHERE batch_id = batch.id
           ) movement ON true
           LEFT JOIN LATERAL (
             SELECT COALESCE(SUM(remaining_quantity), 0) AS reserved
             FROM game.inventory_reservations
             WHERE batch_id = batch.id AND status = 'active'
           ) reservation ON true
           WHERE owner.settlement_id = settlement.id
           GROUP BY good.id
         ) stock
       ) inventory ON true
       LEFT JOIN LATERAL (
         SELECT jsonb_build_object(
           'status', needs.food_status,
           'lastProcessedDay', needs.last_food_day,
           'shortageDays', needs.food_shortage_days,
           'cumulativeDeficit', needs.cumulative_food_deficit,
           'lastRequired', needs.last_food_required,
           'lastConsumed', needs.last_food_consumed,
           'lastDeficit', needs.last_food_deficit
         ) AS data
         FROM game.settlement_needs_state needs
         WHERE needs.settlement_id = settlement.id
       ) food_needs ON true
       WHERE player.id = $1 AND player.status = 'active' AND membership.status = 'active'`,
      [playerId, worldId],
    );
    const state = result.rows[0];
    if (!state) throw new UnauthorizedException("Player has no active settlement in the configured world");
    return {
      settlementId: state.settlement_id,
      settlementName: state.settlement_name,
      developmentStage: state.development_stage,
      population: state.population ?? null,
      buildings: state.buildings,
      inventory: state.inventory,
      foodUpkeep: state.food_needs ?? null,
      initializedAt: state.initialized_at,
      startProfileVersion: state.start_profile_version,
    };
  }

  async revoke(sessionId: string, playerId: string): Promise<void> {
    await this.database.query(
      "UPDATE game.player_sessions SET revoked_at = clock_timestamp() WHERE id = $1 AND player_id = $2 AND revoked_at IS NULL",
      [sessionId, playerId],
    );
  }
}
