-- Game ticks are game minutes: 1,440 ticks per 24-hour game day.
CREATE OR REPLACE FUNCTION game.current_world_tick(
  p_world_id uuid,
  p_as_of timestamptz DEFAULT clock_timestamp()
) RETURNS bigint
LANGUAGE sql
STABLE
AS $$
  SELECT CASE
    WHEN cfg.is_paused THEN cfg.anchor_game_tick
    ELSE cfg.anchor_game_tick
      + floor(
          greatest(0, extract(epoch FROM (p_as_of - cfg.anchor_real_at)))
          * 1440 / cfg.real_seconds_per_game_day
        )::bigint
  END
  FROM game.world_clocks clock
  JOIN game.world_time_configs cfg
    ON cfg.world_id = clock.world_id
   AND cfg.version = clock.current_version
  WHERE clock.world_id = p_world_id;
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

  -- Expired leases are either made retryable or moved to the dead-letter state.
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
      COALESCE(job.due_real_at, clock_timestamp()),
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

CREATE OR REPLACE FUNCTION game.complete_scheduled_job(
  p_job_id uuid,
  p_worker_id text
) RETURNS boolean
LANGUAGE plpgsql
AS $$
DECLARE
  changed integer;
BEGIN
  UPDATE game.scheduled_jobs
  SET status = 'completed',
      lease_owner = NULL,
      lease_expires_at = NULL,
      completed_at = clock_timestamp(),
      updated_at = clock_timestamp(),
      last_error = NULL
  WHERE id = p_job_id
    AND status = 'leased'
    AND lease_owner = p_worker_id
    AND lease_expires_at > clock_timestamp();

  GET DIAGNOSTICS changed = ROW_COUNT;
  RETURN changed = 1;
END;
$$;

CREATE OR REPLACE FUNCTION game.fail_scheduled_job(
  p_job_id uuid,
  p_worker_id text,
  p_error text,
  p_retry_delay_seconds integer DEFAULT 30
) RETURNS text
LANGUAGE plpgsql
AS $$
DECLARE
  resulting_status text;
BEGIN
  IF p_retry_delay_seconds < 1 OR p_retry_delay_seconds > 86400 THEN
    RAISE EXCEPTION 'retry delay must be between 1 and 86400 seconds';
  END IF;

  UPDATE game.scheduled_jobs
  SET status = CASE WHEN attempts >= max_attempts THEN 'dead_letter' ELSE 'retry_wait' END,
      lease_owner = NULL,
      lease_expires_at = NULL,
      available_at = clock_timestamp() + make_interval(secs => p_retry_delay_seconds),
      last_error = left(COALESCE(p_error, 'Unknown job error'), 4000),
      updated_at = clock_timestamp()
  WHERE id = p_job_id
    AND status = 'leased'
    AND lease_owner = p_worker_id
  RETURNING status INTO resulting_status;

  RETURN resulting_status;
END;
$$;

COMMENT ON FUNCTION game.current_world_tick(uuid, timestamptz) IS
  'Returns current world time in game-minute ticks; one game day is 1,440 ticks.';
COMMENT ON FUNCTION game.claim_scheduled_jobs(text, integer, integer) IS
  'Claims due jobs safely across concurrent workers using row locks and expiring leases.';
