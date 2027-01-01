-- Idempotent partial release of committed silver holds.
-- Required by the market matcher to free the price improvement after each maker-price fill.

CREATE TABLE game.financial_reservation_releases (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  reservation_id uuid NOT NULL REFERENCES game.financial_account_reservations(id) ON DELETE RESTRICT,
  amount bigint NOT NULL CHECK (amount > 0),
  idempotency_key text NOT NULL UNIQUE,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX financial_reservation_releases_reservation_idx
  ON game.financial_reservation_releases (reservation_id, created_at);

CREATE TRIGGER financial_reservation_releases_immutable
BEFORE UPDATE OR DELETE ON game.financial_reservation_releases
FOR EACH ROW EXECUTE FUNCTION game.prevent_immutable_record_mutation();

CREATE FUNCTION game.release_financial_reservation_amount(
  p_reservation_id uuid,
  p_amount bigint,
  p_idempotency_key text
)
RETURNS TABLE(reservation_id uuid, remaining_amount bigint, applied boolean)
LANGUAGE plpgsql AS $$
DECLARE
  reservation_row game.financial_account_reservations%ROWTYPE;
  existing_release game.financial_reservation_releases%ROWTYPE;
  reservation_world_id uuid;
BEGIN
  IF p_amount IS NULL OR p_amount <= 0
     OR p_idempotency_key IS NULL OR length(trim(p_idempotency_key)) = 0 THEN
    RAISE EXCEPTION 'positive release amount and idempotency key are required'
      USING ERRCODE = '22023';
  END IF;

  SELECT * INTO reservation_row
    FROM game.financial_account_reservations
   WHERE id = p_reservation_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'financial reservation not found' USING ERRCODE = 'P0002';
  END IF;

  SELECT * INTO existing_release
    FROM game.financial_reservation_releases
   WHERE idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF existing_release.reservation_id <> p_reservation_id
       OR existing_release.amount <> p_amount THEN
      RAISE EXCEPTION 'financial release key reused with different request'
        USING ERRCODE = '23505';
    END IF;
    RETURN QUERY SELECT reservation_row.id, reservation_row.remaining_amount, false;
    RETURN;
  END IF;

  IF reservation_row.status <> 'active' OR p_amount > reservation_row.remaining_amount THEN
    RAISE EXCEPTION 'financial reservation does not contain sufficient releasable amount'
      USING ERRCODE = '23514';
  END IF;

  SELECT world_id INTO reservation_world_id
    FROM game.financial_accounts
   WHERE id = reservation_row.account_id;

  INSERT INTO game.financial_reservation_releases
    (reservation_id, amount, idempotency_key)
  VALUES (p_reservation_id, p_amount, p_idempotency_key);

  UPDATE game.financial_account_reservations
     SET remaining_amount = remaining_amount - p_amount,
         status = CASE WHEN remaining_amount - p_amount = 0 THEN 'released' ELSE 'active' END,
         resolved_at = CASE WHEN remaining_amount - p_amount = 0 THEN clock_timestamp() ELSE NULL END
   WHERE id = p_reservation_id
  RETURNING * INTO reservation_row;

  INSERT INTO game.audit_events (world_id, action, entity_type, entity_id, metadata)
  VALUES (reservation_world_id, 'finance.reservation.partially_released',
          'financial_reservation', p_reservation_id,
          jsonb_build_object('amount', p_amount, 'remainingAmount', reservation_row.remaining_amount));

  INSERT INTO game.outbox_events
    (world_id, aggregate_type, aggregate_id, event_type, payload, deduplication_key)
  VALUES (reservation_world_id, 'financial_reservation', p_reservation_id,
          'finance.reservation.partially_released',
          jsonb_build_object('amount', p_amount, 'remainingAmount', reservation_row.remaining_amount),
          'financial-reservation-release:' || p_idempotency_key);

  RETURN QUERY SELECT reservation_row.id, reservation_row.remaining_amount, true;
END;
$$;

COMMENT ON FUNCTION game.release_financial_reservation_amount IS
  'Idempotently releases part of an active silver hold. Call in the same database transaction as market settlement to release maker-price improvement.';
