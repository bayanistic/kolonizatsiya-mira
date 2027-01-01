export const PRODUCT_NAME = "Колонизация мира";

export const GAME_CALENDAR = {
  monthsPerYear: 12,
  daysPerMonth: 24,
  seasonsPerYear: 4,
  monthsPerSeason: 3,
  daysPerSeason: 72,
  daysPerYear: 288,
  minutesPerDay: 1440,
} as const;

export type HealthStatus = "online" | "degraded" | "offline";
export type DatabaseHealthStatus = "connected" | "not_configured" | "unavailable";

export interface HealthResponse {
  status: HealthStatus;
  service: "api";
  product: string;
  timestamp: string;
  database: DatabaseHealthStatus;
}

export interface WorldTimeResponse {
  worldId: string;
  gameTick: string;
  calendar: {
    year: number;
    season: number;
    month: number;
    day: number;
    hour: number;
    minute: number;
  };
  calendarDefinition: typeof GAME_CALENDAR;
}
