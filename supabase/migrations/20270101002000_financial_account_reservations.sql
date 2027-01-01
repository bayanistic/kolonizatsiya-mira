-- Financial reservations: protect wallet funds committed to open market buy orders.
-- Reservations are holds, not postings. Actual spending still occurs only through the ledger.

CREATE TABLE game.financial_account_reservations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id uuid NOT NULL REFERENCES game.financial_accounts(id) ON DELETE RESTRICT,
  amount bigint NOT NULL CHECK (amount > 0),
  remaining_amount bigint NOT NULL CHECK (remaining_amount >= 0 AND remaining_amount <= amount),
  purpose_type text NOT NULL,
  purpose_id text NOT NULL,
  idempotency_key text NOT NULL UNIQUE,
  request_fingerprint text NOT NULL,
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'consumed', 'released')),
  expires_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  resolved_at timestamptz,
  CHECK (
    (status = 'active' AND remaining_amount > 0 AND resolved_at IS NULL)
    OR (status IN ('consumed', 'released') AND remaining_amount = 0 AND resolved_at IS NOT NULL)
  )
);
CREATE INDEX financial_reservations_active_account_idx
  ON game.financial_account_reservations (account_id)
  WHERE status = 'active';

CREATE TABLE game.financial_reservation_consumptions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  reservation_id uuid NOT NULL REFERENCES game.financial_account_reservations(id) ON DELETE RESTRICT,
  transaction_id uuid NOT NULL REFERENCES game.financial_transactions(id) ON DELETE RESTRICT,
  amount bigint NOT NULL CHECK (amount > 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (reservation_id, transaction_id)
);
CREATE INDEX financial_reservation_consumptions_transaction_idx
  ON game.financial_reservation_consumptions (transaction_id);

CREATE FUNCTION game.prevent_financial_reservation_mutation()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'financial reservation history cannot be deleted' USING ERRCODE = '55000';
  END IF;
  IF OLD.status <> 'active'
     OR NEW.id <> OLD.id
     OR NEW.account_id <> OLD.account_id
     OR NEW.amount <> OLD.amount
     OR NEW.purpose_type <> OLD.purpose_type
     OR NEW.purpose_id <> OLD.purpose_id
     OR NEW.idempotency_key <> OLD.idempotency_key
     OR NEW.request_fingerprint <> OLD.request_fingerprint
     OR NEW.created_at <> OLD.created_at
     OR NEW.remaining_amount >= OLD.remaining_amount THEN
    RAISE EXCEPTION 'financial reservation identity is immutable and remaining amount can only decrease'
      USING ERRCODE = '55000';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER financial_account_reservations_guard
BEFORE UPDATE OR DELETE ON game.financial_account_reservations
FOR EACH ROW EXECUTE FUNCTION game.prevent_financial_reservation_mutation();

CREATE TRIGGER financial_reservation_consumptions_immutable
BEFORE UPDATE OR DELETE ON game.financial_reservation_consumptions
FOR EACH ROW EXECUTE FUNCTION game.prevent_immutable_record_mutation();

CREATE FUNCTION game.reserve_player_silver(
  p_account_id uuid,
  p_player_id uuid,
  p_amount bigint,
  p_purpose_type text,
  p_purpose_id text,
  p_idempotency_key text,
  p_request_fingerprint text,
  p_expires_at timestamptz DEFAULT NULL
)
RETURNS TABLE(reservation_id uuid, applied boolean, available_after numeric(24,0))
LANGUAGE plpgsql AS $$
DECLARE
  account_row game.financial_accounts%ROWTYPE;
  existing_row game.financial_account_reservations%ROWTYPE;
  current_balance numeric(24,0);
  current_reserved numeric(24,0);
  new_id uuid;
BEGIN
  IF p_amount IS NULL OR p_amount <= 0
     OR p_idempotency_key IS NULL OR length(trim(p_idempotency_key)) = 0
     OR p_request_fingerprint IS NULL OR length(trim(p_request_fingerprint)) = 0
     OR p_purpose_type IS NULL OR length(trim(p_purpose_type)) = 0
     OR p_purpose_id IS NULL OR length(trim(p_purpose_id)) = 0 THEN
    RAISE EXCEPTION 'valid amount, purpose and idempotency data are required' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO account_row FROM game.financial_accounts
   WHERE id = p_account_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'financial account not found' USING ERRCODE = 'P0002'; END IF;
  IF account_row.account_type <> 'player_wallet'
     OR account_row.player_id <> p_player_id
     OR account_row.status <> 'active' THEN
    RAISE EXCEPTION 'active player wallet ownership required' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO existing_row FROM game.financial_account_reservations
   WHERE idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF existing_row.account_id <> p_account_id OR existing_row.amount <> p_amount
       OR existing_row.purpose_type <> p_purpose_type OR existing_row.purpose_id <> p_purpose_id
       OR existing_row.request_fingerprint <> p_request_fingerprint THEN
      RAISE EXCEPTION 'financial reservation key reused with different request' USING ERRCODE = '23505';
    END IF;
    SELECT balance INTO current_balance
      FROM game.financial_account_balances WHERE account_id = p_account_id;
    SELECT COALESCE(sum(remaining_amount), 0) INTO current_reserved
      FROM game.financial_account_reservations
     WHERE account_id = p_account_id AND status = 'active';
    RETURN QUERY SELECT existing_row.id, false, current_balance - current_reserved;
    RETURN;
  END IF;

  SELECT balance INTO current_balance
    FROM game.financial_account_balances WHERE account_id = p_account_id;
  SELECT COALESCE(sum(remaining_amount), 0) INTO current_reserved
    FROM game.financial_account_reservations
   WHERE account_id = p_account_id AND status = 'active';
  IF current_balance - current_reserved < p_amount THEN
    RAISE EXCEPTION 'insufficient unreserved silver balance' USING ERRCODE = '23514';
  END IF;

  INSERT INTO game.financial_account_reservations
    (account_id, amount, remaining_amount, purpose_type, purpose_id,
     idempotency_key, request_fingerprint, expires_at)
  VALUES
    (p_account_id, p_amount, p_amount, p_purpose_type, p_purpose_id,
     p_idempotency_key, p_request_fingerprint, p_expires_at)
  RETURNING id INTO new_id;

  RETURN QUERY SELECT new_id, true, current_balance - current_reserved - p_amount;
END;
$$;

CREATE FUNCTION game.consume_financial_reservation(
  p_reservation_id uuid,
  p_transaction_id uuid,
  p_amount bigint
)
RETURNS TABLE(reservation_id uuid, remaining_amount bigint, applied boolean)
LANGUAGE plpgsql AS $$
DECLARE
  reservation_row game.financial_account_reservations%ROWTYPE;
  account_row game.financial_accounts%ROWTYPE;
  transaction_world_id uuid;
  debit_amount numeric(30,0);
BEGIN
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'consumption amount must be positive' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO reservation_row FROM game.financial_account_reservations
   WHERE id = p_reservation_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'financial reservation not found' USING ERRCODE = 'P0002'; END IF;

  SELECT * INTO account_row FROM game.financial_accounts
   WHERE id = reservation_row.account_id FOR UPDATE;

  IF EXISTS (
    SELECT 1 FROM game.financial_reservation_consumptions
     WHERE reservation_id = p_reservation_id AND transaction_id = p_transaction_id
  ) THEN
    RETURN QUERY SELECT reservation_row.id, reservation_row.remaining_amount, false;
    RETURN;
  END IF;
  IF reservation_row.status <> 'active' OR p_amount > reservation_row.remaining_amount THEN
    RAISE EXCEPTION 'financial reservation is not available for this amount' USING ERRCODE = '23514';
  END IF;

  SELECT world_id INTO transaction_world_id
    FROM game.financial_transactions
   WHERE id = p_transaction_id AND status = 'posted';
  IF NOT FOUND OR transaction_world_id <> account_row.world_id THEN
    RAISE EXCEPTION 'posted same-world financial transaction required' USING ERRCODE = '23514';
  END IF;

  SELECT COALESCE(sum(amount), 0) INTO debit_amount
    FROM game.financial_postings
   WHERE transaction_id = p_transaction_id
     AND account_id = reservation_row.account_id AND side = 'debit';
  IF debit_amount <> p_amount THEN
    RAISE EXCEPTION 'transaction debit does not match reservation consumption' USING ERRCODE = '23514';
  END IF;

  INSERT INTO game.financial_reservation_consumptions (reservation_id, transaction_id, amount)
  VALUES (p_reservation_id, p_transaction_id, p_amount);

  UPDATE game.financial_account_reservations
     SET remaining_amount = remaining_amount - p_amount,
         status = CASE WHEN remaining_amount - p_amount = 0 THEN 'consumed' ELSE 'active' END,
         resolved_at = CASE WHEN remaining_amount - p_amount = 0 THEN clock_timestamp() ELSE NULL END
   WHERE id = p_reservation_id
  RETURNING * INTO reservation_row;

  RETURN QUERY SELECT reservation_row.id, reservation_row.remaining_amount, true;
END;
$$;

CREATE FUNCTION game.release_financial_reservation(p_reservation_id uuid)
RETURNS TABLE(reservation_id uuid, released_amount bigint, applied boolean)
LANGUAGE plpgsql AS $$
DECLARE
  reservation_row game.financial_account_reservations%ROWTYPE;
  released bigint;
BEGIN
  SELECT * INTO reservation_row FROM game.financial_account_reservations
   WHERE id = p_reservation_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'financial reservation not found' USING ERRCODE = 'P0002'; END IF;
  IF reservation_row.status <> 'active' THEN
    RETURN QUERY SELECT reservation_row.id, 0::bigint, false;
    RETURN;
  END IF;

  released := reservation_row.remaining_amount;
  UPDATE game.financial_account_reservations
     SET remaining_amount = 0, status = 'released', resolved_at = clock_timestamp()
   WHERE id = reservation_row.id
  RETURNING * INTO reservation_row;

  RETURN QUERY SELECT reservation_row.id, released, true;
END;
$$;

-- Replace transfer with reservation-aware available-balance enforcement.
CREATE OR REPLACE FUNCTION game.transfer_player_silver(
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
  sender_reserved numeric(24,0);
BEGIN
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'transfer amount must be a positive whole number of silver coins' USING ERRCODE = '22023';
  END IF;
  IF p_from_account_id = p_to_account_id THEN
    RAISE EXCEPTION 'source and destination accounts must differ' USING ERRCODE = '22023';
  END IF;
  IF p_idempotency_key IS NULL OR length(trim(p_idempotency_key)) = 0
     OR p_request_fingerprint IS NULL OR length(trim(p_request_fingerprint)) = 0 THEN
    RAISE EXCEPTION 'idempotency key and request fingerprint are required' USING ERRCODE = '22023';
  END IF;

  FOR locked_account_id IN
    SELECT id FROM game.financial_accounts
     WHERE id IN (p_from_account_id, p_to_account_id)
     ORDER BY id FOR UPDATE
  LOOP NULL; END LOOP;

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
  IF from_account.player_id <> p_actor_player_id THEN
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
  SELECT COALESCE(sum(remaining_amount), 0) INTO sender_reserved
    FROM game.financial_account_reservations
   WHERE account_id = p_from_account_id AND status = 'active';
  IF sender_balance_after - sender_reserved < p_amount THEN
    RAISE EXCEPTION 'insufficient unreserved silver balance' USING ERRCODE = '23514';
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

COMMENT ON TABLE game.financial_account_reservations IS
  'Active holds reduce spendable wallet balance but are not financial postings or currency destruction.';
COMMENT ON FUNCTION game.reserve_player_silver IS
  'Atomically reserves uncommitted silver in the authenticated player wallet for a durable order.';
COMMENT ON FUNCTION game.consume_financial_reservation IS
  'Consumes a reservation only against a posted same-world debit from the reserved account.';
COMMENT ON FUNCTION game.release_financial_reservation IS
  'Releases unspent reserved silver without creating a ledger posting.';
