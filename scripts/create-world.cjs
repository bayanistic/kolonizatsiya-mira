try { process.loadEnvFile(); } catch (error) { if (error.code !== "ENOENT") throw error; }
const { Pool } = require("pg");

async function main() {
  if (!process.env.DATABASE_URL) throw new Error("DATABASE_URL is required");
  const slug = process.env.WORLD_SLUG;
  const name = process.env.WORLD_NAME;
  const seconds = process.env.WORLD_REAL_SECONDS_PER_GAME_DAY;
  if (!slug || !/^[a-z0-9]+(?:-[a-z0-9]+)*$/.test(slug)) {
    throw new Error("WORLD_SLUG is required and must be lowercase kebab-case");
  }
  if (!name || name.trim().length < 2 || name.length > 100) {
    throw new Error("WORLD_NAME is required and must be 2-100 characters");
  }
  if (!seconds || !Number.isFinite(Number(seconds)) || Number(seconds) <= 0) {
    throw new Error("WORLD_REAL_SECONDS_PER_GAME_DAY must be a positive number; choose it after pacing simulations");
  }

  const pool = new Pool({ connectionString: process.env.DATABASE_URL, max: 1 });
  const client = await pool.connect();
  try {
    await client.query("BEGIN");
    let result = await client.query(
      "SELECT id, status FROM game.worlds WHERE slug = $1 FOR UPDATE",
      [slug],
    );
    let worldId;
    if (result.rowCount > 0) {
      worldId = result.rows[0].id;
      if (result.rows[0].status !== "active") {
        throw new Error("Existing world is not active; refusing to change its status automatically");
      }
    } else {
      result = await client.query(
        "INSERT INTO game.worlds (slug, name, status) VALUES ($1, $2, 'active') RETURNING id",
        [slug, name.trim()],
      );
      worldId = result.rows[0].id;
    }

    const initialized = await client.query(
      "SELECT game.initialize_world_clock($1, $2::numeric) AS initialized",
      [worldId, seconds],
    );
    await client.query("COMMIT");
    process.stdout.write(JSON.stringify({
      worldId,
      slug,
      clockInitialized: initialized.rows[0].initialized,
      note: "Set DEFAULT_WORLD_ID to this UUID in the server environment.",
    }, null, 2) + "\n");
  } catch (error) {
    await client.query("ROLLBACK");
    throw error;
  } finally {
    client.release();
    await pool.end();
  }
}

main().catch((error) => {
  process.stderr.write(String(error.stack || error) + "\n");
  process.exitCode = 1;
});
