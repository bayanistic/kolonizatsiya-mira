import { BadRequestException, Body, Controller, Get, Param, Post, Req, UseGuards } from "@nestjs/common";
import { SessionAuthGuard } from "../auth/session-auth.guard";
import { ProductionService } from "./production.service";

interface AuthenticatedRequest { player: { id: string; sessionId: string }; }

@Controller("production")
@UseGuards(SessionAuthGuard)
export class ProductionController {
  constructor(private readonly production: ProductionService) {}

  @Get()
  overview(@Req() request: AuthenticatedRequest) {
    return this.production.getOverview(request.player.id);
  }

  @Post("cycles")
  start(@Req() request: AuthenticatedRequest, @Body() body: {
    buildingId?: unknown; recipeId?: unknown; idempotencyKey?: unknown;
  }) {
    if (typeof body?.buildingId !== "string" || typeof body?.recipeId !== "string" ||
        typeof body?.idempotencyKey !== "string") {
      throw new BadRequestException("buildingId, recipeId and idempotencyKey are required");
    }
    return this.production.startCycle(
      request.player.id, body.buildingId, body.recipeId, body.idempotencyKey,
    );
  }

  @Post("cycles/:cycleId/cancel")
  cancel(@Req() request: AuthenticatedRequest, @Param("cycleId") cycleId: string,
    @Body() body: { reason?: unknown }) {
    if (body?.reason !== undefined && typeof body.reason !== "string") {
      throw new BadRequestException("reason must be a string");
    }
    return this.production.cancelCycle(request.player.id, cycleId, body?.reason as string | undefined);
  }
}
