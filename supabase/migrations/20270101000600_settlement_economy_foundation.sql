-- Settlement economy foundation.
-- Starting balance is intentionally kept out of this migration; versioned profiles
-- are data, not schema, and will be activated only after balance simulation.

CREATE TABLE game.settlement_population (
  settlement_id uuid PRIMARY KEY REFERENCES game.settlements(id) ON DELETE RESTRICT,
  population_total integer NOT NULL CHECK (population_total >= 0),
  workforce_total integer NOT NULL CHECK (workforce_total >= 0 AND workforce_total <= population_total),
  assigned_workers integer NOT NULL DEFAULT 0
    CHECK (assigned_workers >= 0 AND assigned_workers <= workforce_total),
  available_workforce integer GENERATED ALWAYS AS (workforce_total - assigned_workers) STORED,
  housing_capacity integer NOT NULL CHECK (housing_capacity >= 0),
  version bigint NOT NULL DEFAULT 1 CHECK (version > 0),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (population_total <= housing_capacity OR housing_capacity >= 0)
);

CREATE TABLE game.population_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  settlement_id uuid NOT NULL REFERENCES game.settlements(id) ON DELETE RESTRICT,
  event_type text NOT NULL CHECK (event_type IN (
    'initialization', 'birth', 'death', 'migration_in', 'migration_out',
    'workforce_reclassified', 'housing_capacity_changed', 'admin_adjustment'
  )),
  population_delta integer NOT NULL,
  workforce_delta integer NOT NULL DEFAULT 0,
  housing_capacity_delta integer NOT NULL DEFAULT 0,
  source_type text NOT NULL,
  source_id text,
  idempotency_key text NOT NULL UNIQUE,
  occurred_at timestamptz NOT NULL DEFAULT now(),
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(metadata) = 'object')
);
CREATE INDEX population_events_settlement_history_idx
  ON game.population_events (settlement_id, occurred_at DESC, id DESC);

CREATE TABLE game.building_types (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL UNIQUE,
  name text NOT NULL,
  description text NOT NULL DEFAULT '',
  category text NOT NULL,
  max_per_settlement integer NOT NULL CHECK (max_per_settlement > 0),
  max_level integer NOT NULL DEFAULT 1 CHECK (max_level > 0),
  requires_building_codes text[] NOT NULL DEFAULT '{}',
  functions jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(functions) = 'object'),
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'available', 'retired')),
  catalog_version integer NOT NULL DEFAULT 1 CHECK (catalog_version > 0),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE game.settlement_buildings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  settlement_id uuid NOT NULL REFERENCES game.settlements(id) ON DELETE RESTRICT,
  building_type_id uuid NOT NULL REFERENCES game.building_types(id) ON DELETE RESTRICT,
  level integer NOT NULL DEFAULT 1 CHECK (level > 0),
  status text NOT NULL DEFAULT 'planned'
    CHECK (status IN ('planned', 'constructing', 'active', 'damaged', 'ruined', 'demolished')),
  started_tick bigint,
  completed_tick bigint,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (completed_tick IS NULL OR started_tick IS NULL OR completed_tick >= started_tick)
);
CREATE INDEX settlement_buildings_owner_idx
  ON game.settlement_buildings (settlement_id, status);

CREATE FUNCTION game.enforce_settlement_building_limits()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  configured_limit integer;
  current_count integer;
  configured_max_level integer;
BEGIN
  SELECT max_per_settlement, max_level
    INTO configured_limit, configured_max_level
    FROM game.building_types WHERE id = NEW.building_type_id AND status <> 'retired'
    FOR SHARE;
  IF configured_limit IS NULL THEN
    RAISE EXCEPTION 'building type is unavailable' USING ERRCODE = '23514';
  END IF;
  IF NEW.level > configured_max_level THEN
    RAISE EXCEPTION 'building level exceeds catalog maximum' USING ERRCODE = '23514';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(NEW.settlement_id::text || ':' || NEW.building_type_id::text, 0));
  SELECT count(*) INTO current_count
    FROM game.settlement_buildings
    WHERE settlement_id = NEW.settlement_id
      AND building_type_id = NEW.building_type_id
      AND status <> 'demolished'
      AND (TG_OP = 'INSERT' OR id <> NEW.id);
  IF NEW.status <> 'demolished' AND current_count >= configured_limit THEN
    RAISE EXCEPTION 'settlement building limit reached' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER settlement_building_limits
BEFORE INSERT OR UPDATE OF settlement_id, building_type_id, level, status
ON game.settlement_buildings
FOR EACH ROW EXECUTE FUNCTION game.enforce_settlement_building_limits();

CREATE TABLE game.goods_catalog (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL UNIQUE,
  name text NOT NULL,
  category text NOT NULL,
  unit_code text NOT NULL,
  description text NOT NULL DEFAULT '',
  perishable boolean NOT NULL DEFAULT false,
  default_shelf_life_ticks bigint CHECK (default_shelf_life_ticks IS NULL OR default_shelf_life_ticks > 0),
  quality_min numeric(8,4) NOT NULL DEFAULT 0 CHECK (quality_min >= 0),
  quality_max numeric(8,4) NOT NULL DEFAULT 1 CHECK (quality_max > quality_min),
  storage_policy jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(storage_policy) = 'object'),
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'available', 'retired')),
  catalog_version integer NOT NULL DEFAULT 1 CHECK (catalog_version > 0),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE game.asset_owners (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_type text NOT NULL CHECK (owner_type IN ('settlement')),
  settlement_id uuid UNIQUE REFERENCES game.settlements(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK ((owner_type = 'settlement' AND settlement_id IS NOT NULL))
);

CREATE TABLE game.storage_locations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  asset_owner_id uuid NOT NULL REFERENCES game.asset_owners(id) ON DELETE RESTRICT,
  code text NOT NULL,
  name text NOT NULL,
  storage_type text NOT NULL,
  capacity_mass numeric(20,3) CHECK (capacity_mass IS NULL OR capacity_mass >= 0),
  capacity_volume numeric(20,3) CHECK (capacity_volume IS NULL OR capacity_volume >= 0),
  storage_conditions jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(storage_conditions) = 'object'),
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'inactive', 'destroyed')),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (asset_owner_id, code)
);

CREATE TABLE game.inventory_batches (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  storage_location_id uuid NOT NULL REFERENCES game.storage_locations(id) ON DELETE RESTRICT,
  good_id uuid NOT NULL REFERENCES game.goods_catalog(id) ON DELETE RESTRICT,
  quantity numeric(20,3) NOT NULL CHECK (quantity > 0),
  quality numeric(8,4) NOT NULL CHECK (quality >= 0),
  produced_tick bigint,
  expires_tick bigint,
  source_type text NOT NULL,
  source_id text,
  idempotency_key text NOT NULL UNIQUE,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (expires_tick IS NULL OR produced_tick IS NULL OR expires_tick > produced_tick)
);
CREATE INDEX inventory_batches_storage_good_idx
  ON game.inventory_batches (storage_location_id, good_id, expires_tick);

CREATE TABLE game.inventory_movements (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  batch_id uuid NOT NULL REFERENCES game.inventory_batches(id) ON DELETE RESTRICT,
  movement_type text NOT NULL CHECK (movement_type IN (
    'receipt', 'consumption', 'sale', 'transfer_in', 'transfer_out',
    'spoilage', 'adjustment', 'reservation_release'
  )),
  quantity_delta numeric(20,3) NOT NULL CHECK (quantity_delta <> 0),
  source_type text NOT NULL,
  source_id text,
  idempotency_key text NOT NULL UNIQUE,
  occurred_at timestamptz NOT NULL DEFAULT now(),
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(metadata) = 'object')
);
CREATE INDEX inventory_movements_batch_history_idx
  ON game.inventory_movements (batch_id, occurred_at DESC, id DESC);

CREATE TABLE game.inventory_reservations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  batch_id uuid NOT NULL REFERENCES game.inventory_batches(id) ON DELETE RESTRICT,
  quantity numeric(20,3) NOT NULL CHECK (quantity > 0),
  purpose_type text NOT NULL,
  purpose_id text NOT NULL,
  idempotency_key text NOT NULL UNIQUE,
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'consumed', 'released', 'expired')),
  expires_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  resolved_at timestamptz
);
CREATE INDEX inventory_reservations_active_batch_idx
  ON game.inventory_reservations (batch_id)
  WHERE status = 'active';

CREATE TABLE game.settlement_start_profiles (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL,
  version integer NOT NULL CHECK (version > 0),
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'active', 'retired')),
  balance_status text NOT NULL DEFAULT 'unbalanced'
    CHECK (balance_status IN ('unbalanced', 'provisional', 'simulated', 'approved')),
  population jsonb NOT NULL CHECK (jsonb_typeof(population) = 'object'),
  buildings jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(buildings) = 'array'),
  inventory jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(inventory) = 'array'),
  starting_currency numeric(20,3) NOT NULL DEFAULT 0 CHECK (starting_currency >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (code, version),
  CHECK (status <> 'active' OR balance_status IN ('simulated', 'approved'))
);

CREATE TABLE game.settlement_initializations (
  settlement_id uuid PRIMARY KEY REFERENCES game.settlements(id) ON DELETE RESTRICT,
  profile_id uuid NOT NULL REFERENCES game.settlement_start_profiles(id) ON DELETE RESTRICT,
  idempotency_key text NOT NULL UNIQUE,
  initialized_at timestamptz NOT NULL DEFAULT now(),
  result jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(result) = 'object')
);

CREATE TRIGGER population_events_immutable
BEFORE UPDATE OR DELETE ON game.population_events
FOR EACH ROW EXECUTE FUNCTION game.prevent_immutable_record_mutation();

CREATE TRIGGER inventory_movements_immutable
BEFORE UPDATE OR DELETE ON game.inventory_movements
FOR EACH ROW EXECUTE FUNCTION game.prevent_immutable_record_mutation();

COMMENT ON TABLE game.settlement_population IS
  'Aggregate population; available_workforce is derived from workforce_total minus assigned_workers. Residents are not tradable assets.';
COMMENT ON TABLE game.asset_owners IS
  'Explicit FK-backed asset ownership boundary. Extend with organization and enterprise owner relations when those domains are implemented.';
COMMENT ON TABLE game.inventory_batches IS
  'Traceable stock batches; balances are derived from immutable movements and active reservations.';
COMMENT ON TABLE game.settlement_start_profiles IS
  'Versioned starter bundles. Activation requires simulated or approved balance; numerical starting balance is deliberately not guessed.';
