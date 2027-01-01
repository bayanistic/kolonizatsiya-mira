import { Module } from "@nestjs/common";
import { DatabaseModule } from "./database/database.module";
import { HealthController } from "./health.controller";
import { WorldTimeController } from "./worlds/world-time.controller";

@Module({
  imports: [DatabaseModule],
  controllers: [HealthController, WorldTimeController],
})
export class AppModule {}
