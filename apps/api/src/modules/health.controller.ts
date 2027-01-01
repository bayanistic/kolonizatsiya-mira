import { Controller, Get, ServiceUnavailableException } from "@nestjs/common";
import { PRODUCT_NAME, type HealthResponse } from "@kolonizatsiya/shared";
import { DatabaseService } from "./database/database.service";

@Controller("health")
export class HealthController {
  constructor(private readonly database: DatabaseService) {}

  @Get()
  async getHealth(): Promise<HealthResponse> {
    const database = await this.database.health();
    return {
      status: database === "connected" ? "online" : "degraded",
      service: "api",
      product: PRODUCT_NAME,
      timestamp: new Date().toISOString(),
      database,
    };
  }

  @Get("ready")
  async getReadiness(): Promise<{ ready: true }> {
    const database = await this.database.health();
    if (database !== "connected") {
      throw new ServiceUnavailableException("Database is not ready");
    }
    return { ready: true };
  }
}
