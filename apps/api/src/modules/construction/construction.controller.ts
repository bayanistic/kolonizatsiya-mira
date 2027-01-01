import { BadRequestException, Body, Controller, Get, Param, Post, Req, UseGuards } from "@nestjs/common";
import { SessionAuthGuard } from "../auth/session-auth.guard";
import { ConstructionService } from "./construction.service";

interface AuthenticatedRequest { player: { id: string; sessionId: string }; }

@Controller("construction")
@UseGuards(SessionAuthGuard)
export class ConstructionController {
  constructor(private readonly construction: ConstructionService) {}

  @Get()
  overview(@Req() request: AuthenticatedRequest) {
    return this.construction.getOverview(request.player.id);
  }

  @Post("projects")
  start(@Req() request: AuthenticatedRequest, @Body() body: {
    blueprintId?: unknown; idempotencyKey?: unknown;
  }) {
    if (typeof body?.blueprintId !== "string" || typeof body?.idempotencyKey !== "string") {
      throw new BadRequestException("blueprintId and idempotencyKey are required");
    }
    return this.construction.startProject(
      request.player.id, body.blueprintId, body.idempotencyKey,
    );
  }

  @Post("projects/:projectId/cancel")
  cancel(@Req() request: AuthenticatedRequest, @Param("projectId") projectId: string,
    @Body() body: { reason?: unknown }) {
    if (body?.reason !== undefined && typeof body.reason !== "string") {
      throw new BadRequestException("reason must be a string");
    }
    return this.construction.cancelProject(
      request.player.id, projectId, body?.reason as string | undefined,
    );
  }
}
