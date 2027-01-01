import { CanActivate, ExecutionContext, Injectable, UnauthorizedException } from "@nestjs/common";
import { TelegramAuthService } from "./telegram-auth.service";

interface AuthenticatedRequest {
  headers: { authorization?: string };
  player?: { id: string; sessionId: string };
}

@Injectable()
export class SessionAuthGuard implements CanActivate {
  constructor(private readonly auth: TelegramAuthService) {}

  async canActivate(context: ExecutionContext): Promise<boolean> {
    const request = context.switchToHttp().getRequest<AuthenticatedRequest>();
    const authorization = request.headers.authorization;
    const match = authorization?.match(/^Bearer ([A-Za-z0-9_-]{40,64})$/);
    if (!match || !match[1]) throw new UnauthorizedException("Bearer session token is required");

    const session = await this.auth.authenticate(match[1]);
    request.player = { id: session.playerId, sessionId: session.sessionId };
    return true;
  }
}
