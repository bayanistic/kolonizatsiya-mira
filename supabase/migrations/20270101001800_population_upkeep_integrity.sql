-- Correct day-zero baseline for worlds that are already running and protect the daily ledger.
CREATE OR REPLACE FUNCTION game.schedule_settlement_food_upkeep(p_settlement_id uuid)
RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE
  settlement_row game.settlements%ROWTYPE;
  current_tick bigint;
  current_day bigint;
  next_day bigint;
  job_id uuid;
BEGIN
  SELECT * INTO settlement_row FROM game.settlements WHERE id = p_settlement_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'settlement not found' USING ERRCODE = 'P0002'; END IF;
  current_tick := game.current_world_tick(settlement_row.world_id);
  current_day := current_tick / 1440;
  next_day := (current_day + 1) * 1440;

  INSERT INTO game.settlement_needs_state (settlement_id, last_food_day)
  VALUES (p_settlement_id, current_day)
  ON CONFLICT (settlement_id) DO UPDATE
    SET last_food_day = CASE
      WHEN game.settlement_needs_state.last_food_day = -1
        THEN EXCLUDED.last_food_day
      ELSE game.settlement_needs_state.last_food_day
    END;

  INSERT INTO game.scheduled_jobs
    (world_id, job_type, handler_version, payload, due_game_tick, idempotency_key)
  VALUES
    (settlement_row.world_id, 'population.food_daily', 1,
     jsonb_build_object('settlementId', p_settlement_id, 'gameDay', next_day / 1440),
     next_day, 'population-food:' || p_settlement_id::text || ':day:' || (next_day / 1440)::text)
  ON CONFLICT (idempotency_key) DO NOTHING
  RETURNING id INTO job_id;

  IF job_id IS NULL THEN
    SELECT id INTO job_id FROM game.scheduled_jobs
     WHERE idempotency_key = 'population-food:' || p_settlement_id::text || ':day:' || (next_day / 1440)::text;
  END IF;
  RETURN job_id;
END;
$$;

CREATE TRIGGER settlement_food_daily_ledger_immutable
BEFORE UPDATE OR DELETE ON game.settlement_food_daily_ledger
FOR EACH ROW EXECUTE FUNCTION game.prevent_immutable_record_mutation();

