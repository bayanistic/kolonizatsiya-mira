-- Transactional, offline construction projects.
-- Blueprint values are versioned game data and remain provisional until economy simulation.

CREATE TABLE game.construction_blueprints (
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
  UNIQUE (code, version)
);

CREATE TABLE game.construction_blueprint_costs (
  blueprint_id uuid NOT NULL REFERENCES game.construction_blueprints(id) ON DELETE RESTRICT,
  good_id uuid NOT NULL REFERENCES game.goods_catalog(id) ON DELETE RESTRICT,
  quantity numeric(20,3) NOT NULL CHECK (quantity > 0),
  PRIMARY KEY (blueprint_id, good_id)
);

CREATE TABLE game.construction_projects (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  settlement_id uuid NOT NULL REFERENCES game.settlements(id) ON DELETE RESTRICT,
  building_id uuid NOT NULL UNIQUE REFERENCES game.settlement_buildings(id) ON DELETE RESTRICT,
  blueprint_id uuid NOT NULL REFERENCES game.construction_blueprints(id) ON DELETE RESTRICT,
  blueprint_version integer NOT NULL CHECK (blueprint_version > 0),
  workers_assigned integer NOT NULL CHECK (workers_assigned > 0),
  status text NOT NULL DEFAULT 'running'
    CHECK (status IN ('running', 'completed', 'cancelled', 'failed')),
  started_tick bigint NOT NULL CHECK (started_tick >= 0),
  completes_tick bigint NOT NULL CHECK (completes_tick > started_tick),
  scheduled_job_id uuid REFERENCES game.scheduled_jobs(id) ON DELETE RESTRICT,
  idempotency_key text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  completed_at timestamptz,
  cancelled_at timestamptz,
  failure_reason text,
  UNIQUE (settlement_id, idempotency_key)
);
CREATE INDEX construction_projects_settlement_history
  ON game.construction_projects (settlement_id, created_at DESC, id DESC);
CREATE INDEX construction_projects_due
  ON game.construction_projects (completes_tick)
  WHERE status = 'running';

CREATE TABLE game.construction_project_reservations (
  project_id uuid NOT NULL REFERENCES game.construction_projects(id) ON DELETE RESTRICT,
  reservation_id uuid NOT NULL UNIQUE REFERENCES game.inventory_reservations(id) ON DELETE RESTRICT,
  good_id uuid NOT NULL REFERENCES game.goods_catalog(id) ON DELETE RESTRICT,
  quantity numeric(20,3) NOT NULL CHECK (quantity > 0),
  PRIMARY KEY (project_id, reservation_id)
);

CREATE FUNCTION game.start_construction_project(
  p_settlement_id uuid,
  p_blueprint_id uuid,
  p_idempotency_key text
) RETURNS TABLE(project_id uuid, building_id uuid, status text, completes_tick bigint,
                workers_assigned integer, applied boolean)
LANGUAGE plpgsql AS $$
DECLARE
  settlement_row game.settlements%ROWTYPE;
  blueprint_row game.construction_blueprints%ROWTYPE;
  population_row game.settlement_population%ROWTYPE;
  building_type_row game.building_types%ROWTYPE;
  new_building_id uuid;
  new_project_id uuid;
  current_tick bigint;
  input_row record;
  batch_row record;
  remaining numeric(20,3);
  reserve_amount numeric(20,3);
  reservation_result record;
  job_id uuid;
  existing_project game.construction_projects%ROWTYPE;
BEGIN
  IF p_idempotency_key IS NULL OR length(trim(p_idempotency_key)) < 8
     OR length(p_idempotency_key) > 128 THEN
    RAISE EXCEPTION 'construction idempotency key must be 8-128 characters' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO existing_project
    FROM game.construction_projects
   WHERE settlement_id = p_settlement_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF existing_project.blueprint_id <> p_blueprint_id THEN
      RAISE EXCEPTION 'construction idempotency key reused with different request' USING ERRCODE = '23505';
    END IF;
    RETURN QUERY SELECT existing_project.id, existing_project.building_id,
      existing_project.status, existing_project.completes_tick,
      existing_project.workers_assigned, false;
    RETURN;
  END IF;

  SELECT * INTO settlement_row
    FROM game.settlements WHERE id = p_settlement_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'settlement not found' USING ERRCODE = 'P0002'; END IF;

  -- Recheck after the settlement lock so concurrent retries serialize to the original project.
  SELECT * INTO existing_project
    FROM game.construction_projects
   WHERE settlement_id = p_settlement_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF existing_project.blueprint_id <> p_blueprint_id THEN
      RAISE EXCEPTION 'construction idempotency key reused with different request' USING ERRCODE = '23505';
    END IF;
    RETURN QUERY SELECT existing_project.id, existing_project.building_id,
      existing_project.status, existing_project.completes_tick,
      existing_project.workers_assigned, false;
    RETURN;
  END IF;

  SELECT * INTO blueprint_row
    FROM game.construction_blueprints
   WHERE id = p_blueprint_id AND status = 'active'
   FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'construction blueprint is unavailable' USING ERRCODE = '23514'; END IF;

  SELECT * INTO building_type_row
    FROM game.building_types
   WHERE id = blueprint_row.building_type_id AND status = 'available'
   FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'building type is unavailable' USING ERRCODE = '23514'; END IF;

  SELECT * INTO population_row
    FROM game.settlement_population
   WHERE settlement_id = p_settlement_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'settlement population not initialized' USING ERRCODE = '23514'; END IF;
  IF population_row.available_workforce < blueprint_row.workers_required THEN
    RAISE EXCEPTION 'insufficient available workforce' USING ERRCODE = '23514';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM game.construction_blueprint_costs WHERE blueprint_id = p_blueprint_id
  ) THEN
    RAISE EXCEPTION 'construction blueprint has no material costs' USING ERRCODE = '23514';
  END IF;

  current_tick := game.current_world_tick(settlement_row.world_id);
  new_building_id := gen_random_uuid();
  new_project_id := gen_random_uuid();

  INSERT INTO game.settlement_buildings
    (id, settlement_id, building_type_id, level, status, started_tick)
  VALUES
    (new_building_id, p_settlement_id, blueprint_row.building_type_id, 1, 'constructing', current_tick);

  INSERT INTO game.construction_projects
    (id, settlement_id, building_id, blueprint_id, blueprint_version, workers_assigned,
     started_tick, completes_tick, idempotency_key)
  VALUES
    (new_project_id, p_settlement_id, new_building_id, blueprint_row.id, blueprint_row.version,
     blueprint_row.workers_required, current_tick, current_tick + blueprint_row.duration_ticks,
     p_idempotency_key);

  FOR input_row IN
    SELECT cost.good_id, cost.quantity
      FROM game.construction_blueprint_costs cost
     WHERE cost.blueprint_id = p_blueprint_id
     ORDER BY cost.good_id
  LOOP
    remaining := input_row.quantity;
    FOR batch_row IN
      SELECT batch.id,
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
      reserve_amount := LEAST(remaining, batch_row.available);
      SELECT * INTO reservation_result
        FROM game.reserve_inventory(
          batch_row.id, reserve_amount, 'construction_project', new_project_id::text,
          'construction:' || new_project_id::text || ':input:' || input_row.good_id::text || ':' || batch_row.id::text
        );
      INSERT INTO game.construction_project_reservations
        (project_id, reservation_id, good_id, quantity)
      VALUES (new_project_id, reservation_result.reservation_id, input_row.good_id, reserve_amount);
      remaining := remaining - reserve_amount;
    END LOOP;
    IF remaining > 0 THEN
      RAISE EXCEPTION 'insufficient unreserved construction material %', input_row.good_id
        USING ERRCODE = '23514';
    END IF;
  END LOOP;

  UPDATE game.settlement_population
     SET assigned_workers = assigned_workers + blueprint_row.workers_required,
         version = version + 1,
         updated_at = clock_timestamp()
   WHERE settlement_id = p_settlement_id;

  INSERT INTO game.scheduled_jobs
    (world_id, job_type, handler_version, payload, due_game_tick, idempotency_key)
  VALUES
    (settlement_row.world_id, 'construction.complete', 1,
     jsonb_build_object('constructionProjectId', new_project_id),
     current_tick + blueprint_row.duration_ticks,
     'construction-project:' || new_project_id::text || ':complete')
  RETURNING id INTO job_id;

  UPDATE game.construction_projects SET scheduled_job_id = job_id WHERE id = new_project_id;

  INSERT INTO game.audit_events (world_id, action, entity_type, entity_id, metadata)
  VALUES (settlement_row.world_id, 'construction.project.started', 'construction_project',
          new_project_id,
          jsonb_build_object('settlementId', p_settlement_id, 'buildingId', new_building_id,
                             'blueprintId', p_blueprint_id, 'workersAssigned', blueprint_row.workers_required));

  INSERT INTO game.outbox_events
    (world_id, aggregate_type, aggregate_id, event_type, payload, deduplication_key)
  VALUES
    (settlement_row.world_id, 'construction_project', new_project_id, 'construction.project.started',
     jsonb_build_object('settlementId', p_settlement_id, 'buildingId', new_building_id,
                        'blueprintId', p_blueprint_id),
     'construction-project:' || new_project_id::text || ':started');

  RETURN QUERY SELECT new_project_id, new_building_id, 'running'::text,
    current_tick + blueprint_row.duration_ticks, blueprint_row.workers_required, true;
END;
$$;

CREATE FUNCTION game.complete_construction_project(p_project_id uuid)
RETURNS TABLE(project_id uuid, status text, applied boolean)
LANGUAGE plpgsql AS $$
DECLARE
  project_row game.construction_projects%ROWTYPE;
  settlement_row game.settlements%ROWTYPE;
  reservation_row record;
  resolution record;
  current_tick bigint;
BEGIN
  SELECT * INTO project_row
    FROM game.construction_projects WHERE id = p_project_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'construction project not found' USING ERRCODE = 'P0002'; END IF;
  IF project_row.status = 'completed' THEN
    RETURN QUERY SELECT project_row.id, project_row.status, false;
    RETURN;
  END IF;
  IF project_row.status <> 'running' THEN
    RAISE EXCEPTION 'construction project is not running' USING ERRCODE = '23514';
  END IF;

  SELECT * INTO settlement_row FROM game.settlements WHERE id = project_row.settlement_id;
  current_tick := game.current_world_tick(settlement_row.world_id);
  IF current_tick < project_row.completes_tick THEN
    RAISE EXCEPTION 'construction project is not due yet' USING ERRCODE = '23514';
  END IF;

  FOR reservation_row IN
    SELECT reservation_id FROM game.construction_project_reservations
     WHERE project_id = project_row.id ORDER BY reservation_id
  LOOP
    SELECT * INTO resolution
      FROM game.resolve_inventory_reservation(
        reservation_row.reservation_id, 'consume',
        'construction:' || project_row.id::text || ':consume:' || reservation_row.reservation_id::text
      );
  END LOOP;

  UPDATE game.settlement_buildings
     SET status = 'active', completed_tick = current_tick, updated_at = clock_timestamp()
   WHERE id = project_row.building_id AND status = 'constructing';
  IF NOT FOUND THEN RAISE EXCEPTION 'construction building state is inconsistent' USING ERRCODE = '23514'; END IF;

  UPDATE game.settlement_population
     SET assigned_workers = assigned_workers - project_row.workers_assigned,
         version = version + 1,
         updated_at = clock_timestamp()
   WHERE settlement_id = project_row.settlement_id
     AND assigned_workers >= project_row.workers_assigned;
  IF NOT FOUND THEN RAISE EXCEPTION 'construction worker allocation is inconsistent' USING ERRCODE = '23514'; END IF;

  UPDATE game.construction_projects
     SET status = 'completed', completed_at = clock_timestamp()
   WHERE id = project_row.id
  RETURNING * INTO project_row;

  INSERT INTO game.audit_events (world_id, action, entity_type, entity_id, metadata)
  VALUES (settlement_row.world_id, 'construction.project.completed', 'construction_project',
          project_row.id, jsonb_build_object('buildingId', project_row.building_id,
                                              'workersReleased', project_row.workers_assigned));

  INSERT INTO game.outbox_events
    (world_id, aggregate_type, aggregate_id, event_type, payload, deduplication_key)
  VALUES
    (settlement_row.world_id, 'construction_project', project_row.id, 'construction.project.completed',
     jsonb_build_object('settlementId', project_row.settlement_id, 'buildingId', project_row.building_id),
     'construction-project:' || project_row.id::text || ':completed');

  RETURN QUERY SELECT project_row.id, project_row.status, true;
END;
$$;

CREATE FUNCTION game.cancel_construction_project(
  p_project_id uuid, p_reason text DEFAULT 'cancelled by player'
) RETURNS TABLE(project_id uuid, status text, applied boolean)
LANGUAGE plpgsql AS $$
DECLARE
  project_row game.construction_projects%ROWTYPE;
  settlement_row game.settlements%ROWTYPE;
  reservation_row record;
BEGIN
  SELECT * INTO project_row
    FROM game.construction_projects WHERE id = p_project_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'construction project not found' USING ERRCODE = 'P0002'; END IF;
  IF project_row.status <> 'running' THEN
    RETURN QUERY SELECT project_row.id, project_row.status, false;
    RETURN;
  END IF;

  FOR reservation_row IN
    SELECT reservation_id FROM game.construction_project_reservations
     WHERE project_id = project_row.id ORDER BY reservation_id
  LOOP
    PERFORM game.resolve_inventory_reservation(
      reservation_row.reservation_id, 'release',
      'construction:' || project_row.id::text || ':release:' || reservation_row.reservation_id::text
    );
  END LOOP;

  UPDATE game.settlement_population
     SET assigned_workers = assigned_workers - project_row.workers_assigned,
         version = version + 1,
         updated_at = clock_timestamp()
   WHERE settlement_id = project_row.settlement_id
     AND assigned_workers >= project_row.workers_assigned;
  IF NOT FOUND THEN RAISE EXCEPTION 'construction worker allocation is inconsistent' USING ERRCODE = '23514'; END IF;

  UPDATE game.settlement_buildings
     SET status = 'demolished', updated_at = clock_timestamp()
   WHERE id = project_row.building_id AND status = 'constructing';
  IF NOT FOUND THEN RAISE EXCEPTION 'construction building state is inconsistent' USING ERRCODE = '23514'; END IF;

  UPDATE game.construction_projects
     SET status = 'cancelled', cancelled_at = clock_timestamp(),
         failure_reason = left(COALESCE(p_reason, 'cancelled by player'), 500)
   WHERE id = project_row.id
  RETURNING * INTO project_row;

  UPDATE game.scheduled_jobs
     SET status = 'cancelled', updated_at = clock_timestamp()
   WHERE id = project_row.scheduled_job_id AND status IN ('pending', 'retry_wait');

  SELECT * INTO settlement_row FROM game.settlements WHERE id = project_row.settlement_id;
  INSERT INTO game.audit_events (world_id, action, entity_type, entity_id, metadata)
  VALUES (settlement_row.world_id, 'construction.project.cancelled', 'construction_project',
          project_row.id, jsonb_build_object('buildingId', project_row.building_id,
                                              'workersReleased', project_row.workers_assigned,
                                              'reason', left(COALESCE(p_reason, 'cancelled by player'), 500)));

  INSERT INTO game.outbox_events
    (world_id, aggregate_type, aggregate_id, event_type, payload, deduplication_key)
  VALUES
    (settlement_row.world_id, 'construction_project', project_row.id, 'construction.project.cancelled',
     jsonb_build_object('settlementId', project_row.settlement_id, 'buildingId', project_row.building_id),
     'construction-project:' || project_row.id::text || ':cancelled');

  RETURN QUERY SELECT project_row.id, project_row.status, true;
END;
$$;

-- First construction option. Costs and duration are provisional, versioned balance data.
INSERT INTO game.construction_blueprints
  (code, version, name, description, building_type_id, workers_required, duration_ticks, status, catalog_version)
SELECT 'training_yard_basic', 1, 'Учебный двор',
       'Строительство площадки для будущей системы обучения и развития квалификаций.',
       building.id, 4, 1440, 'active', 1
FROM game.building_types building
WHERE building.code = 'training_yard' AND building.status = 'available'
ON CONFLICT (code, version) DO NOTHING;

INSERT INTO game.construction_blueprint_costs (blueprint_id, good_id, quantity)
SELECT blueprint.id, good.id, cost.quantity
FROM game.construction_blueprints blueprint
JOIN (VALUES ('timber', 4::numeric), ('stone_block', 12::numeric), ('iron_tool', 2::numeric))
  AS cost(good_code, quantity) ON true
JOIN game.goods_catalog good ON good.code = cost.good_code AND good.status = 'available'
WHERE blueprint.code = 'training_yard_basic' AND blueprint.version = 1
ON CONFLICT (blueprint_id, good_id) DO NOTHING;

COMMENT ON TABLE game.construction_blueprints IS
  'Versioned construction recipes. Material and duration values are provisional until economy simulation.';
COMMENT ON TABLE game.construction_projects IS
  'Durable offline construction projects. Inputs are reserved at start and consumed only on completion.';
COMMENT ON FUNCTION game.start_construction_project IS
  'Atomically reserves FEFO construction materials, allocates workers, creates a constructing building and schedules offline completion.';
COMMENT ON FUNCTION game.complete_construction_project IS
  'Consumes reserved materials, activates the building and releases workers exactly once.';
