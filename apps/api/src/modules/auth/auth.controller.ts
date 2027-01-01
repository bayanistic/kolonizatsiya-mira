import { BadRequestException, Body, Controller, Get, HttpCode, Post, Req, UseGuards } from "@nestjs/common";
import { TelegramAuthService } from "./telegram-auth.service";
import { SessionAuthGuard } from "./session-auth.guard";

interface AuthenticatedRequest {
  player: { id: string; sessionId: string };
}

@Controller("auth")
export class AuthController {
  constructor(private readonly auth: TelegramAuthService) {}

  @Post("telegram")
  @HttpCode(200)
  async login(@Body() body: { initData?: unknown }) {
    if (typeof body?.initData !== "string") {
      throw new BadRequestException("initData must be a string");
    }
    return this.auth.login(body.initData);
  }

  @Get("me")
  @UseGuards(SessionAuthGuard)
  me(@Req() request: AuthenticatedRequest) {
    return this.auth.getPlayerState(request.player.id);
  }

  @Get("settlement")
  @UseGuards(SessionAuthGuard)
  settlement(@Req() request: AuthenticatedRequest) {
    return this.auth.getSettlementState(request.player.id);
  }

  @Post("logout")
  @HttpCode(200)
  @UseGuards(SessionAuthGuard)
  async logout(@Req() request: AuthenticatedRequest) {
    await this.auth.revoke(request.player.sessionId, request.player.id);
    return { success: true };
  }
}
