-- Qualify reservation consumption columns to avoid PL/pgSQL output-variable ambiguity.
CREATE OR REPLACE FUNCTION game.consume_financial_reservation(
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
  existing_consumption_amount bigint;
BEGIN
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'consumption amount must be positive' USING ERRCODE = '22023';
  END IF;

  SELECT reservation.*
    INTO reservation_row
    FROM game.financial_account_reservations AS reservation
   WHERE reservation.id = p_reservation_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'financial reservation not found' USING ERRCODE = 'P0002';
  END IF;

  SELECT account.*
    INTO account_row
    FROM game.financial_accounts AS account
   WHERE account.id = reservation_row.account_id
   FOR UPDATE;

  SELECT consumption.amount
    INTO existing_consumption_amount
    FROM game.financial_reservation_consumptions AS consumption
   WHERE consumption.reservation_id = p_reservation_id
     AND consumption.transaction_id = p_transaction_id;

  IF FOUND THEN
    IF existing_consumption_amount <> p_amount THEN
      RAISE EXCEPTION 'reservation consumption retry uses a different amount'
        USING ERRCODE = '23505';
    END IF;
    RETURN QUERY
      SELECT reservation_row.id, reservation_row.remaining_amount, false;
    RETURN;
  END IF;

  IF reservation_row.status <> 'active'
     OR p_amount > reservation_row.remaining_amount THEN
    RAISE EXCEPTION 'financial reservation is not available for this amount'
      USING ERRCODE = '23514';
  END IF;

  SELECT transaction_row.world_id
    INTO transaction_world_id
    FROM game.financial_transactions AS transaction_row
   WHERE transaction_row.id = p_transaction_id
     AND transaction_row.status = 'posted';

  IF NOT FOUND OR transaction_world_id <> account_row.world_id THEN
    RAISE EXCEPTION 'posted same-world financial transaction required'
      USING ERRCODE = '23514';
  END IF;

  SELECT COALESCE(sum(posting.amount), 0)
    INTO debit_amount
    FROM game.financial_postings AS posting
   WHERE posting.transaction_id = p_transaction_id
     AND posting.account_id = reservation_row.account_id
     AND posting.side = 'debit';

  IF debit_amount <> p_amount THEN
    RAISE EXCEPTION 'transaction debit does not match reservation consumption'
      USING ERRCODE = '23514';
  END IF;

  INSERT INTO game.financial_reservation_consumptions
    (reservation_id, transaction_id, amount)
  VALUES
    (p_reservation_id, p_transaction_id, p_amount);

  UPDATE game.financial_account_reservations AS reservation
     SET remaining_amount = reservation.remaining_amount - p_amount,
         status = CASE
           WHEN reservation.remaining_amount - p_amount = 0 THEN 'consumed'
           ELSE 'active'
         END,
         resolved_at = CASE
           WHEN reservation.remaining_amount - p_amount = 0 THEN clock_timestamp()
           ELSE NULL
         END
   WHERE reservation.id = p_reservation_id
  RETURNING reservation.* INTO reservation_row;

  RETURN QUERY
    SELECT reservation_row.id, reservation_row.remaining_amount, true;
END;
$$;
