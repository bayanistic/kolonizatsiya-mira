CREATE TABLE game.player_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  player_id uuid NOT NULL REFERENCES game.players(id) ON DELETE RESTRICT,
  token_hash bytea NOT NULL UNIQUE CHECK (octet_length(token_hash) = 32),
  created_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL,
  last_used_at timestamptz,
  revoked_at timestamptz,
  CHECK (expires_at > created_at)
);

CREATE INDEX player_sessions_player_active_idx
  ON game.player_sessions (player_id, expires_at DESC)
  WHERE revoked_at IS NULL;

CREATE INDEX player_sessions_expiry_idx
  ON game.player_sessions (expires_at)
  WHERE revoked_at IS NULL;

COMMENT ON TABLE game.player_sessions IS
  'Server sessions. Only SHA-256 token hashes are stored; raw bearer tokens are returned once to the client.';
