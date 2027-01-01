export const PRODUCT_NAME = "Колонизация мира";

export type HealthStatus = "online" | "degraded" | "offline";
export type DatabaseHealthStatus = "connected" | "not_configured" | "unavailable";

export interface HealthResponse {
  status: HealthStatus;
  service: "api";
  product: string;
  timestamp: string;
  database: DatabaseHealthStatus;
}
