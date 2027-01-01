import { BadRequestException, Injectable, ServiceUnavailableException, UnauthorizedException } from "@nestjs/common";
import { DatabaseService } from "../database/database.service";

@Injectable()
export class ConstructionService {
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
    const [blueprints, projects, buildings] = await Promise.all([
      this.database.query(
        `SELECT blueprint.id, blueprint.code, blueprint.version, blueprint.name,
                blueprint.description, blueprint.workers_required, blueprint.duration_ticks,
                building_type.code AS building_code, building_type.name AS building_name,
                building_type.max_per_settlement,
                COALESCE((
                  SELECT jsonb_agg(jsonb_build_object('code', good.code, 'name', good.name,
                    'quantity', cost.quantity, 'unit', good.unit_code) ORDER BY good.code)
                  FROM game.construction_blueprint_costs cost
                  JOIN game.goods_catalog good ON good.id = cost.good_id
                  WHERE cost.blueprint_id = blueprint.id
                ), '[]'::jsonb) AS costs
         FROM game.construction_blueprints blueprint
         JOIN game.building_types building_type ON building_type.id = blueprint.building_type_id
         WHERE blueprint.status = 'active' AND building_type.status = 'available'
           AND (
             SELECT count(*) FROM game.settlement_buildings owned
             WHERE owned.settlement_id = $1
               AND owned.building_type_id = building_type.id
               AND owned.status <> 'demolished'
           ) < building_type.max_per_settlement
         ORDER BY blueprint.name, blueprint.version DESC`,
        [settlementId],
      ),
      this.database.query(
        `SELECT project.id, project.status, project.started_tick, project.completes_tick,
                project.workers_assigned, project.created_at, blueprint.name AS blueprint_name,
                building_type.name AS building_name, owned.status AS building_status
         FROM game.construction_projects project
         JOIN game.construction_blueprints blueprint ON blueprint.id = project.blueprint_id
         JOIN game.settlement_buildings owned ON owned.id = project.building_id
         JOIN game.building_types building_type ON building_type.id = owned.building_type_id
         WHERE project.settlement_id = $1
         ORDER BY project.created_at DESC, project.id DESC
         LIMIT 50`,
        [settlementId],
      ),
      this.database.query(
        `SELECT owned.id, owned.level, owned.status, owned.started_tick, owned.completed_tick,
                building_type.code, building_type.name, building_type.category
         FROM game.settlement_buildings owned
         JOIN game.building_types building_type ON building_type.id = owned.building_type_id
         WHERE owned.settlement_id = $1 AND owned.status <> 'demolished'
         ORDER BY building_type.category, building_type.name, owned.created_at`,
        [settlementId],
      ),
    ]);
    return { settlementId, blueprints: blueprints.rows, projects: projects.rows, buildings: buildings.rows };
  }

  async startProject(playerId: string, blueprintId: string, idempotencyKey: string) {
    if (!/^[0-9a-f-]{36}$/i.test(blueprintId)) {
      throw new BadRequestException("blueprintId must be a UUID");
    }
    if (idempotencyKey.length < 8 || idempotencyKey.length > 128 ||
        !/^[A-Za-z0-9._:-]+$/.test(idempotencyKey)) {
      throw new BadRequestException("idempotencyKey must be 8–128 safe characters");
    }
    const settlementId = await this.getSettlementId(playerId);
    const result = await this.database.query(
      "SELECT * FROM game.start_construction_project($1, $2, $3)",
      [settlementId, blueprintId, idempotencyKey],
    );
    return result.rows[0];
  }

  async cancelProject(playerId: string, projectId: string, reason?: string) {
    if (!/^[0-9a-f-]{36}$/i.test(projectId)) {
      throw new BadRequestException("projectId must be a UUID");
    }
    const settlementId = await this.getSettlementId(playerId);
    const owner = await this.database.query(
      "SELECT 1 FROM game.construction_projects WHERE id = $1 AND settlement_id = $2",
      [projectId, settlementId],
    );
    if (!owner.rowCount) throw new UnauthorizedException("Construction project not found");
    const result = await this.database.query(
      "SELECT * FROM game.cancel_construction_project($1, $2)",
      [projectId, reason?.trim().slice(0, 500) || "cancelled by player"],
    );
    return result.rows[0];
  }
}
