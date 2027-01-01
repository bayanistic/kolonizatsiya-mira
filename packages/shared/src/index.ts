export const PRODUCT_NAME = "Колонизация мира";
export type HealthStatus = "online" | "degraded" | "offline";
export interface HealthResponse { status: HealthStatus; service: "api"; product: string; timestamp: string; }
