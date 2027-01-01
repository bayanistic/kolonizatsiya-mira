import { randomUUID } from "node:crypto";
import { Pool, type PoolClient } from "pg";

interface ScheduledJob {
  id: string;
  world_id: string | null;
  job_type: string;
  handler_version: number;
  payload: Record<string, unknown>;
  attempts: number;
  max_attempts: number;
}

type JobHandler = (job: ScheduledJob, transaction: PoolClient) => Promise<void>;

export class JobRunner {
  private readonly workerId = `worker-${process.pid}-${randomUUID()}`;
  private readonly handlers = new Map<string, JobHandler>();
  private stopping = false;
  private active = 0;

  constructor(
    private readonly pool: Pool,
    private readonly concurrency = 4,
    private readonly batchSize = 8,
    private readonly leaseSeconds = 60,
  ) {}

  register(jobType: string, handler: JobHandler): void {
    if (this.handlers.has(jobType)) throw new Error(`Handler already registered: ${jobType}`);
    this.handlers.set(jobType, handler);
  }

  stop(): void { this.stopping = true; }

  async run(): Promise<void> {
    while (!this.stopping || this.active > 0) {
      if (this.stopping || this.active >= this.concurrency) {
        await this.sleep(200);
        continue;
      }
      const freeSlots = this.concurrency - this.active;
      const jobs = await this.claim(Math.min(this.batchSize, freeSlots));
      if (jobs.length === 0) {
        await this.sleep(750);
        continue;
      }
      for (const job of jobs) {
        this.active += 1;
        void this.process(job).finally(() => { this.active -= 1; });
      }
    }
  }

  private async claim(limit: number): Promise<ScheduledJob[]> {
    const result = await this.pool.query<ScheduledJob>(
      "SELECT * FROM game.claim_scheduled_jobs($1, $2, $3)",
      [this.workerId, limit, this.leaseSeconds],
    );
    return result.rows;
  }

  private async process(job: ScheduledJob): Promise<void> {
    const handler = this.handlers.get(job.job_type);
    let client: PoolClient | undefined;
    let leaseLost = false;
    let heartbeatRunning = false;
    const heartbeat = setInterval(() => {
      if (heartbeatRunning || leaseLost) return;
      heartbeatRunning = true;
      void this.pool.query<{ renewed: boolean }>(
        "SELECT game.renew_scheduled_job_lease($1, $2, $3) AS renewed",
        [job.id, this.workerId, this.leaseSeconds],
      ).then((result) => {
        if (!result.rows[0]?.renewed) leaseLost = true;
      }).catch((error: unknown) => {
        leaseLost = true;
        process.stderr.write(`[worker] lease heartbeat failed for job ${job.id}: ${String(error)}\n`);
      }).finally(() => { heartbeatRunning = false; });
    }, Math.max(1_000, Math.floor(this.leaseSeconds * 1_000 / 3)));
    heartbeat.unref();

    try {
      if (!handler) throw new Error(`No handler registered for job type: ${job.job_type}`);
      client = await this.pool.connect();
      await client.query("BEGIN");
      await handler(job, client);
      if (leaseLost) throw new Error(`Lease lost while processing job ${job.id}`);
      const result = await client.query<{ completed: boolean }>(
        "SELECT game.complete_scheduled_job($1, $2) AS completed",
        [job.id, this.workerId],
      );
      if (!result.rows[0]?.completed) {
        throw new Error(`Lease lost before completion for job ${job.id}`);
      }
      await client.query("COMMIT");
    } catch (error) {
      if (client) {
        try { await client.query("ROLLBACK"); } catch {}
      }
      const message = error instanceof Error ? error.message : String(error);
      const retryDelay = Math.min(3600, 5 * (2 ** Math.min(job.attempts - 1, 10)));
      try {
        const result = await this.pool.query<{ status: string | null }>(
          "SELECT game.fail_scheduled_job($1, $2, $3, $4) AS status",
          [job.id, this.workerId, message, retryDelay],
        );
        process.stderr.write(`[worker] job ${job.id} failed; state=${result.rows[0]?.status ?? "lease-lost"}; ${message}\n`);
      } catch (failureError) {
        process.stderr.write(`[worker] could not record failure for job ${job.id}: ${String(failureError)}\n`);
      }
    } finally {
      clearInterval(heartbeat);
      client?.release();
    }
  }

  private sleep(ms: number): Promise<void> {
    return new Promise((resolve) => setTimeout(resolve, ms));
  }
}
