import { Controller, Get, Req, UseGuards } from "@nestjs/common";
import { SessionAuthGuard } from "../auth/session-auth.guard";
import { FinanceService } from "./finance.service";

interface AuthenticatedRequest {
  player: { id: string; sessionId: string };
}

@Controller("finance")
@UseGuards(SessionAuthGuard)
export class FinanceController {
  constructor(private readonly finance: FinanceService) {}

  @Get()
  overview(@Req() request: AuthenticatedRequest) {
    return this.finance.getOverview(request.player.id);
  }
}