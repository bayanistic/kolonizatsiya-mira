-- Daily food upkeep: deterministic game-day accounting, reservation-safe stock consumption,
-- and explicit shortages. Health, mortality and migration penalties are intentionally deferred
-- until the economic balance model has been simulated.

CREATE TABLE game.settlement_needs_state (
  settlement_id uuid PRIMARY KEY REFERENCES game.settlements(id) ON DELETE RESTRICT,
  last_food_day bigint NOT NULL DEFAULT -1 CHECK (last_food_day >= -1),
  food_shortage_days bigint NOT NULL DEFAULT 0 CHECK (food_shortage_days >= 0),
  cumulative_food_deficit numeric(20,3) NOT NULL DEFAULT 0 CHECK (cumulative_food_deficit >= 0),
  last_food_required numeric(20,3) NOT NULL DEFAULT 0 CHECK (last_food_required >= 0),
  last_food_consumed numeric(20,3) NOT NULL DEFAULT 0 CHECK (last_food_consumed >= 0),
  last_food_deficit numeric(20,3) NOT NULL DEFAULT 0 CHECK (last_food_deficit >= 0),
  food_status text NOT NULL DEFAULT 'secure' CHECK (food_status IN ('secure', 'shortage')),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE game.population_upkeep_rules (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL,
  version integer NOT NULL CHECK (version > 0),
  food_good_category text NOT NULL,
  food_per_resident_per_day numeric(12,3) NOT NULL CHECK (food_per_resident_per_day > 0),
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'active', 'retired')),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (code, version)
);

CREATE TABLE game.settlement_food_daily_ledger (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  settlement_id uuid NOT NULL REFERENCES game.settlements(id) ON DELETE RESTRICT,
  game_day bigint NOT NULL CHECK (game_day >= 0),
  population_count integer NOT NULL CHECK (population_count >= 0),
  food_required numeric(20,3) NOT NULL CHECK (food_required >= 0),
  food_consumed numeric(20,3) NOT NULL CHECK (food_consumed >= 0),
  food_deficit numeric(20,3) NOT NULL CHECK (food_deficit >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (settlement_id, game_day),
  CHECK (food_consumed + food_deficit = food_required)
);
CREATE INDEX settlement_food_daily_history
  ON game.settlement_food_daily_ledger (settlement_id, game_day DESC);

INSERT INTO game.population_upkeep_rules
  (code, version, food_good_category, food_per_resident_per_day, status)
VALUES
  ('basic_food_ration', 1, 'food', 0.250, 'active')
ON CONFLICT (code, version) DO NOTHING;

CREATE FUNCTION game.schedule_settlement_food_upkeep(p_settlement_id uuid)
RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE
  settlement_row game.settlements%ROWTYPE;
  current_tick bigint;
  next_day bigint;
  job_id uuid;
BEGIN
  SELECT * INTO settlement_row FROM game.settlements WHERE id = p_settlement_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'settlement not found' USING ERRCODE = 'P0002'; END IF;
  current_tick := game.current_world_tick(settlement_row.world_id);
  next_day := (current_tick / 1440 + 1) * 1440;

  INSERT INTO game.settlement_needs_state (settlement_id)
  VALUES (p_settlement_id) ON CONFLICT (settlement_id) DO NOTHING;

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

CREATE FUNCTION game.process_settlement_food_day(
  p_settlement_id uuid,
  p_game_day bigint
) RETURNS TABLE(settlement_id uuid, game_day bigint, population_count integer,
                food_required numeric, food_consumed numeric, food_deficit numeric,
                food_status text, applied boolean)
LANGUAGE plpgsql AS $$
DECLARE
  settlement_row game.settlements%ROWTYPE;
  population_row game.settlement_population%ROWTYPE;
  needs_row game.settlement_needs_state%ROWTYPE;
  rule_row game.population_upkeep_rules%ROWTYPE;
  batch_row record;
  required_amount numeric(20,3);
  remaining numeric(20,3);
  consumed_amount numeric(20,3) := 0;
  take_amount numeric(20,3);
  current_tick bigint;
  resulting_status text;
BEGIN
  IF p_game_day < 1 THEN RAISE EXCEPTION 'game day must be positive' USING ERRCODE = '22023'; END IF;

  SELECT * INTO settlement_row FROM game.settlements
   WHERE id = p_settlement_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'settlement not found' USING ERRCODE = 'P0002'; END IF;

  SELECT * INTO needs_row FROM game.settlement_needs_state
   WHERE settlement_id = p_settlement_id FOR UPDATE;
  IF NOT FOUND THEN
    INSERT INTO game.settlement_needs_state (settlement_id)
    VALUES (p_settlement_id) RETURNING * INTO needs_row;
  END IF;

  IF needs_row.last_food_day >= p_game_day THEN
    RETURN QUERY SELECT p_settlement_id, p_game_day,
      (SELECT population_total FROM game.settlement_population WHERE settlement_id = p_settlement_id),
      needs_row.last_food_required, needs_row.last_food_consumed, needs_row.last_food_deficit,
      needs_row.food_status, false;
    RETURN;
  END IF;

  -- Enforce sequential catch-up so an offline settlement cannot skip days.
  IF p_game_day <> needs_row.last_food_day + 1 THEN
    RAISE EXCEPTION 'food upkeep days must be processed sequentially; expected %, received %',
      needs_row.last_food_day + 1, p_game_day USING ERRCODE = '23514';
  END IF;

  SELECT * INTO population_row FROM game.settlement_population
   WHERE settlement_id = p_settlement_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'settlement population not initialized' USING ERRCODE = '23514'; END IF;

  SELECT * INTO rule_row FROM game.population_upkeep_rules
   WHERE code = 'basic_food_ration' AND status = 'active'
   ORDER BY version DESC LIMIT 1 FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'no active food upkeep rule' USING ERRCODE = '23514'; END IF;

  required_amount := (population_row.population_total * rule_row.food_per_resident_per_day)::numeric(20,3);
  remaining := required_amount;
  current_tick := p_game_day * 1440;

  -- Consume only finished food (category=food), in FEFO order. Reserved stock is untouchable.
  FOR batch_row IN
    SELECT batch.id,
           game.inventory_batch_balance(batch.id) - game.inventory_batch_reserved(batch.id) AS available
      FROM game.inventory_batches batch
      JOIN game.storage_locations storage ON storage.id = batch.storage_location_id
      JOIN game.asset_owners owner ON owner.id = storage.asset_owner_id
      JOIN game.goods_catalog good ON good.id = batch.good_id
     WHERE owner.settlement_id = p_settlement_id
       AND storage.status = 'active'
       AND good.category = rule_row.food_good_category
       AND game.inventory_batch_balance(batch.id) > game.inventory_batch_reserved(batch.id)
       AND (batch.expires_tick IS NULL OR batch.expires_tick > current_tick)
     ORDER BY batch.expires_tick NULLS LAST, batch.produced_tick NULLS LAST,
              batch.created_at, batch.id
     FOR UPDATE OF batch
  LOOP
    EXIT WHEN remaining <= 0;
    take_amount := LEAST(remaining, batch_row.available);
    IF take_amount <= 0 THEN CONTINUE; END IF;

    PERFORM game.post_inventory_movement(
      batch_row.id, 'consumption', -take_amount, 'population_upkeep',
      p_settlement_id::text,
      'population-food:' || p_settlement_id::text || ':day:' || p_game_day::text || ':batch:' || batch_row.id::text,
      jsonb_build_object('gameDay', p_game_day, 'population', population_row.population_total)
    );
    remaining := remaining - take_amount;
    consumed_amount := consumed_amount + take_amount;
  END LOOP;

  INSERT INTO game.settlement_food_daily_ledger
    (settlement_id, game_day, population_count, food_required, food_consumed, food_deficit)
  VALUES
    (p_settlement_id, p_game_day, population_row.population_total,
     required_amount, consumed_amount, required_amount - consumed_amount);

  resulting_status := CASE WHEN remaining > 0 THEN 'shortage' ELSE 'secure' END;
  UPDATE game.settlement_needs_state
     SET last_food_day = p_game_day,
         food_shortage_days = food_shortage_days + CASE WHEN remaining > 0 THEN 1 ELSE 0 END,
         cumulative_food_deficit = cumulative_food_deficit + remaining,
         last_food_required = required_amount,
         last_food_consumed = consumed_amount,
         last_food_deficit = remaining,
         food_status = resulting_status,
         updated_at = clock_timestamp()
   WHERE settlement_id = p_settlement_id;

  INSERT INTO game.audit_events (world_id, action, entity_type, entity_id, metadata)
  VALUES (settlement_row.world_id, 'population.food_upkeep.processed', 'settlement',
          p_settlement_id,
          jsonb_build_object('gameDay', p_game_day, 'population', population_row.population_total,
                             'required', required_amount, 'consumed', consumed_amount,
                             'deficit', remaining));

  INSERT INTO game.outbox_events
    (world_id, aggregate_type, aggregate_id, event_type, payload, deduplication_key)
  VALUES
    (settlement_row.world_id, 'settlement', p_settlement_id, 'population.food_upkeep.processed',
     jsonb_build_object('gameDay', p_game_day, 'required', required_amount,
                        'consumed', consumed_amount, 'deficit', remaining),
     'population-food:' || p_settlement_id::text || ':day:' || p_game_day::text || ':event');

  -- Schedule the next game day from the processed day, not wall-clock time.
  INSERT INTO game.scheduled_jobs
    (world_id, job_type, handler_version, payload, due_game_tick, idempotency_key)
  VALUES
    (settlement_row.world_id, 'population.food_daily', 1,
     jsonb_build_object('settlementId', p_settlement_id, 'gameDay', p_game_day + 1),
     (p_game_day + 1) * 1440,
     'population-food:' || p_settlement_id::text || ':day:' || (p_game_day + 1)::text)
  ON CONFLICT (idempotency_key) DO NOTHING;

  RETURN QUERY SELECT p_settlement_id, p_game_day, population_row.population_total,
    required_amount, consumed_amount, required_amount - consumed_amount,
    resulting_status, true;
END;
$$;

CREATE FUNCTION game.initialize_settlement_food_upkeep_trigger()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  PERFORM game.schedule_settlement_food_upkeep(NEW.settlement_id);
  RETURN NEW;
END;
$$;

CREATE TRIGGER settlement_initialization_schedule_food
AFTER INSERT ON game.settlement_initializations
FOR EACH ROW EXECUTE FUNCTION game.initialize_settlement_food_upkeep_trigger();

-- Backfill settlements that existed before this upkeep system was installed.
DO $$
DECLARE settlement_record record;
BEGIN
  FOR settlement_record IN
    SELECT settlement.id FROM game.settlements settlement
    JOIN game.settlement_initializations initialization ON initialization.settlement_id = settlement.id
  LOOP
    PERFORM game.schedule_settlement_food_upkeep(settlement_record.id);
  END LOOP;
END;
$$;

COMMENT ON TABLE game.settlement_food_daily_ledger IS
  'Immutable daily food requirement, actual consumption and deficit. One row per settlement and game day.';
COMMENT ON TABLE game.settlement_needs_state IS
  'Current food security state. Shortages are recorded but do not cause mortality until calibrated consequences are approved.';
COMMENT ON TABLE game.population_upkeep_rules IS
  'Versioned, data-driven population upkeep rates; active values remain provisional pending long-horizon simulation.';
