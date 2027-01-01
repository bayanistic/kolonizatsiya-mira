import { Injectable, Logger, OnModuleDestroy } from "@nestjs/common";
import { Pool, type PoolClient, type QueryResult, type QueryResultRow } from "pg";
import type { DatabaseHealthStatus } from "@kolonizatsiya/shared";

@Injectable()
export class DatabaseService implements OnModuleDestroy {
  private readonly logger = new Logger(DatabaseService.name);
  private readonly pool: Pool | null;

  constructor() {
    const connectionString = process.env.DATABASE_URL;
    if (!connectionString) {
      this.pool = null;
      this.logger.warn("DATABASE_URL is not configured; database-backed endpoints are unavailable");
      return;
    }

    const configuredMax = Number(process.env.DATABASE_POOL_MAX ?? 10);
    const max = Number.isInteger(configuredMax) && configuredMax > 0 ? configuredMax : 10;
    this.pool = new Pool({
      connectionString,
      max,
      connectionTimeoutMillis: 5_000,
      idleTimeoutMillis: 30_000,
    });
    this.pool.on("error", (error: Error) => {
      this.logger.error("Unexpected idle PostgreSQL client error", error.stack);
    });
  }

  get isConfigured(): boolean {
    return this.pool !== null;
  }

  async health(): Promise<DatabaseHealthStatus> {
    if (!this.pool) return "not_configured";
    try {
      await this.pool.query("SELECT 1");
      return "connected";
    } catch (error) {
      this.logger.warn("PostgreSQL health check failed");
      return "unavailable";
    }
  }

  async query<T extends QueryResultRow = QueryResultRow>(
    text: string,
    values: unknown[] = [],
  ): Promise<QueryResult<T>> {
    if (!this.pool) throw new Error("Database is not configured");
    return this.pool.query<T>(text, values);
  }

  async transaction<T>(work: (client: PoolClient) => Promise<T>): Promise<T> {
    if (!this.pool) throw new Error("Database is not configured");
    const client = await this.pool.connect();
    try {
      await client.query("BEGIN");
      const result = await work(client);
      await client.query("COMMIT");
      return result;
    } catch (error) {
      await client.query("ROLLBACK");
      throw error;
    } finally {
      client.release();
    }
  }

  async onModuleDestroy(): Promise<void> {
    await this.pool?.end();
  }
}
