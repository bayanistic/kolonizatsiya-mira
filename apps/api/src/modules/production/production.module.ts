import { Module } from "@nestjs/common";
import { AuthModule } from "../auth/auth.module";
import { DatabaseModule } from "../database/database.module";
import { ProductionController } from "./production.controller";
import { ProductionService } from "./production.service";

@Module({
  imports: [DatabaseModule, AuthModule],
  controllers: [ProductionController],
  providers: [ProductionService],
})
export class ProductionModule {}
