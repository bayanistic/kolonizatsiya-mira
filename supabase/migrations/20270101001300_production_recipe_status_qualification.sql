-- Qualify recipe status because the table-returning function also exposes an OUT column named status.
CREATE OR REPLACE FUNCTION game.start_production_cycle(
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
   WHERE production_recipes.id = p_recipe_id AND production_recipes.status = 'active'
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


