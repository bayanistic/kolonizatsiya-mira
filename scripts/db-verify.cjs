try { process.loadEnvFile(); } catch (error) { if (error.code !== "ENOENT") throw error; }
const assert = require("node:assert/strict");
const { Pool } = require("pg");

async function expectUniqueViolation(client, query, values) {
  await client.query("SAVEPOINT expected_constraint");
  try {
    await client.query(query, values);
    throw new Error("Expected unique constraint violation was not raised");
  } catch (error) {
    if (error.code !== "23505") throw error;
    await client.query("ROLLBACK TO SAVEPOINT expected_constraint");
  }
  await client.query("RELEASE SAVEPOINT expected_constraint");
}

async function main() {
  if (!process.env.DATABASE_URL) throw new Error("DATABASE_URL is required");
  const pool = new Pool({ connectionString: process.env.DATABASE_URL, max: 2 });
  const client = await pool.connect();
  try {
    const required = [
      "worlds", "players", "player_identities", "settlements",
      "player_world_memberships", "world_time_configs", "world_clocks",
      "scheduled_jobs", "outbox_events", "audit_events",
    ];
    const result = await client.query(
      "SELECT table_name FROM information_schema.tables WHERE table_schema = 'game' AND table_type = 'BASE TABLE'",
    );
    const present = new Set(result.rows.map((row) => row.table_name));
    const missing = required.filter((name) => !present.has(name));
    if (missing.length) throw new Error("Missing core tables: " + missing.join(", "));

    await client.query("BEGIN");
    const world = (await client.query(
      "INSERT INTO game.worlds (slug, name) VALUES ($1, $2) RETURNING id",
      ["ci-world-" + Date.now(), "CI Test World"],
    )).rows[0].id;
    const player1 = (await client.query("INSERT INTO game.players DEFAULT VALUES RETURNING id")).rows[0].id;
    const player2 = (await client.query("INSERT INTO game.players DEFAULT VALUES RETURNING id")).rows[0].id;
    const settlement1 = (await client.query(
      "INSERT INTO game.settlements (world_id, name) VALUES ($1, $2) RETURNING id",
      [world, "CI Settlement One"],
    )).rows[0].id;
    const settlement2 = (await client.query(
      "INSERT INTO game.settlements (world_id, name) VALUES ($1, $2) RETURNING id",
      [world, "CI Settlement Two"],
    )).rows[0].id;

    await client.query(
      "INSERT INTO game.player_world_memberships (world_id, player_id, settlement_id) VALUES ($1, $2, $3)",
      [world, player1, settlement1],
    );
    await expectUniqueViolation(client,
      "INSERT INTO game.player_world_memberships (world_id, player_id, settlement_id) VALUES ($1, $2, $3)",
      [world, player1, settlement2],
    );
    await expectUniqueViolation(client,
      "INSERT INTO game.player_world_memberships (world_id, player_id, settlement_id) VALUES ($1, $2, $3)",
      [world, player2, settlement1],
    );

    const telegramSubject = "ci-telegram-" + Date.now();
    await client.query(
      "INSERT INTO game.player_identities (player_id, provider, provider_subject) VALUES ($1, 'telegram', $2)",
      [player1, telegramSubject],
    );
    await expectUniqueViolation(client,
      "INSERT INTO game.player_identities (player_id, provider, provider_subject) VALUES ($1, 'telegram', $2)",
      [player2, telegramSubject],
    );

    await client.query(
      "INSERT INTO game.world_time_configs (world_id, version, effective_at, anchor_real_at, anchor_game_tick, real_seconds_per_game_day) VALUES ($1, 1, now(), now() - interval '3 hours', 1000, 21600)",
      [world],
    );
    await client.query("INSERT INTO game.world_clocks (world_id, current_version) VALUES ($1, 1)", [world]);
    const clock = await client.query(
      "SELECT game.current_world_tick($1) AS tick",
      [world],
    );
    assert.equal(Number(clock.rows[0].tick), 1720, "world clock advances 720 game minutes in three real hours");

    await client.query(
      "INSERT INTO game.scheduled_jobs (world_id, job_type, payload, due_game_tick, idempotency_key) VALUES ($1, 'ci.verify', '{}'::jsonb, $2, $3)",
      [world, Number(clock.rows[0].tick), "ci-job-" + Date.now()],
    );
    const claimed = await client.query(
      "SELECT * FROM game.claim_scheduled_jobs('ci-worker-a', 10, 60)",
    );
    assert.equal(claimed.rowCount, 1, "due job is claimed");
    const secondClaim = await client.query(
      "SELECT * FROM game.claim_scheduled_jobs('ci-worker-b', 10, 60)",
    );
    assert.equal(secondClaim.rowCount, 0, "leased job cannot be claimed by another worker");

    const completed = await client.query(
      "SELECT game.complete_scheduled_job($1, 'ci-worker-a') AS ok",
      [claimed.rows[0].id],
    );
    assert.equal(completed.rows[0].ok, true, "lease owner can complete job");
    const duplicateCompletion = await client.query(
      "SELECT game.complete_scheduled_job($1, 'ci-worker-a') AS ok",
      [claimed.rows[0].id],
    );
    assert.equal(duplicateCompletion.rows[0].ok, false, "completed job cannot be completed twice");

    await client.query("ROLLBACK");
    process.stdout.write("Core schema verified: ownership uniqueness, Telegram identity uniqueness, game clock rate, durable job lease, competing claim rejection and idempotent completion.\n");
  } catch (error) {
    try { await client.query("ROLLBACK"); } catch {}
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
