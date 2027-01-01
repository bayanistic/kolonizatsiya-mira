-- Transaction-safe stock operations.
-- All stock changes must go through these functions; application roles should
-- receive EXECUTE on them and no direct INSERT/UPDATE/DELETE on ledger tables.

CREATE FUNCTION game.inventory_batch_balance(p_batch_id uuid)
RETURNS numeric(20,3)
LANGUAGE sql STABLE STRICT AS $$
  SELECT COALESCE(SUM(quantity_delta), 0)::numeric(20,3)
  FROM game.inventory_movements
  WHERE batch_id = p_batch_id
$$;

CREATE FUNCTION game.inventory_batch_reserved(p_batch_id uuid)
RETURNS numeric(20,3)
LANGUAGE sql STABLE STRICT AS $$
  SELECT COALESCE(SUM(quantity), 0)::numeric(20,3)
  FROM game.inventory_reservations
  WHERE batch_id = p_batch_id AND status = 'active'
$$;

CREATE FUNCTION game.post_inventory_movement(
  p_batch_id uuid,
  p_movement_type text,
  p_quantity_delta numeric(20,3),
  p_source_type text,
  p_source_id text,
  p_idempotency_key text,
  p_metadata jsonb DEFAULT '{}'::jsonb
)
RETURNS TABLE(movement_id uuid, applied boolean, resulting_balance numeric(20,3))
LANGUAGE plpgsql AS $$
DECLARE
  batch_row game.inventory_batches%ROWTYPE;
  existing_row game.inventory_movements%ROWTYPE;
  current_balance numeric(20,3);
  reserved_balance numeric(20,3);
  new_id uuid;
BEGIN
  IF p_quantity_delta = 0 THEN
    RAISE EXCEPTION 'inventory movement cannot be zero' USING ERRCODE = '22023';
  END IF;
  IF p_movement_type NOT IN ('receipt','consumption','sale','transfer_in','transfer_out','spoilage','adjustment','reservation_release') THEN
    RAISE EXCEPTION 'unsupported inventory movement type' USING ERRCODE = '22023';
  END IF;
  IF p_idempotency_key IS NULL OR length(trim(p_idempotency_key)) = 0 THEN
    RAISE EXCEPTION 'idempotency key is required' USING ERRCODE = '22023';
  END IF;
  IF p_metadata IS NULL OR jsonb_typeof(p_metadata) <> 'object' THEN
    RAISE EXCEPTION 'movement metadata must be an object' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO batch_row FROM game.inventory_batches WHERE id = p_batch_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'inventory batch not found' USING ERRCODE = 'P0002'; END IF;

  SELECT * INTO existing_row FROM game.inventory_movements
    WHERE idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF existing_row.batch_id <> p_batch_id OR existing_row.quantity_delta <> p_quantity_delta
       OR existing_row.movement_type <> p_movement_type THEN
      RAISE EXCEPTION 'idempotency key reused with different movement' USING ERRCODE = '23505';
    END IF;
    RETURN QUERY SELECT existing_row.id, false, game.inventory_batch_balance(p_batch_id);
    RETURN;
  END IF;

  current_balance := game.inventory_batch_balance(p_batch_id);
  reserved_balance := game.inventory_batch_reserved(p_batch_id);
  IF current_balance + p_quantity_delta < reserved_balance THEN
    RAISE EXCEPTION 'movement would consume reserved or unavailable stock' USING ERRCODE = '23514';
  END IF;
  IF current_balance + p_quantity_delta < 0 THEN
    RAISE EXCEPTION 'inventory balance cannot become negative' USING ERRCODE = '23514';
  END IF;

  INSERT INTO game.inventory_movements
    (batch_id, movement_type, quantity_delta, source_type, source_id, idempotency_key, metadata)
  VALUES
    (p_batch_id, p_movement_type, p_quantity_delta, p_source_type, p_source_id, p_idempotency_key, p_metadata)
  RETURNING id INTO new_id;

  RETURN QUERY SELECT new_id, true, current_balance + p_quantity_delta;
END;
$$;

CREATE FUNCTION game.reserve_inventory(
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
  IF p_quantity IS NULL OR p_quantity <= 0 THEN
    RAISE EXCEPTION 'reservation quantity must be positive' USING ERRCODE = '22023';
  END IF;
  IF p_idempotency_key IS NULL OR length(trim(p_idempotency_key)) = 0 THEN
    RAISE EXCEPTION 'idempotency key is required' USING ERRCODE = '22023';
  END IF;

  PERFORM 1 FROM game.inventory_batches WHERE id = p_batch_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'inventory batch not found' USING ERRCODE = 'P0002'; END IF;

  SELECT * INTO existing_row FROM game.inventory_reservations
    WHERE idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF existing_row.batch_id <> p_batch_id OR existing_row.quantity <> p_quantity
       OR existing_row.purpose_type <> p_purpose_type OR existing_row.purpose_id <> p_purpose_id THEN
      RAISE EXCEPTION 'idempotency key reused with different reservation' USING ERRCODE = '23505';
    END IF;
    RETURN QUERY SELECT existing_row.id, false,
      game.inventory_batch_balance(p_batch_id) - game.inventory_batch_reserved(p_batch_id);
    RETURN;
  END IF;

  current_balance := game.inventory_batch_balance(p_batch_id);
  current_reserved := game.inventory_batch_reserved(p_batch_id);
  IF current_balance - current_reserved < p_quantity THEN
    RAISE EXCEPTION 'insufficient unreserved inventory' USING ERRCODE = '23514';
  END IF;

  INSERT INTO game.inventory_reservations
    (batch_id, quantity, purpose_type, purpose_id, idempotency_key, expires_at)
  VALUES (p_batch_id, p_quantity, p_purpose_type, p_purpose_id, p_idempotency_key, p_expires_at)
  RETURNING id INTO new_id;

  RETURN QUERY SELECT new_id, true, current_balance - current_reserved - p_quantity;
END;
$$;

CREATE FUNCTION game.resolve_inventory_reservation(
  p_reservation_id uuid,
  p_resolution text,
  p_idempotency_key text
)
RETURNS TABLE(reservation_id uuid, status text, applied boolean, resulting_balance numeric(20,3))
LANGUAGE plpgsql AS $$
DECLARE
  reservation_row game.inventory_reservations%ROWTYPE;
  existing_movement game.inventory_movements%ROWTYPE;
  movement_kind text;
  movement_delta numeric(20,3);
  current_balance numeric(20,3);
BEGIN
  SELECT * INTO reservation_row FROM game.inventory_reservations
    WHERE id = p_reservation_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'reservation not found' USING ERRCODE = 'P0002'; END IF;
  PERFORM 1 FROM game.inventory_batches WHERE id = reservation_row.batch_id FOR UPDATE;

  IF reservation_row.status <> 'active' THEN
    RETURN QUERY SELECT reservation_row.id, reservation_row.status, false,
      game.inventory_batch_balance(reservation_row.batch_id);
    RETURN;
  END IF;

  IF p_resolution NOT IN ('consume','release','expire') THEN
    RAISE EXCEPTION 'unsupported reservation resolution' USING ERRCODE = '22023';
  END IF;

  IF p_resolution = 'consume' THEN
    movement_kind := 'consumption';
    movement_delta := -reservation_row.quantity;
    current_balance := game.inventory_batch_balance(reservation_row.batch_id);
    IF current_balance < reservation_row.quantity THEN
      RAISE EXCEPTION 'reserved inventory balance is no longer available' USING ERRCODE = '23514';
    END IF;
    INSERT INTO game.inventory_movements
      (batch_id, movement_type, quantity_delta, source_type, source_id, idempotency_key)
    VALUES
      (reservation_row.batch_id, movement_kind, movement_delta, 'reservation',
       reservation_row.id::text, p_idempotency_key)
    ON CONFLICT (idempotency_key) DO NOTHING
    RETURNING * INTO existing_movement;
    IF existing_movement.id IS NULL THEN
      SELECT * INTO existing_movement FROM game.inventory_movements
        WHERE idempotency_key = p_idempotency_key;
      IF existing_movement.batch_id <> reservation_row.batch_id
         OR existing_movement.quantity_delta <> movement_delta THEN
        RAISE EXCEPTION 'idempotency key reused with different resolution' USING ERRCODE = '23505';
      END IF;
    END IF;
  END IF;

  UPDATE game.inventory_reservations
    SET status = CASE p_resolution WHEN 'consume' THEN 'consumed'
      WHEN 'release' THEN 'released' ELSE 'expired' END,
      resolved_at = now()
    WHERE id = reservation_row.id
    RETURNING * INTO reservation_row;

  RETURN QUERY SELECT reservation_row.id, reservation_row.status, true,
    game.inventory_batch_balance(reservation_row.batch_id);
END;
$$;

COMMENT ON FUNCTION game.post_inventory_movement IS
  'Serializes batch mutations, enforces non-negative available stock and idempotency.';
COMMENT ON FUNCTION game.reserve_inventory IS
  'Reserves only unreserved stock while holding a row lock on the inventory batch.';
COMMENT ON FUNCTION game.resolve_inventory_reservation IS
  'Atomically consumes or releases an active reservation; consumption writes an immutable movement.';
