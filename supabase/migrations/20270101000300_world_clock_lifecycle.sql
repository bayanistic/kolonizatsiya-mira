CREATE OR REPLACE FUNCTION game.initialize_world_clock(
  p_world_id uuid,
  p_real_seconds_per_game_day numeric
) RETURNS boolean
LANGUAGE plpgsql
AS $$
DECLARE
  inserted integer;
  now_at timestamptz := clock_timestamp();
BEGIN
  IF p_real_seconds_per_game_day <= 0 THEN
    RAISE EXCEPTION 'real seconds per game day must be positive';
  END IF;

  INSERT INTO game.world_time_configs (
    world_id, version, effective_at, anchor_real_at,
    anchor_game_tick, real_seconds_per_game_day, is_paused
  ) VALUES (
    p_world_id, 1, now_at, now_at, 0, p_real_seconds_per_game_day, false
  )
  ON CONFLICT (world_id, version) DO NOTHING;

  GET DIAGNOSTICS inserted = ROW_COUNT;
  IF inserted = 0 THEN
    RETURN false;
  END IF;

  INSERT INTO game.world_clocks (world_id, current_version)
  VALUES (p_world_id, 1);

  RETURN true;
END;
$$;

CREATE OR REPLACE FUNCTION game.reconfigure_world_clock(
  p_world_id uuid,
  p_real_seconds_per_game_day numeric,
  p_is_paused boolean,
  p_changed_by_player_id uuid DEFAULT NULL,
  p_change_reason text DEFAULT NULL
) RETURNS TABLE(new_version integer, preserved_game_tick bigint)
LANGUAGE plpgsql
AS $$
DECLARE
  current_version integer;
  next_version integer;
  current_tick bigint;
  now_at timestamptz := clock_timestamp();
BEGIN
  IF p_real_seconds_per_game_day <= 0 THEN
    RAISE EXCEPTION 'real seconds per game day must be positive';
  END IF;

  SELECT clock.current_version
    INTO current_version
    FROM game.world_clocks clock
    WHERE clock.world_id = p_world_id
    FOR UPDATE;

  IF current_version IS NULL THEN
    RAISE EXCEPTION 'world clock not initialized for world %', p_world_id;
  END IF;

  current_tick := game.current_world_tick(p_world_id, now_at);
  next_version := current_version + 1;

  INSERT INTO game.world_time_configs (
    world_id, version, effective_at, anchor_real_at,
    anchor_game_tick, real_seconds_per_game_day, is_paused,
    changed_by_player_id, change_reason
  ) VALUES (
    p_world_id, next_version, now_at, now_at,
    current_tick, p_real_seconds_per_game_day, p_is_paused,
    p_changed_by_player_id, p_change_reason
  );

  UPDATE game.world_clocks
    SET current_version = next_version, updated_at = now_at
    WHERE world_id = p_world_id;

  RETURN QUERY SELECT next_version, current_tick;
END;
$$;

CREATE OR REPLACE FUNCTION game.claim_scheduled_jobs(
  p_worker_id text,
  p_batch_size integer DEFAULT 10,
  p_lease_seconds integer DEFAULT 60
) RETURNS SETOF game.scheduled_jobs
LANGUAGE plpgsql
AS $$
BEGIN
  IF p_worker_id IS NULL OR length(trim(p_worker_id)) = 0 THEN
    RAISE EXCEPTION 'worker id must not be empty';
  END IF;
  IF p_batch_size < 1 OR p_batch_size > 100 THEN
    RAISE EXCEPTION 'batch size must be between 1 and 100';
  END IF;
  IF p_lease_seconds < 5 OR p_lease_seconds > 3600 THEN
    RAISE EXCEPTION 'lease duration must be between 5 and 3600 seconds';
  END IF;

  UPDATE game.scheduled_jobs
  SET status = CASE WHEN attempts >= max_attempts THEN 'dead_letter' ELSE 'retry_wait' END,
      lease_owner = NULL,
      lease_expires_at = NULL,
      available_at = clock_timestamp(),
      last_error = COALESCE(last_error, 'Worker lease expired'),
      updated_at = clock_timestamp()
  WHERE status = 'leased'
    AND lease_expires_at <= clock_timestamp();

  RETURN QUERY
  WITH candidates AS (
    SELECT job.id
    FROM game.scheduled_jobs job
    WHERE job.status IN ('pending', 'retry_wait')
      AND job.available_at <= clock_timestamp()
      AND (
        (job.due_game_tick IS NOT NULL
          AND job.due_game_tick <= game.current_world_tick(job.world_id))
        OR
        (job.due_real_at IS NOT NULL
          AND job.due_real_at <= clock_timestamp())
      )
    ORDER BY job.priority DESC,
      job.due_game_tick ASC NULLS LAST,
      job.due_real_at ASC NULLS LAST,
      job.created_at
    FOR UPDATE SKIP LOCKED
    LIMIT p_batch_size
  )
  UPDATE game.scheduled_jobs job
  SET status = 'leased',
      lease_owner = p_worker_id,
      lease_expires_at = clock_timestamp() + make_interval(secs => p_lease_seconds),
      attempts = job.attempts + 1,
      updated_at = clock_timestamp()
  FROM candidates
  WHERE job.id = candidates.id
  RETURNING job.*;
END;
$$;

COMMENT ON FUNCTION game.reconfigure_world_clock(uuid, numeric, boolean, uuid, text) IS
  'Changes world clock speed or pause state without a discontinuity in game time.';
