import { Module } from "@nestjs/common";
import { AuthModule } from "./auth/auth.module";
import { DatabaseModule } from "./database/database.module";
import { HealthController } from "./health.controller";
import { FinanceModule } from "./finance/finance.module";
import { ProductionModule } from "./production/production.module";
import { ConstructionModule } from "./construction/construction.module";
import { WorldTimeController } from "./worlds/world-time.controller";

@Module({
  imports: [DatabaseModule, AuthModule, FinanceModule, ProductionModule, ConstructionModule],
  controllers: [HealthController, WorldTimeController],
})
export class AppModule {}
