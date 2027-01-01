try { process.loadEnvFile(); } catch (error) { if (error.code !== "ENOENT") throw error; }
const crypto = require("node:crypto");
const fs = require("node:fs/promises");
const path = require("node:path");
const { Pool } = require("pg");

async function main() {
  if (!process.env.DATABASE_URL) throw new Error("DATABASE_URL is required");
  const pool = new Pool({ connectionString: process.env.DATABASE_URL, max: 1 });
  const client = await pool.connect();
  try {
    await client.query("SELECT pg_advisory_lock(202701010001::bigint)");
    await client.query("CREATE SCHEMA IF NOT EXISTS game");
    await client.query(`CREATE TABLE IF NOT EXISTS game.schema_migrations (
      version text PRIMARY KEY,
      checksum text NOT NULL,
      applied_at timestamptz NOT NULL DEFAULT now()
    )`);

    const directory = path.join(process.cwd(), "supabase", "migrations");
    const files = (await fs.readdir(directory)).filter((name) => name.endsWith(".sql")).sort();
    for (const filename of files) {
      const sql = await fs.readFile(path.join(directory, filename), "utf8");
      const checksum = crypto.createHash("sha256").update(sql).digest("hex");
      const existing = await client.query(
        "SELECT checksum FROM game.schema_migrations WHERE version = $1",
        [filename],
      );
      if (existing.rowCount > 0) {
        if (existing.rows[0].checksum !== checksum) throw new Error("Applied migration was modified: " + filename);
        process.stdout.write("skip " + filename + "\n");
        continue;
      }

      await client.query("BEGIN");
      try {
        await client.query(sql);
        await client.query(
          "INSERT INTO game.schema_migrations (version, checksum) VALUES ($1, $2)",
          [filename, checksum],
        );
        await client.query("COMMIT");
        process.stdout.write("applied " + filename + "\n");
      } catch (error) {
        await client.query("ROLLBACK");
        throw error;
      }
    }
  } finally {
    try { await client.query("SELECT pg_advisory_unlock(202701010001::bigint)"); } catch {}
    client.release();
    await pool.end();
  }
}

main().catch((error) => {
  process.stderr.write(String(error.stack || error) + "\n");
  process.exitCode = 1;
});
