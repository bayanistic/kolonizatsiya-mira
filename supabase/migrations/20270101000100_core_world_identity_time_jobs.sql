CREATE SCHEMA IF NOT EXISTS game;

CREATE TABLE game.worlds (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  slug text NOT NULL UNIQUE,
  name text NOT NULL,
  status text NOT NULL DEFAULT 'setup'
    CHECK (status IN ('setup', 'active', 'maintenance', 'archived')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE game.players (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  display_name text,
  status text NOT NULL DEFAULT 'active'
    CHECK (status IN ('active', 'suspended', 'closed')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE game.player_identities (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  player_id uuid NOT NULL REFERENCES game.players(id) ON DELETE RESTRICT,
  provider text NOT NULL CHECK (provider IN ('telegram')),
  provider_subject text NOT NULL,
  linked_at timestamptz NOT NULL DEFAULT now(),
  last_authenticated_at timestamptz,
  UNIQUE (provider, provider_subject),
  UNIQUE (player_id, provider)
);

CREATE TABLE game.settlements (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  world_id uuid NOT NULL REFERENCES game.worlds(id) ON DELETE RESTRICT,
  name text NOT NULL,
  development_stage text NOT NULL DEFAULT 'expedition_camp'
    CHECK (development_stage IN (
      'expedition_camp', 'settlement', 'village', 'small_town',
      'town', 'large_town', 'great_city'
    )),
  status text NOT NULL DEFAULT 'active'
    CHECK (status IN ('active', 'protected', 'archived')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (id, world_id)
);

CREATE TABLE game.player_world_memberships (
  world_id uuid NOT NULL REFERENCES game.worlds(id) ON DELETE RESTRICT,
  player_id uuid NOT NULL REFERENCES game.players(id) ON DELETE RESTRICT,
  settlement_id uuid NOT NULL UNIQUE,
  joined_at timestamptz NOT NULL DEFAULT now(),
  status text NOT NULL DEFAULT 'active'
    CHECK (status IN ('active', 'suspended', 'departed')),
  PRIMARY KEY (world_id, player_id),
  FOREIGN KEY (settlement_id, world_id)
    REFERENCES game.settlements(id, world_id) ON DELETE RESTRICT
);

CREATE TABLE game.settlement_ownership_history (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  world_id uuid NOT NULL,
  settlement_id uuid NOT NULL,
  previous_player_id uuid REFERENCES game.players(id) ON DELETE RESTRICT,
  new_player_id uuid NOT NULL REFERENCES game.players(id) ON DELETE RESTRICT,
  reason text NOT NULL,
  effective_at timestamptz NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (settlement_id, world_id)
    REFERENCES game.settlements(id, world_id) ON DELETE RESTRICT
);

CREATE INDEX settlement_ownership_history_settlement_idx
  ON game.settlement_ownership_history (settlement_id, effective_at DESC);

CREATE TABLE game.world_time_configs (
  world_id uuid NOT NULL REFERENCES game.worlds(id) ON DELETE RESTRICT,
  version integer NOT NULL CHECK (version > 0),
  effective_at timestamptz NOT NULL,
  anchor_real_at timestamptz NOT NULL,
  anchor_game_tick bigint NOT NULL CHECK (anchor_game_tick >= 0),
  real_seconds_per_game_day numeric(20, 6) NOT NULL
    CHECK (real_seconds_per_game_day > 0),
  is_paused boolean NOT NULL DEFAULT false,
  changed_by_player_id uuid REFERENCES game.players(id) ON DELETE RESTRICT,
  change_reason text,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (world_id, version)
);

CREATE TABLE game.world_clocks (
  world_id uuid PRIMARY KEY REFERENCES game.worlds(id) ON DELETE RESTRICT,
  current_version integer NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (world_id, current_version)
    REFERENCES game.world_time_configs(world_id, version) ON DELETE RESTRICT
);

CREATE TABLE game.scheduled_jobs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  world_id uuid REFERENCES game.worlds(id) ON DELETE RESTRICT,
  job_type text NOT NULL,
  handler_version integer NOT NULL DEFAULT 1 CHECK (handler_version > 0),
  payload jsonb NOT NULL DEFAULT '{}'::jsonb
    CHECK (jsonb_typeof(payload) = 'object'),
  due_game_tick bigint,
  due_real_at timestamptz,
  available_at timestamptz NOT NULL DEFAULT now(),
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN (
      'pending', 'leased', 'retry_wait', 'completed', 'dead_letter', 'cancelled'
    )),
  priority smallint NOT NULL DEFAULT 0,
  attempts integer NOT NULL DEFAULT 0 CHECK (attempts >= 0),
  max_attempts integer NOT NULL DEFAULT 10 CHECK (max_attempts > 0),
  idempotency_key text NOT NULL UNIQUE,
  lease_owner text,
  lease_expires_at timestamptz,
  last_error text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  completed_at timestamptz,
  CHECK (
    (due_game_tick IS NOT NULL AND due_real_at IS NULL AND world_id IS NOT NULL)
    OR
    (due_game_tick IS NULL AND due_real_at IS NOT NULL)
  ),
  CHECK (
    (status = 'leased' AND lease_owner IS NOT NULL AND lease_expires_at IS NOT NULL)
    OR
    (status <> 'leased' AND lease_owner IS NULL AND lease_expires_at IS NULL)
  )
);

CREATE INDEX scheduled_jobs_game_due_idx
  ON game.scheduled_jobs (world_id, due_game_tick, priority DESC, created_at)
  WHERE status IN ('pending', 'retry_wait') AND due_game_tick IS NOT NULL;

CREATE INDEX scheduled_jobs_real_due_idx
  ON game.scheduled_jobs (due_real_at, priority DESC, created_at)
  WHERE status IN ('pending', 'retry_wait') AND due_real_at IS NOT NULL;

CREATE INDEX scheduled_jobs_expired_lease_idx
  ON game.scheduled_jobs (lease_expires_at)
  WHERE status = 'leased';

CREATE TABLE game.outbox_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  world_id uuid REFERENCES game.worlds(id) ON DELETE RESTRICT,
  aggregate_type text NOT NULL,
  aggregate_id uuid NOT NULL,
  event_type text NOT NULL,
  payload jsonb NOT NULL CHECK (jsonb_typeof(payload) = 'object'),
  deduplication_key text NOT NULL UNIQUE,
  occurred_at timestamptz NOT NULL DEFAULT now(),
  available_at timestamptz NOT NULL DEFAULT now(),
  attempts integer NOT NULL DEFAULT 0 CHECK (attempts >= 0),
  published_at timestamptz,
  last_error text
);

CREATE INDEX outbox_events_pending_idx
  ON game.outbox_events (available_at, occurred_at)
  WHERE published_at IS NULL;

CREATE TABLE game.audit_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  world_id uuid REFERENCES game.worlds(id) ON DELETE RESTRICT,
  actor_player_id uuid REFERENCES game.players(id) ON DELETE RESTRICT,
  action text NOT NULL,
  entity_type text NOT NULL,
  entity_id uuid,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb
    CHECK (jsonb_typeof(metadata) = 'object'),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX audit_events_entity_idx
  ON game.audit_events (entity_type, entity_id, created_at DESC);

COMMENT ON SCHEMA game IS
  'Private game domain schema. Keep outside Supabase Data API exposed schemas.';
COMMENT ON TABLE game.player_world_memberships IS
  'Enforces at most one main settlement per player in a world.';
COMMENT ON TABLE game.world_time_configs IS
  'Append-only versioned world clock configurations. Rebase anchors when changing speed or pause state.';
COMMENT ON TABLE game.scheduled_jobs IS
  'Durable idempotent jobs. Game-time due values are independent of worker wall-clock latency.';
COMMENT ON TABLE game.outbox_events IS
  'Transactional outbox for reliable at-least-once event delivery.';
