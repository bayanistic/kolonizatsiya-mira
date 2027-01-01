-- Production domain: recipes, staffed cycles, stock reservations and durable completion.
-- Recipe values remain data-driven; no unbalanced live recipes are activated here.

CREATE TABLE game.production_recipes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL,
  version integer NOT NULL CHECK (version > 0),
  name text NOT NULL,
  description text NOT NULL DEFAULT '',
  building_type_id uuid NOT NULL REFERENCES game.building_types(id) ON DELETE RESTRICT,
  workers_required integer NOT NULL CHECK (workers_required > 0),
  duration_ticks bigint NOT NULL CHECK (duration_ticks > 0),
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'active', 'retired')),
  catalog_version integer NOT NULL DEFAULT 1 CHECK (catalog_version > 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (code, version),
  CHECK (status <> 'active' OR workers_required > 0)
);

CREATE TABLE game.production_recipe_inputs (
  recipe_id uuid NOT NULL REFERENCES game.production_recipes(id) ON DELETE RESTRICT,
  good_id uuid NOT NULL REFERENCES game.goods_catalog(id) ON DELETE RESTRICT,
  quantity numeric(20,3) NOT NULL CHECK (quantity > 0),
  PRIMARY KEY (recipe_id, good_id)
);

CREATE TABLE game.production_recipe_outputs (
  recipe_id uuid NOT NULL REFERENCES game.production_recipes(id) ON DELETE RESTRICT,
  good_id uuid NOT NULL REFERENCES game.goods_catalog(id) ON DELETE RESTRICT,
  quantity numeric(20,3) NOT NULL CHECK (quantity > 0),
  shelf_life_ticks bigint CHECK (shelf_life_ticks IS NULL OR shelf_life_ticks > 0),
  PRIMARY KEY (recipe_id, good_id)
);

CREATE TABLE game.production_cycles (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  settlement_id uuid NOT NULL REFERENCES game.settlements(id) ON DELETE RESTRICT,
  building_id uuid NOT NULL REFERENCES game.settlement_buildings(id) ON DELETE RESTRICT,
  recipe_id uuid NOT NULL REFERENCES game.production_recipes(id) ON DELETE RESTRICT,
  recipe_version integer NOT NULL CHECK (recipe_version > 0),
  workers_assigned integer NOT NULL CHECK (workers_assigned > 0),
  status text NOT NULL DEFAULT 'running'
    CHECK (status IN ('running', 'completed', 'cancelled', 'failed')),
  started_tick bigint NOT NULL CHECK (started_tick >= 0),
  completes_tick bigint NOT NULL CHECK (completes_tick > started_tick),
  scheduled_job_id uuid REFERENCES game.scheduled_jobs(id) ON DELETE RESTRICT,
  idempotency_key text NOT NULL UNIQUE,
  created_at timestamptz NOT NULL DEFAULT now(),
  completed_at timestamptz,
  cancelled_at timestamptz,
  failure_reason text
);
CREATE UNIQUE INDEX production_one_running_cycle_per_building
  ON game.production_cycles (building_id) WHERE status = 'running';
CREATE INDEX production_cycles_settlement_history
  ON game.production_cycles (settlement_id, created_at DESC, id DESC);
CREATE INDEX production_cycles_due
  ON game.production_cycles (completes_tick)
  WHERE status = 'running';

CREATE TABLE game.production_cycle_reservations (
  cycle_id uuid NOT NULL REFERENCES game.production_cycles(id) ON DELETE RESTRICT,
  reservation_id uuid NOT NULL UNIQUE REFERENCES game.inventory_reservations(id) ON DELETE RESTRICT,
  good_id uuid NOT NULL REFERENCES game.goods_catalog(id) ON DELETE RESTRICT,
  quantity numeric(20,3) NOT NULL CHECK (quantity > 0),
  PRIMARY KEY (cycle_id, reservation_id)
);

CREATE TABLE game.production_cycle_outputs (
  cycle_id uuid NOT NULL REFERENCES game.production_cycles(id) ON DELETE RESTRICT,
  batch_id uuid NOT NULL UNIQUE REFERENCES game.inventory_batches(id) ON DELETE RESTRICT,
  good_id uuid NOT NULL REFERENCES game.goods_catalog(id) ON DELETE RESTRICT,
  quantity numeric(20,3) NOT NULL CHECK (quantity > 0),
  PRIMARY KEY (cycle_id, good_id)
);

CREATE FUNCTION game.start_production_cycle(
  p_settlement_id uuid,
  p_building_id uuid,
  p_recipe_id uuid,
  p_idempotency_key text
) RETURNS TABLE(cycle_id uuid, status text, completes_tick bigint, workers_assigned integer, applied boolean)
LANGUAGE plpgsql AS $$
DECLARE
  building_row game.settlement_buildings%ROWTYPE;
  recipe_row game.production_recipes%ROWTYPE;
  population_row game.settlement_population%ROWTYPE;
  current_tick bigint;
  new_cycle_id uuid;
  input_row record;
  batch_row record;
  remaining numeric(20,3);
  available numeric(20,3);
  reserve_amount numeric(20,3);
  reservation_result record;
  job_id uuid;
BEGIN
  IF p_idempotency_key IS NULL OR length(trim(p_idempotency_key)) = 0 THEN
    RAISE EXCEPTION 'production idempotency key is required' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO building_row
    FROM game.settlement_buildings
   WHERE id = p_building_id AND settlement_id = p_settlement_id
   FOR UPDATE;
  IF NOT FOUND OR building_row.status <> 'active' THEN
    RAISE EXCEPTION 'active settlement building not found' USING ERRCODE = '23514';
  END IF;

  SELECT * INTO population_row
    FROM game.settlement_population
   WHERE settlement_id = p_settlement_id
   FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'settlement population not initialized' USING ERRCODE = '23514'; END IF;

  SELECT * INTO recipe_row
    FROM game.production_recipes
   WHERE id = p_recipe_id AND status = 'active'
   FOR SHARE;
  IF NOT FOUND OR recipe_row.building_type_id <> building_row.building_type_id THEN
    RAISE EXCEPTION 'recipe is not available for this building' USING ERRCODE = '23514';
  END IF;

  SELECT * INTO STRICT input_row
    FROM game.production_recipe_outputs
   WHERE recipe_id = p_recipe_id
   LIMIT 1;

  -- Retry with the same key returns the original cycle, never allocates workers twice.
  SELECT * INTO STRICT building_row
    FROM game.settlement_buildings
   WHERE id = p_building_id
   FOR UPDATE;
  IF EXISTS (SELECT 1 FROM game.production_cycles WHERE idempotency_key = p_idempotency_key) THEN
    RETURN QUERY
      SELECT cycle.id, cycle.status, cycle.completes_tick, cycle.workers_assigned, false
      FROM game.production_cycles cycle
      WHERE cycle.idempotency_key = p_idempotency_key
        AND cycle.settlement_id = p_settlement_id
        AND cycle.building_id = p_building_id
        AND cycle.recipe_id = p_recipe_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'production idempotency key reused with different request' USING ERRCODE = '23505';
    END IF;
    RETURN;
  END IF;

  IF population_row.available_workforce < recipe_row.workers_required THEN
    RAISE EXCEPTION 'insufficient available workforce' USING ERRCODE = '23514';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM game.production_recipe_inputs WHERE recipe_id = p_recipe_id)
     OR NOT EXISTS (SELECT 1 FROM game.production_recipe_outputs WHERE recipe_id = p_recipe_id) THEN
    RAISE EXCEPTION 'production recipe must define inputs and outputs' USING ERRCODE = '23514';
  END IF;

  current_tick := game.current_world_tick(
    (SELECT world_id FROM game.settlements WHERE id = p_settlement_id)
  );
  new_cycle_id := gen_random_uuid();

  INSERT INTO game.production_cycles
    (id, settlement_id, building_id, recipe_id, recipe_version, workers_assigned,
     started_tick, completes_tick, idempotency_key)
  VALUES
    (new_cycle_id, p_settlement_id, p_building_id, p_recipe_id, recipe_row.version,
     recipe_row.workers_required, current_tick, current_tick + recipe_row.duration_ticks,
     p_idempotency_key);

  FOR input_row IN
    SELECT recipe_input.good_id, recipe_input.quantity
      FROM game.production_recipe_inputs recipe_input
     WHERE recipe_input.recipe_id = p_recipe_id
     ORDER BY recipe_input.good_id
  LOOP
    remaining := input_row.quantity;
    FOR batch_row IN
      SELECT batch.id, batch.storage_location_id,
             game.inventory_batch_balance(batch.id) - game.inventory_batch_reserved(batch.id) AS available
        FROM game.inventory_batches batch
        JOIN game.storage_locations storage ON storage.id = batch.storage_location_id
        JOIN game.asset_owners owner ON owner.id = storage.asset_owner_id
       WHERE owner.settlement_id = p_settlement_id
         AND storage.status = 'active'
         AND batch.good_id = input_row.good_id
         AND game.inventory_batch_balance(batch.id) > game.inventory_batch_reserved(batch.id)
         AND (batch.expires_tick IS NULL OR batch.expires_tick > current_tick)
       ORDER BY batch.expires_tick NULLS LAST, batch.produced_tick NULLS LAST, batch.created_at, batch.id
       FOR UPDATE OF batch
    LOOP
      EXIT WHEN remaining <= 0;
      available := batch_row.available;
      reserve_amount := LEAST(remaining, available);
      SELECT * INTO reservation_result
        FROM game.reserve_inventory(
          batch_row.id, reserve_amount, 'production_cycle', new_cycle_id::text,
          'production:' || new_cycle_id::text || ':input:' || input_row.good_id::text || ':' || batch_row.id::text
        );
      INSERT INTO game.production_cycle_reservations (cycle_id, reservation_id, good_id, quantity)
      VALUES (new_cycle_id, reservation_result.reservation_id, input_row.good_id, reserve_amount);
      remaining := remaining - reserve_amount;
    END LOOP;
    IF remaining > 0 THEN
      RAISE EXCEPTION 'insufficient unreserved input stock for good %', input_row.good_id USING ERRCODE = '23514';
    END IF;
  END LOOP;

  UPDATE game.settlement_population
     SET assigned_workers = assigned_workers + recipe_row.workers_required,
         version = version + 1,
         updated_at = clock_timestamp()
   WHERE settlement_id = p_settlement_id;

  INSERT INTO game.scheduled_jobs
    (world_id, job_type, handler_version, payload, due_game_tick, idempotency_key)
  SELECT settlement.world_id, 'production.complete', 1,
         jsonb_build_object('productionCycleId', new_cycle_id),
         current_tick + recipe_row.duration_ticks,
         'production-cycle:' || new_cycle_id::text || ':complete'
    FROM game.settlements settlement
   WHERE settlement.id = p_settlement_id
  RETURNING id INTO job_id;

  UPDATE game.production_cycles SET scheduled_job_id = job_id WHERE id = new_cycle_id;

  INSERT INTO game.audit_events (world_id, action, entity_type, entity_id, metadata)
  SELECT settlement.world_id, 'production.cycle.started', 'production_cycle', new_cycle_id,
         jsonb_build_object('buildingId', p_building_id, 'recipeId', p_recipe_id,
                            'workersAssigned', recipe_row.workers_required)
    FROM game.settlements settlement WHERE settlement.id = p_settlement_id;

  INSERT INTO game.outbox_events
    (world_id, aggregate_type, aggregate_id, event_type, payload, deduplication_key)
  SELECT settlement.world_id, 'production_cycle', new_cycle_id, 'production.cycle.started',
         jsonb_build_object('settlementId', p_settlement_id, 'buildingId', p_building_id,
                            'recipeId', p_recipe_id),
         'production-cycle:' || new_cycle_id::text || ':started'
    FROM game.settlements settlement WHERE settlement.id = p_settlement_id;

  RETURN QUERY SELECT new_cycle_id, 'running'::text,
    current_tick + recipe_row.duration_ticks, recipe_row.workers_required, true;
END;
$$;

CREATE FUNCTION game.complete_production_cycle(p_cycle_id uuid)
RETURNS TABLE(cycle_id uuid, status text, applied boolean)
LANGUAGE plpgsql AS $$
DECLARE
  cycle_row game.production_cycles%ROWTYPE;
  reservation_row record;
  output_row record;
  storage_id uuid;
  new_batch_id uuid;
  current_tick bigint;
  good_row game.goods_catalog%ROWTYPE;
  resolution record;
BEGIN
  SELECT * INTO cycle_row FROM game.production_cycles WHERE id = p_cycle_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'production cycle not found' USING ERRCODE = 'P0002'; END IF;
  IF cycle_row.status = 'completed' THEN
    RETURN QUERY SELECT cycle_row.id, cycle_row.status, false;
    RETURN;
  END IF;
  IF cycle_row.status <> 'running' THEN
    RAISE EXCEPTION 'production cycle is not running' USING ERRCODE = '23514';
  END IF;

  current_tick := game.current_world_tick(
    (SELECT world_id FROM game.settlements WHERE id = cycle_row.settlement_id)
  );
  IF current_tick < cycle_row.completes_tick THEN
    RAISE EXCEPTION 'production cycle is not due yet' USING ERRCODE = '23514';
  END IF;

  FOR reservation_row IN
    SELECT reservation_id FROM game.production_cycle_reservations
     WHERE cycle_id = cycle_row.id ORDER BY reservation_id
  LOOP
    SELECT * INTO resolution
      FROM game.resolve_inventory_reservation(
        reservation_row.reservation_id, 'consume',
        'production:' || cycle_row.id::text || ':consume:' || reservation_row.reservation_id::text
      );
  END LOOP;

  SELECT storage.id INTO storage_id
    FROM game.storage_locations storage
    JOIN game.asset_owners owner ON owner.id = storage.asset_owner_id
   WHERE owner.settlement_id = cycle_row.settlement_id AND storage.status = 'active'
   ORDER BY CASE WHEN storage.code = 'main' THEN 0 ELSE 1 END, storage.created_at, storage.id
   LIMIT 1
   FOR UPDATE OF storage;
  IF storage_id IS NULL THEN RAISE EXCEPTION 'settlement has no active storage location' USING ERRCODE = '23514'; END IF;

  FOR output_row IN
    SELECT good_id, quantity, shelf_life_ticks
      FROM game.production_recipe_outputs WHERE recipe_id = cycle_row.recipe_id
      ORDER BY good_id
  LOOP
    SELECT * INTO good_row FROM game.goods_catalog WHERE id = output_row.good_id AND status = 'available' FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'production output good is no longer available' USING ERRCODE = '23514'; END IF;

    INSERT INTO game.inventory_batches
      (storage_location_id, good_id, quantity, quality, produced_tick, expires_tick,
       source_type, source_id, idempotency_key)
    VALUES
      (storage_id, good_row.id, output_row.quantity, good_row.quality_min, current_tick,
       CASE WHEN COALESCE(output_row.shelf_life_ticks, good_row.default_shelf_life_ticks) IS NULL
            THEN NULL ELSE current_tick + COALESCE(output_row.shelf_life_ticks, good_row.default_shelf_life_ticks) END,
       'production_cycle', cycle_row.id::text,
       'production:' || cycle_row.id::text || ':output:' || good_row.id::text)
    RETURNING id INTO new_batch_id;

    PERFORM game.post_inventory_movement(
      new_batch_id, 'receipt', output_row.quantity, 'production_cycle', cycle_row.id::text,
      'production:' || cycle_row.id::text || ':output-receipt:' || good_row.id::text,
      jsonb_build_object('recipeId', cycle_row.recipe_id)
    );

    INSERT INTO game.production_cycle_outputs (cycle_id, batch_id, good_id, quantity)
    VALUES (cycle_row.id, new_batch_id, good_row.id, output_row.quantity);
  END LOOP;

  UPDATE game.settlement_population
     SET assigned_workers = assigned_workers - cycle_row.workers_assigned,
         version = version + 1,
         updated_at = clock_timestamp()
   WHERE settlement_id = cycle_row.settlement_id
     AND assigned_workers >= cycle_row.workers_assigned;
  IF NOT FOUND THEN RAISE EXCEPTION 'production worker allocation is inconsistent' USING ERRCODE = '23514'; END IF;

  UPDATE game.production_cycles
     SET status = 'completed', completed_at = clock_timestamp()
   WHERE id = cycle_row.id
  RETURNING * INTO cycle_row;

  INSERT INTO game.audit_events (world_id, action, entity_type, entity_id, metadata)
  SELECT settlement.world_id, 'production.cycle.completed', 'production_cycle', cycle_row.id,
         jsonb_build_object('workersReleased', cycle_row.workers_assigned)
    FROM game.settlements settlement WHERE settlement.id = cycle_row.settlement_id;

  INSERT INTO game.outbox_events
    (world_id, aggregate_type, aggregate_id, event_type, payload, deduplication_key)
  SELECT settlement.world_id, 'production_cycle', cycle_row.id, 'production.cycle.completed',
         jsonb_build_object('settlementId', cycle_row.settlement_id),
         'production-cycle:' || cycle_row.id::text || ':completed'
    FROM game.settlements settlement WHERE settlement.id = cycle_row.settlement_id;

  RETURN QUERY SELECT cycle_row.id, cycle_row.status, true;
END;
$$;

CREATE FUNCTION game.cancel_production_cycle(p_cycle_id uuid, p_reason text DEFAULT 'cancelled by player')
RETURNS TABLE(cycle_id uuid, status text, applied boolean)
LANGUAGE plpgsql AS $$
DECLARE
  cycle_row game.production_cycles%ROWTYPE;
  reservation_row record;
BEGIN
  SELECT * INTO cycle_row FROM game.production_cycles WHERE id = p_cycle_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'production cycle not found' USING ERRCODE = 'P0002'; END IF;
  IF cycle_row.status <> 'running' THEN
    RETURN QUERY SELECT cycle_row.id, cycle_row.status, false;
    RETURN;
  END IF;

  FOR reservation_row IN
    SELECT reservation_id FROM game.production_cycle_reservations
     WHERE cycle_id = cycle_row.id ORDER BY reservation_id
  LOOP
    PERFORM game.resolve_inventory_reservation(
      reservation_row.reservation_id, 'release',
      'production:' || cycle_row.id::text || ':release:' || reservation_row.reservation_id::text
    );
  END LOOP;

  UPDATE game.settlement_population
     SET assigned_workers = assigned_workers - cycle_row.workers_assigned,
         version = version + 1,
         updated_at = clock_timestamp()
   WHERE settlement_id = cycle_row.settlement_id
     AND assigned_workers >= cycle_row.workers_assigned;
  IF NOT FOUND THEN RAISE EXCEPTION 'production worker allocation is inconsistent' USING ERRCODE = '23514'; END IF;

  UPDATE game.production_cycles
     SET status = 'cancelled', cancelled_at = clock_timestamp(), failure_reason = left(p_reason, 500)
   WHERE id = cycle_row.id
  RETURNING * INTO cycle_row;

  UPDATE game.scheduled_jobs
     SET status = 'cancelled', updated_at = clock_timestamp()
   WHERE id = cycle_row.scheduled_job_id AND status IN ('pending', 'retry_wait');

  RETURN QUERY SELECT cycle_row.id, cycle_row.status, true;
END;
$$;

COMMENT ON TABLE game.production_recipes IS
  'Versioned data-driven recipes. Activating a recipe requires a separate balance review.';
COMMENT ON TABLE game.production_cycles IS
  'A manually started production cycle reserves inputs and workers until completion or cancellation.';
COMMENT ON FUNCTION game.start_production_cycle IS
  'Atomically validates staffing and building, reserves FEFO input batches, allocates workers and schedules offline completion.';
COMMENT ON FUNCTION game.complete_production_cycle IS
  'Consumes reserved inputs and creates output batches exactly once in the same transaction that releases workers.';
