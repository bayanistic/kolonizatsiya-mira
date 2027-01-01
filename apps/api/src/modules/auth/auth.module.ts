import { Module } from "@nestjs/common";
import { DatabaseModule } from "../database/database.module";
import { AuthController } from "./auth.controller";
import { SessionAuthGuard } from "./session-auth.guard";
import { TelegramAuthService } from "./telegram-auth.service";
import { TelegramInitDataService } from "./telegram-init-data.service";

@Module({
  imports: [DatabaseModule],
  controllers: [AuthController],
  providers: [TelegramAuthService, TelegramInitDataService, SessionAuthGuard],
  exports: [TelegramAuthService, SessionAuthGuard],
})
export class AuthModule {}
