import { resolve } from "node:path";
import { Pool } from "pg";
import { PRODUCT_NAME } from "@kolonizatsiya/shared";
import { JobRunner } from "./job-runner";

try {
  process.loadEnvFile(resolve(__dirname, "../../../.env"));
} catch (error) {
  if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
}

const connectionString = process.env.DATABASE_URL;
if (!connectionString) {
  process.stderr.write("[worker] DATABASE_URL is required\\n");
  process.exit(1);
}

function positiveInteger(value: string | undefined, fallback: number, max: number): number {
  const parsed = Number(value ?? fallback);
  return Number.isInteger(parsed) && parsed > 0 && parsed <= max ? parsed : fallback;
}

const concurrency = positiveInteger(process.env.WORKER_CONCURRENCY, 4, 32);
const minimumPoolSize = concurrency * 2 + 2;
const poolMax = positiveInteger(process.env.WORKER_DATABASE_POOL_MAX, minimumPoolSize, 100);
if (poolMax < minimumPoolSize) {
  throw new Error(`WORKER_DATABASE_POOL_MAX must be at least ${minimumPoolSize} for the configured concurrency`);
}

const pool = new Pool({
  connectionString,
  max: poolMax,
  connectionTimeoutMillis: 5_000,
  idleTimeoutMillis: 30_000,
});
pool.on("error", (error: Error) => {
  process.stderr.write("[worker] unexpected PostgreSQL pool error: " + error.message + "\\n");
});

const runner = new JobRunner(
  pool,
  concurrency,
  positiveInteger(process.env.WORKER_BATCH_SIZE, 8, 100),
  positiveInteger(process.env.WORKER_LEASE_SECONDS, 60, 3600),
);

// Domain handlers perform their database work inside the runner's transaction.
runner.register("production.complete", async (job, transaction) => {
  const cycleId = job.payload.productionCycleId;
  if (typeof cycleId !== "string" || !/^[0-9a-f-]{36}$/i.test(cycleId)) {
    throw new Error("Production completion job has an invalid productionCycleId");
  }
  await transaction.query("SELECT * FROM game.complete_production_cycle($1)", [cycleId]);
});

runner.register("construction.complete", async (job, transaction) => {
  const projectId = job.payload.constructionProjectId;
  if (typeof projectId !== "string" || !/^[0-9a-f-]{36}$/i.test(projectId)) {
    throw new Error("Construction completion job has an invalid constructionProjectId");
  }
  await transaction.query("SELECT * FROM game.complete_construction_project($1)", [projectId]);
});

runner.register("population.food_daily", async (job, transaction) => {
  const settlementId = job.payload.settlementId;
  const gameDay = job.payload.gameDay;
  if (typeof settlementId !== "string" || !/^[0-9a-f-]{36}$/i.test(settlementId)) {
    throw new Error("Population upkeep job has an invalid settlementId");
  }
  if (typeof gameDay !== "number" || !Number.isSafeInteger(gameDay) || gameDay < 1) {
    throw new Error("Population upkeep job has an invalid gameDay");
  }
  await transaction.query(
    "SELECT * FROM game.process_settlement_food_day($1, $2)",
    [settlementId, gameDay],
  );
});

const runnerPromise = runner.run();
let shutdownPromise: Promise<void> | undefined;

function shutdown(signal: string): void {
  if (shutdownPromise) return;
  process.stdout.write(`[worker] ${PRODUCT_NAME} stopping after ${signal}\\n`);
  runner.stop();
  shutdownPromise = (async () => {
    await runnerPromise;
    await pool.end();
    process.stdout.write("[worker] shutdown complete\\n");
  })();
}

process.on("SIGINT", () => shutdown("SIGINT"));
process.on("SIGTERM", () => shutdown("SIGTERM"));

process.stdout.write(`[worker] ${PRODUCT_NAME} durable scheduler started; concurrency=${concurrency}\\n`);

void runnerPromise.catch(async (error) => {
  process.stderr.write("[worker] fatal scheduler error: " + String(error) + "\\n");
  await pool.end();
  process.exitCode = 1;
});
