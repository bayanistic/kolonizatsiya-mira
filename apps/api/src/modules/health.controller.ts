import { Controller, Get } from "@nestjs/common";
import { PRODUCT_NAME, type HealthResponse } from "@kolonizatsiya/shared";
@Controller("health")
export class HealthController {
 @Get()
 getHealth(): HealthResponse { return { status: "online", service: "api", product: PRODUCT_NAME, timestamp: new Date().toISOString() }; }
}
