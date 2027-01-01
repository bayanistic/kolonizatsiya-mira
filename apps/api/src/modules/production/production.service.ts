import { BadRequestException, Injectable, ServiceUnavailableException, UnauthorizedException } from "@nestjs/common";
import { DatabaseService } from "../database/database.service";

@Injectable()
export class ProductionService {
  constructor(private readonly database: DatabaseService) {}

  private async getSettlementId(playerId: string): Promise<string> {
    const worldId = process.env.DEFAULT_WORLD_ID;
    if (!worldId) throw new ServiceUnavailableException("Default game world is not configured");
    const result = await this.database.query<{ settlement_id: string }>(
      `SELECT membership.settlement_id
       FROM game.player_world_memberships membership
       JOIN game.players player ON player.id = membership.player_id
       WHERE membership.player_id = $1 AND membership.world_id = $2
         AND membership.status = 'active' AND player.status = 'active'`,
      [playerId, worldId],
    );
    const settlement = result.rows[0];
    if (!settlement) throw new UnauthorizedException("Player has no active settlement");
    return settlement.settlement_id;
  }

  async getOverview(playerId: string) {
    const settlementId = await this.getSettlementId(playerId);
    const [recipes, cycles] = await Promise.all([
      this.database.query(
        `SELECT recipe.id, recipe.code, recipe.version, recipe.name, recipe.description,
                recipe.workers_required, recipe.duration_ticks,
                building.id AS building_type_id, building.code AS building_code,
                COALESCE((
                  SELECT jsonb_agg(jsonb_build_object('code', good.code, 'name', good.name,
                    'quantity', input.quantity, 'unit', good.unit_code) ORDER BY good.code)
                  FROM game.production_recipe_inputs input
                  JOIN game.goods_catalog good ON good.id = input.good_id
                  WHERE input.recipe_id = recipe.id
                ), '[]'::jsonb) AS inputs,
                COALESCE((
                  SELECT jsonb_agg(jsonb_build_object('code', good.code, 'name', good.name,
                    'quantity', output.quantity, 'unit', good.unit_code) ORDER BY good.code)
                  FROM game.production_recipe_outputs output
                  JOIN game.goods_catalog good ON good.id = output.good_id
                  WHERE output.recipe_id = recipe.id
                ), '[]'::jsonb) AS outputs
         FROM game.production_recipes recipe
         JOIN game.building_types building ON building.id = recipe.building_type_id
         WHERE recipe.status = 'active'
           AND EXISTS (
             SELECT 1 FROM game.settlement_buildings owned
             WHERE owned.settlement_id = $1 AND owned.building_type_id = recipe.building_type_id
               AND owned.status = 'active'
           )
         ORDER BY building.name, recipe.name, recipe.version DESC`,
        [settlementId],
      ),
      this.database.query(
        `SELECT cycle.id, cycle.status, cycle.workers_assigned, cycle.started_tick,
                cycle.completes_tick, cycle.created_at, building.name AS building_name,
                recipe.name AS recipe_name
         FROM game.production_cycles cycle
         JOIN game.settlement_buildings owned ON owned.id = cycle.building_id
         JOIN game.building_types building ON building.id = owned.building_type_id
         JOIN game.production_recipes recipe ON recipe.id = cycle.recipe_id
         WHERE cycle.settlement_id = $1
         ORDER BY cycle.created_at DESC, cycle.id DESC
         LIMIT 50`,
        [settlementId],
      ),
    ]);
    return { settlementId, recipes: recipes.rows, cycles: cycles.rows };
  }

  async startCycle(playerId: string, buildingId: string, recipeId: string, idempotencyKey: string) {
    if (!/^[0-9a-f-]{36}$/i.test(buildingId) || !/^[0-9a-f-]{36}$/i.test(recipeId)) {
      throw new BadRequestException("buildingId and recipeId must be UUIDs");
    }
    if (idempotencyKey.length < 8 || idempotencyKey.length > 128 || !/^[A-Za-z0-9._:-]+$/.test(idempotencyKey)) {
      throw new BadRequestException("idempotencyKey must be 8–128 safe characters");
    }
    const settlementId = await this.getSettlementId(playerId);
    const result = await this.database.query(
      "SELECT * FROM game.start_production_cycle($1, $2, $3, $4)",
      [settlementId, buildingId, recipeId, idempotencyKey],
    );
    return result.rows[0];
  }

  async cancelCycle(playerId: string, cycleId: string, reason?: string) {
    if (!/^[0-9a-f-]{36}$/i.test(cycleId)) throw new BadRequestException("cycleId must be a UUID");
    const settlementId = await this.getSettlementId(playerId);
    const result = await this.database.query(
      "SELECT * FROM game.cancel_production_cycle($1, $2)",
      [cycleId, reason?.trim().slice(0, 500) || "cancelled by player"],
    );
    const cycle = result.rows[0] as { cycle_id?: string } | undefined;
    if (!cycle || cycle.cycle_id !== cycleId) throw new UnauthorizedException("Production cycle not found");
    const owner = await this.database.query(
      "SELECT 1 FROM game.production_cycles WHERE id = $1 AND settlement_id = $2",
      [cycleId, settlementId],
    );
    if (!owner.rowCount) throw new UnauthorizedException("Production cycle not found");
    return result.rows[0];
  }
}
