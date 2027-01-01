-- Partial inventory reservation consumption for market orders.
-- Existing reservations are backfilled without changing their historical quantity.

ALTER TABLE game.inventory_reservations
  ADD COLUMN remaining_quantity numeric(20,3);

UPDATE game.inventory_reservations
   SET remaining_quantity = CASE WHEN status = 'active' THEN quantity ELSE 0 END;

ALTER TABLE game.inventory_reservations
  ALTER COLUMN remaining_quantity SET NOT NULL,
  ALTER COLUMN remaining_quantity SET DEFAULT 0,
  ADD CONSTRAINT inventory_reservations_remaining_quantity_check
    CHECK (remaining_quantity >= 0 AND remaining_quantity <= quantity),
  ADD CONSTRAINT inventory_reservations_status_remaining_check
    CHECK (
      (status = 'active' AND remaining_quantity > 0 AND resolved_at IS NULL)
      OR (status IN ('consumed', 'released', 'expired') AND remaining_quantity = 0 AND resolved_at IS NOT NULL)
    );

CREATE OR REPLACE FUNCTION game.inventory_batch_reserved(p_batch_id uuid)
RETURNS numeric(20,3)
LANGUAGE sql STABLE STRICT AS $$
  SELECT COALESCE(SUM(remaining_quantity), 0)::numeric(20,3)
    FROM game.inventory_reservations
   WHERE batch_id = p_batch_id AND status = 'active'
$$;

CREATE FUNCTION game.guard_inventory_reservation_mutation()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'inventory reservation history cannot be deleted'
      USING ERRCODE = '55000';
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'active' OR NEW.remaining_quantity <> NEW.quantity
       OR NEW.resolved_at IS NOT NULL THEN
      RAISE EXCEPTION 'new inventory reservations must start fully active'
        USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
  END IF;

  IF OLD.status <> 'active'
     OR NEW.id <> OLD.id
     OR NEW.batch_id <> OLD.batch_id
     OR NEW.quantity <> OLD.quantity
     OR NEW.purpose_type <> OLD.purpose_type
     OR NEW.purpose_id <> OLD.purpose_id
     OR NEW.idempotency_key <> OLD.idempotency_key
     OR NEW.expires_at IS DISTINCT FROM OLD.expires_at
     OR NEW.created_at <> OLD.created_at
     OR NEW.remaining_quantity < 0
     OR NEW.remaining_quantity >= OLD.remaining_quantity THEN
    RAISE EXCEPTION 'inventory reservation identity is immutable and remaining quantity can only decrease'
      USING ERRCODE = '55000';
  END IF;

  IF (NEW.status = 'active' AND (NEW.remaining_quantity = 0 OR NEW.resolved_at IS NOT NULL))
     OR (NEW.status IN ('consumed', 'released', 'expired')
         AND (NEW.remaining_quantity <> 0 OR NEW.resolved_at IS NULL)) THEN
    RAISE EXCEPTION 'inventory reservation status does not match remaining quantity'
      USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END;
$$;

CREATE TRIGGER inventory_reservations_guard
BEFORE INSERT OR UPDATE OR DELETE ON game.inventory_reservations
FOR EACH ROW EXECUTE FUNCTION game.guard_inventory_reservation_mutation();

CREATE OR REPLACE FUNCTION game.reserve_inventory(
  p_batch_id uuid,
  p_quantity numeric(20,3),
  p_purpose_type text,
  p_purpose_id text,
  p_idempotency_key text,
  p_expires_at timestamptz DEFAULT NULL
)
RETURNS TABLE(reservation_id uuid, applied boolean, available_after numeric(20,3))
LANGUAGE plpgsql AS $$
DECLARE
  existing_row game.inventory_reservations%ROWTYPE;
  current_balance numeric(20,3);
  current_reserved numeric(20,3);
  new_id uuid;
BEGIN
  IF p_quantity IS NULL OR p_quantity <= 0
     OR p_idempotency_key IS NULL OR length(trim(p_idempotency_key)) = 0
     OR p_purpose_type IS NULL OR length(trim(p_purpose_type)) = 0
     OR p_purpose_id IS NULL OR length(trim(p_purpose_id)) = 0 THEN
    RAISE EXCEPTION 'valid quantity, purpose and idempotency key are required'
      USING ERRCODE = '22023';
  END IF;

  PERFORM 1 FROM game.inventory_batches AS batch
   WHERE batch.id = p_batch_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'inventory batch not found' USING ERRCODE = 'P0002';
  END IF;

  SELECT reservation.*
    INTO existing_row
    FROM game.inventory_reservations AS reservation
   WHERE reservation.idempotency_key = p_idempotency_key;

  IF FOUND THEN
    IF existing_row.batch_id <> p_batch_id
       OR existing_row.quantity <> p_quantity
       OR existing_row.purpose_type <> p_purpose_type
       OR existing_row.purpose_id <> p_purpose_id THEN
      RAISE EXCEPTION 'idempotency key reused with different reservation'
        USING ERRCODE = '23505';
    END IF;
    RETURN QUERY
      SELECT existing_row.id, false,
        (game.inventory_batch_balance(p_batch_id) - game.inventory_batch_reserved(p_batch_id))::numeric(20,3);
    RETURN;
  END IF;

  current_balance := game.inventory_batch_balance(p_batch_id);
  current_reserved := game.inventory_batch_reserved(p_batch_id);

  IF current_balance - current_reserved < p_quantity THEN
    RAISE EXCEPTION 'insufficient unreserved inventory' USING ERRCODE = '23514';
  END IF;

  INSERT INTO game.inventory_reservations
    (batch_id, quantity, remaining_quantity, purpose_type, purpose_id, idempotency_key, expires_at)
  VALUES
    (p_batch_id, p_quantity, p_quantity, p_purpose_type, p_purpose_id, p_idempotency_key, p_expires_at)
  RETURNING id INTO new_id;

  RETURN QUERY
    SELECT new_id, true, (current_balance - current_reserved - p_quantity)::numeric(20,3);
END;
$$;

CREATE FUNCTION game.consume_inventory_reservation_quantity(
  p_reservation_id uuid,
  p_quantity numeric(20,3),
  p_idempotency_key text
)
RETURNS TABLE(reservation_id uuid, remaining_quantity numeric(20,3), applied boolean)
LANGUAGE plpgsql AS $$
DECLARE
  reservation_row game.inventory_reservations%ROWTYPE;
  existing_movement game.inventory_movements%ROWTYPE;
  current_balance numeric(20,3);
BEGIN
  IF p_quantity IS NULL OR p_quantity <= 0
     OR p_idempotency_key IS NULL OR length(trim(p_idempotency_key)) = 0 THEN
    RAISE EXCEPTION 'positive quantity and idempotency key are required'
      USING ERRCODE = '22023';
  END IF;

  SELECT reservation.*
    INTO reservation_row
    FROM game.inventory_reservations AS reservation
   WHERE reservation.id = p_reservation_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'inventory reservation not found' USING ERRCODE = 'P0002';
  END IF;

  PERFORM 1 FROM game.inventory_batches AS batch
   WHERE batch.id = reservation_row.batch_id FOR UPDATE;

  SELECT movement.*
    INTO existing_movement
    FROM game.inventory_movements AS movement
   WHERE movement.idempotency_key = p_idempotency_key;

  IF FOUND THEN
    IF existing_movement.batch_id <> reservation_row.batch_id
       OR existing_movement.movement_type <> 'consumption'
       OR existing_movement.quantity_delta <> -p_quantity
       OR existing_movement.source_type <> 'reservation'
       OR existing_movement.source_id <> reservation_row.id::text THEN
      RAISE EXCEPTION 'idempotency key reused with different reservation consumption'
        USING ERRCODE = '23505';
    END IF;
    RETURN QUERY
      SELECT reservation_row.id, reservation_row.remaining_quantity, false;
    RETURN;
  END IF;

  IF reservation_row.status <> 'active'
     OR p_quantity > reservation_row.remaining_quantity THEN
    RAISE EXCEPTION 'reservation does not contain enough active quantity'
      USING ERRCODE = '23514';
  END IF;

  current_balance := game.inventory_batch_balance(reservation_row.batch_id);
  IF current_balance < p_quantity THEN
    RAISE EXCEPTION 'reserved inventory balance is no longer available'
      USING ERRCODE = '23514';
  END IF;

  INSERT INTO game.inventory_movements
    (batch_id, movement_type, quantity_delta, source_type, source_id, idempotency_key)
  VALUES
    (reservation_row.batch_id, 'consumption', -p_quantity, 'reservation',
     reservation_row.id::text, p_idempotency_key);

  UPDATE game.inventory_reservations AS reservation
     SET remaining_quantity = reservation.remaining_quantity - p_quantity,
         status = CASE
           WHEN reservation.remaining_quantity - p_quantity = 0 THEN 'consumed'
           ELSE 'active'
         END,
         resolved_at = CASE
           WHEN reservation.remaining_quantity - p_quantity = 0 THEN clock_timestamp()
           ELSE NULL
         END
   WHERE reservation.id = p_reservation_id
  RETURNING reservation.* INTO reservation_row;

  RETURN QUERY
    SELECT reservation_row.id, reservation_row.remaining_quantity, true;
END;
$$;

CREATE OR REPLACE FUNCTION game.resolve_inventory_reservation(
  p_reservation_id uuid,
  p_resolution text,
  p_idempotency_key text
)
RETURNS TABLE(reservation_id uuid, status text, applied boolean, resulting_balance numeric(20,3))
LANGUAGE plpgsql AS $$
DECLARE
  reservation_row game.inventory_reservations%ROWTYPE;
  existing_movement game.inventory_movements%ROWTYPE;
  current_balance numeric(20,3);
  reserved_quantity numeric(20,3);
BEGIN
  SELECT reservation.*
    INTO reservation_row
    FROM game.inventory_reservations AS reservation
   WHERE reservation.id = p_reservation_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'reservation not found' USING ERRCODE = 'P0002';
  END IF;

  PERFORM 1 FROM game.inventory_batches AS batch
   WHERE batch.id = reservation_row.batch_id FOR UPDATE;

  IF reservation_row.status <> 'active' THEN
    RETURN QUERY
      SELECT reservation_row.id, reservation_row.status, false,
        game.inventory_batch_balance(reservation_row.batch_id);
    RETURN;
  END IF;

  IF p_resolution NOT IN ('consume', 'release', 'expire') THEN
    RAISE EXCEPTION 'unsupported reservation resolution' USING ERRCODE = '22023';
  END IF;

  reserved_quantity := reservation_row.remaining_quantity;

  IF p_resolution = 'consume' THEN
    current_balance := game.inventory_batch_balance(reservation_row.batch_id);
    IF current_balance < reserved_quantity THEN
      RAISE EXCEPTION 'reserved inventory balance is no longer available'
        USING ERRCODE = '23514';
    END IF;

    INSERT INTO game.inventory_movements
      (batch_id, movement_type, quantity_delta, source_type, source_id, idempotency_key)
    VALUES
      (reservation_row.batch_id, 'consumption', -reserved_quantity, 'reservation',
       reservation_row.id::text, p_idempotency_key)
    ON CONFLICT (idempotency_key) DO NOTHING
    RETURNING movement.* INTO existing_movement;

    IF existing_movement.id IS NULL THEN
      SELECT movement.*
        INTO existing_movement
        FROM game.inventory_movements AS movement
       WHERE movement.idempotency_key = p_idempotency_key;
      IF existing_movement.batch_id <> reservation_row.batch_id
         OR existing_movement.quantity_delta <> -reserved_quantity
         OR existing_movement.source_type <> 'reservation'
         OR existing_movement.source_id <> reservation_row.id::text THEN
        RAISE EXCEPTION 'idempotency key reused with different resolution'
          USING ERRCODE = '23505';
      END IF;
    END IF;
  END IF;

  UPDATE game.inventory_reservations AS reservation
     SET remaining_quantity = 0,
         status = CASE p_resolution
           WHEN 'consume' THEN 'consumed'
           WHEN 'release' THEN 'released'
           ELSE 'expired'
         END,
         resolved_at = clock_timestamp()
   WHERE reservation.id = p_reservation_id
  RETURNING reservation.* INTO reservation_row;

  RETURN QUERY
    SELECT reservation_row.id, reservation_row.status, true,
      game.inventory_batch_balance(reservation_row.batch_id);
END;
$$;

COMMENT ON FUNCTION game.consume_inventory_reservation_quantity IS
  'Consumes an exact part of an active reservation and keeps the unfilled remainder reserved; fully transactional and idempotent.';
COMMENT ON COLUMN game.inventory_reservations.remaining_quantity IS
  'Unconsumed quantity still held by this reservation; zero for resolved reservations.';
