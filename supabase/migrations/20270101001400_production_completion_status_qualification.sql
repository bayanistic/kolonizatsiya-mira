-- Qualify columns that overlap with table-returning OUT parameter names.
CREATE OR REPLACE FUNCTION game.complete_production_cycle(p_cycle_id uuid)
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
    SELECT reservation.reservation_id FROM game.production_cycle_reservations reservation
     WHERE reservation.cycle_id = cycle_row.id ORDER BY reservation.reservation_id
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
    SELECT good.* INTO good_row FROM game.goods_catalog good WHERE good.id = output_row.good_id AND good.status = 'available' FOR SHARE;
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

CREATE OR REPLACE FUNCTION game.cancel_production_cycle(p_cycle_id uuid, p_reason text DEFAULT 'cancelled by player')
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
    SELECT reservation.reservation_id FROM game.production_cycle_reservations reservation
     WHERE reservation.cycle_id = cycle_row.id ORDER BY reservation.reservation_id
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
   WHERE id = cycle_row.scheduled_job_id AND game.scheduled_jobs.status IN ('pending', 'retry_wait');

  RETURN QUERY SELECT cycle_row.id, cycle_row.status, true;
END;
$$;


