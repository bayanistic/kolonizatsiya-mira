-- Double-entry financial ledger foundation.
-- Wallet balances are derived from immutable postings; no mutable balance column exists.

CREATE TABLE game.financial_accounts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  world_id uuid NOT NULL REFERENCES game.worlds(id) ON DELETE RESTRICT,
  account_type text NOT NULL CHECK (account_type IN ('player_wallet', 'settlement_treasury', 'system')),
  player_id uuid REFERENCES game.players(id) ON DELETE RESTRICT,
  settlement_id uuid REFERENCES game.settlements(id) ON DELETE RESTRICT,
  system_code text,
  currency_code text NOT NULL DEFAULT 'SILVER' CHECK (currency_code = 'SILVER'),
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'frozen', 'closed')),
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (
    (account_type = 'player_wallet' AND player_id IS NOT NULL AND settlement_id IS NULL AND system_code IS NULL)
    OR
    (account_type = 'settlement_treasury' AND player_id IS NULL AND settlement_id IS NOT NULL AND system_code IS NULL)
    OR
    (account_type = 'system' AND player_id IS NULL AND settlement_id IS NULL AND system_code IS NOT NULL)
  ),
  UNIQUE (id, world_id)
);

CREATE UNIQUE INDEX financial_accounts_player_wallet_uq
  ON game.financial_accounts (world_id, player_id)
  WHERE account_type = 'player_wallet';
CREATE UNIQUE INDEX financial_accounts_settlement_treasury_uq
  ON game.financial_accounts (world_id, settlement_id)
  WHERE account_type = 'settlement_treasury';
CREATE UNIQUE INDEX financial_accounts_system_code_uq
  ON game.financial_accounts (world_id, system_code)
  WHERE account_type = 'system';

CREATE TABLE game.financial_transactions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  world_id uuid NOT NULL REFERENCES game.worlds(id) ON DELETE RESTRICT,
  transaction_type text NOT NULL CHECK (transaction_type IN (
    'player_transfer', 'settlement_transfer', 'system_issuance',
    'system_destruction', 'purchase', 'sale', 'fee', 'tax',
    'grant', 'refund', 'reversal', 'adjustment'
  )),
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'posted', 'void')),
  idempotency_key text NOT NULL UNIQUE,
  request_fingerprint text NOT NULL,
  source_type text NOT NULL,
  source_id text,
  actor_player_id uuid REFERENCES game.players(id) ON DELETE RESTRICT,
  description text NOT NULL DEFAULT '',
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(metadata) = 'object'),
  reverses_transaction_id uuid REFERENCES game.financial_transactions(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  posted_at timestamptz,
  CHECK ((status = 'posted' AND posted_at IS NOT NULL) OR status <> 'posted')
);

CREATE TABLE game.financial_postings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  transaction_id uuid NOT NULL REFERENCES game.financial_transactions(id) ON DELETE RESTRICT,
  account_id uuid NOT NULL REFERENCES game.financial_accounts(id) ON DELETE RESTRICT,
  side text NOT NULL CHECK (side IN ('debit', 'credit')),
  amount bigint NOT NULL CHECK (amount > 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (transaction_id, account_id, side)
);
CREATE INDEX financial_postings_account_history_idx
  ON game.financial_postings (account_id, created_at DESC, id DESC);
CREATE INDEX financial_transactions_world_history_idx
  ON game.financial_transactions (world_id, posted_at DESC, id DESC)
  WHERE status = 'posted';

CREATE VIEW game.financial_account_balances AS
SELECT
  a.id AS account_id,
  a.world_id,
  a.account_type,
  a.player_id,
  a.settlement_id,
  a.system_code,
  a.currency_code,
  COALESCE(SUM(
    CASE
      WHEN a.account_type IN ('player_wallet', 'settlement_treasury')
        THEN CASE WHEN p.side = 'credit' THEN p.amount ELSE -p.amount END
      ELSE CASE WHEN p.side = 'debit' THEN p.amount ELSE -p.amount END
    END
  ), 0)::numeric(24,0) AS balance
FROM game.financial_accounts a
LEFT JOIN game.financial_postings p ON p.account_id = a.id
LEFT JOIN game.financial_transactions t ON t.id = p.transaction_id AND t.status = 'posted'
WHERE p.id IS NULL OR t.status = 'posted'
GROUP BY a.id;

CREATE FUNCTION game.assert_financial_transaction_balanced(p_transaction_id uuid)
RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  transaction_status text;
  posting_count integer;
  debit_total numeric(30,0);
  credit_total numeric(30,0);
BEGIN
  SELECT status INTO transaction_status
  FROM game.financial_transactions WHERE id = p_transaction_id;
  IF NOT FOUND OR transaction_status <> 'posted' THEN RETURN; END IF;

  SELECT count(*),
         COALESCE(sum(amount) FILTER (WHERE side = 'debit'), 0),
         COALESCE(sum(amount) FILTER (WHERE side = 'credit'), 0)
    INTO posting_count, debit_total, credit_total
  FROM game.financial_postings WHERE transaction_id = p_transaction_id;

  IF posting_count < 2 OR debit_total <= 0 OR debit_total <> credit_total THEN
    RAISE EXCEPTION 'posted financial transaction must have at least two balanced postings'
      USING ERRCODE = '23514';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM game.financial_postings p
    JOIN game.financial_accounts a ON a.id = p.account_id
    WHERE p.transaction_id = p_transaction_id
      AND a.world_id <> (SELECT world_id FROM game.financial_transactions WHERE id = p_transaction_id)
  ) THEN
    RAISE EXCEPTION 'financial posting account belongs to another world'
      USING ERRCODE = '23514';
  END IF;
END;
$$;

CREATE FUNCTION game.check_financial_transaction_balance_trigger()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  PERFORM game.assert_financial_transaction_balanced(
    CASE WHEN TG_TABLE_NAME = 'financial_postings'
      THEN COALESCE(NEW.transaction_id, OLD.transaction_id)
      ELSE COALESCE(NEW.id, OLD.id)
    END
  );
  RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER financial_postings_balance_check
AFTER INSERT OR UPDATE OR DELETE ON game.financial_postings
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION game.check_financial_transaction_balance_trigger();

CREATE CONSTRAINT TRIGGER financial_transaction_balance_check
AFTER INSERT OR UPDATE ON game.financial_transactions
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION game.check_financial_transaction_balance_trigger();

CREATE FUNCTION game.prevent_posted_financial_transaction_mutation()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF OLD.status = 'posted' THEN
    RAISE EXCEPTION 'posted financial transactions are immutable; use a reversal'
      USING ERRCODE = '55000';
  END IF;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END;
$$;

CREATE TRIGGER financial_transactions_immutable
BEFORE UPDATE OR DELETE ON game.financial_transactions
FOR EACH ROW EXECUTE FUNCTION game.prevent_posted_financial_transaction_mutation();

CREATE TRIGGER financial_postings_immutable
BEFORE UPDATE OR DELETE ON game.financial_postings
FOR EACH ROW EXECUTE FUNCTION game.prevent_immutable_record_mutation();

CREATE FUNCTION game.transfer_player_silver(
  p_from_account_id uuid,
  p_to_account_id uuid,
  p_amount bigint,
  p_actor_player_id uuid,
  p_idempotency_key text,
  p_request_fingerprint text,
  p_description text DEFAULT ''
)
RETURNS TABLE(transaction_id uuid, applied boolean, sender_balance numeric(24,0), recipient_balance numeric(24,0))
LANGUAGE plpgsql AS $$
DECLARE
  from_account game.financial_accounts%ROWTYPE;
  to_account game.financial_accounts%ROWTYPE;
  existing game.financial_transactions%ROWTYPE;
  new_transaction_id uuid;
  locked_account_id uuid;
  sender_balance_after numeric(24,0);
  recipient_balance_after numeric(24,0);
BEGIN
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'transfer amount must be a positive whole number of silver coins'
      USING ERRCODE = '22023';
  END IF;
  IF p_from_account_id = p_to_account_id THEN
    RAISE EXCEPTION 'source and destination accounts must differ' USING ERRCODE = '22023';
  END IF;
  IF p_idempotency_key IS NULL OR length(trim(p_idempotency_key)) = 0
     OR p_request_fingerprint IS NULL OR length(trim(p_request_fingerprint)) = 0 THEN
    RAISE EXCEPTION 'idempotency key and request fingerprint are required' USING ERRCODE = '22023';
  END IF;

  -- Deterministic lock order prevents deadlocks for opposite-direction transfers.
  FOR locked_account_id IN
    SELECT id FROM game.financial_accounts
    WHERE id IN (p_from_account_id, p_to_account_id)
    ORDER BY id
    FOR UPDATE
  LOOP
    NULL;
  END LOOP;

  SELECT * INTO from_account FROM game.financial_accounts WHERE id = p_from_account_id;
  SELECT * INTO to_account FROM game.financial_accounts WHERE id = p_to_account_id;
  IF from_account.id IS NULL OR to_account.id IS NULL THEN
    RAISE EXCEPTION 'financial account not found' USING ERRCODE = 'P0002';
  END IF;
  IF from_account.account_type <> 'player_wallet' OR to_account.account_type <> 'player_wallet' THEN
    RAISE EXCEPTION 'player transfer only supports player wallets' USING ERRCODE = '22023';
  END IF;
  IF from_account.status <> 'active' OR to_account.status <> 'active' THEN
    RAISE EXCEPTION 'both accounts must be active' USING ERRCODE = '55000';
  END IF;
  IF from_account.world_id <> to_account.world_id THEN
    RAISE EXCEPTION 'cross-world transfers are not allowed' USING ERRCODE = '22023';
  END IF;
  IF from_account.player_id = p_actor_player_id THEN
    NULL;
  ELSE
    RAISE EXCEPTION 'actor does not own source wallet' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO existing FROM game.financial_transactions
  WHERE idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF existing.request_fingerprint <> p_request_fingerprint THEN
      RAISE EXCEPTION 'idempotency key reused with different request' USING ERRCODE = '23505';
    END IF;
    SELECT balance INTO sender_balance_after
      FROM game.financial_account_balances WHERE account_id = p_from_account_id;
    SELECT balance INTO recipient_balance_after
      FROM game.financial_account_balances WHERE account_id = p_to_account_id;
    RETURN QUERY SELECT existing.id, false, sender_balance_after, recipient_balance_after;
    RETURN;
  END IF;

  SELECT balance INTO sender_balance_after
  FROM game.financial_account_balances WHERE account_id = p_from_account_id;
  IF sender_balance_after < p_amount THEN
    RAISE EXCEPTION 'insufficient silver balance' USING ERRCODE = '23514';
  END IF;

  INSERT INTO game.financial_transactions
    (world_id, transaction_type, idempotency_key, request_fingerprint,
     source_type, actor_player_id, description)
  VALUES
    (from_account.world_id, 'player_transfer', p_idempotency_key, p_request_fingerprint,
     'player_transfer', p_actor_player_id, p_description)
  RETURNING id INTO new_transaction_id;

  INSERT INTO game.financial_postings (transaction_id, account_id, side, amount)
  VALUES
    (new_transaction_id, p_from_account_id, 'debit', p_amount),
    (new_transaction_id, p_to_account_id, 'credit', p_amount);

  UPDATE game.financial_transactions
  SET status = 'posted', posted_at = clock_timestamp()
  WHERE id = new_transaction_id;

  SELECT balance INTO sender_balance_after
  FROM game.financial_account_balances WHERE account_id = p_from_account_id;
  SELECT balance INTO recipient_balance_after
  FROM game.financial_account_balances WHERE account_id = p_to_account_id;

  RETURN QUERY SELECT new_transaction_id, true, sender_balance_after, recipient_balance_after;
END;
$$;

COMMENT ON TABLE game.financial_accounts IS
  'FK-backed silver coin accounts. Wallet balances are projections from posted double-entry ledger postings.';
COMMENT ON TABLE game.financial_transactions IS
  'Idempotent financial transaction envelope. Posted transactions are immutable and corrected only by reversals.';
COMMENT ON TABLE game.financial_postings IS
  'Immutable debit/credit postings; each posted transaction must balance exactly.';
COMMENT ON FUNCTION game.transfer_player_silver IS
  'Atomic player-to-player transfer with deterministic account locks, ownership check and idempotency.';
