-- Atomic transfer of a reserved inventory quantity between settlement-owned stores.
-- This is the physical-delivery primitive used by the world market matcher.

CREATE TABLE game.inventory_transfers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  world_id uuid NOT NULL REFERENCES game.worlds(id) ON DELETE RESTRICT,
  reservation_id uuid NOT NULL REFERENCES game.inventory_reservations(id) ON DELETE RESTRICT,
  source_batch_id uuid NOT NULL REFERENCES game.inventory_batches(id) ON DELETE RESTRICT,
  destination_batch_id uuid NOT NULL REFERENCES game.inventory_batches(id) ON DELETE RESTRICT,
  source_settlement_id uuid NOT NULL REFERENCES game.settlements(id) ON DELETE RESTRICT,
  destination_settlement_id uuid NOT NULL REFERENCES game.settlements(id) ON DELETE RESTRICT,
  quantity numeric(20,3) NOT NULL CHECK (quantity > 0),
  idempotency_key text NOT NULL UNIQUE,
  transferred_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CHECK (source_settlement_id <> destination_settlement_id),
  CHECK (source_batch_id <> destination_batch_id)
);
CREATE INDEX inventory_transfers_world_history_idx
  ON game.inventory_transfers (world_id, transferred_at DESC, id DESC);
CREATE INDEX inventory_transfers_reservation_idx
  ON game.inventory_transfers (reservation_id, transferred_at);

CREATE FUNCTION game.prevent_inventory_transfer_mutation()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'inventory transfer history is immutable'
    USING ERRCODE = '55000';
END;
$$;
CREATE TRIGGER inventory_transfers_immutable
BEFORE UPDATE OR DELETE ON game.inventory_transfers
FOR EACH ROW EXECUTE FUNCTION game.prevent_inventory_transfer_mutation();

CREATE FUNCTION game.transfer_reserved_inventory(
  p_reservation_id uuid,
  p_quantity numeric(20,3),
  p_destination_storage_location_id uuid,
  p_idempotency_key text
)
RETURNS TABLE(transfer_id uuid, destination_batch_id uuid, applied boolean)
LANGUAGE plpgsql AS $$
DECLARE
  reservation_row game.inventory_reservations%ROWTYPE;
  source_batch game.inventory_batches%ROWTYPE;
  destination_storage game.storage_locations%ROWTYPE;
  source_settlement uuid;
  destination_settlement uuid;
  source_world uuid;
  destination_world uuid;
  current_balance numeric(20,3);
  current_tick bigint;
  existing_transfer game.inventory_transfers%ROWTYPE;
  new_batch_id uuid;
  new_transfer_id uuid;
BEGIN
  IF p_quantity IS NULL OR p_quantity <= 0
     OR p_destination_storage_location_id IS NULL
     OR p_idempotency_key IS NULL OR length(trim(p_idempotency_key)) = 0 THEN
    RAISE EXCEPTION 'positive quantity, destination storage and idempotency key are required'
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

  SELECT transfer.*
    INTO existing_transfer
    FROM game.inventory_transfers AS transfer
   WHERE transfer.idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF existing_transfer.reservation_id <> p_reservation_id
       OR existing_transfer.quantity <> p_quantity THEN
      RAISE EXCEPTION 'inventory transfer key reused with different request'
        USING ERRCODE = '23505';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM game.inventory_batches AS batch
       WHERE batch.id = existing_transfer.destination_batch_id
         AND batch.storage_location_id = p_destination_storage_location_id
    ) THEN
      RAISE EXCEPTION 'inventory transfer destination differs from original request'
        USING ERRCODE = '23505';
    END IF;
    RETURN QUERY SELECT existing_transfer.id, existing_transfer.destination_batch_id, false;
    RETURN;
  END IF;

  SELECT batch.*
    INTO source_batch
    FROM game.inventory_batches AS batch
   WHERE batch.id = reservation_row.batch_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'source inventory batch not found' USING ERRCODE = 'P0002';
  END IF;

  SELECT storage.*
    INTO destination_storage
    FROM game.storage_locations AS storage
   WHERE storage.id = p_destination_storage_location_id
   FOR UPDATE;
  IF NOT FOUND OR destination_storage.status <> 'active' THEN
    RAISE EXCEPTION 'active destination storage is required' USING ERRCODE = '23514';
  END IF;

  SELECT owner.settlement_id, settlement.world_id
    INTO source_settlement, source_world
    FROM game.storage_locations AS storage
    JOIN game.asset_owners AS owner ON owner.id = storage.asset_owner_id
    JOIN game.settlements AS settlement ON settlement.id = owner.settlement_id
   WHERE storage.id = source_batch.storage_location_id
     AND storage.status = 'active';
  IF source_settlement IS NULL THEN
    RAISE EXCEPTION 'source storage has no active settlement owner' USING ERRCODE = '23514';
  END IF;

  SELECT owner.settlement_id, settlement.world_id
    INTO destination_settlement, destination_world
    FROM game.asset_owners AS owner
    JOIN game.settlements AS settlement ON settlement.id = owner.settlement_id
   WHERE owner.id = destination_storage.asset_owner_id;

  IF destination_settlement IS NULL
     OR source_settlement = destination_settlement
     OR source_world <> destination_world THEN
    RAISE EXCEPTION 'inventory can only transfer between distinct settlements in the same world'
      USING ERRCODE = '23514';
  END IF;

  IF reservation_row.purpose_type <> 'market_sell'
     OR reservation_row.status <> 'active'
     OR p_quantity > reservation_row.remaining_quantity THEN
    RAISE EXCEPTION 'an active market sell reservation with sufficient remaining quantity is required'
      USING ERRCODE = '23514';
  END IF;

  current_tick := game.current_world_tick(source_world);
  IF source_batch.expires_tick IS NOT NULL AND source_batch.expires_tick <= current_tick THEN
    RAISE EXCEPTION 'expired inventory cannot be transferred'
      USING ERRCODE = '23514';
  END IF;

  current_balance := game.inventory_batch_balance(source_batch.id);
  IF current_balance < p_quantity THEN
    RAISE EXCEPTION 'reserved inventory balance is no longer available'
      USING ERRCODE = '23514';
  END IF;

  INSERT INTO game.inventory_batches
    (storage_location_id, good_id, quantity, quality, produced_tick, expires_tick,
     source_type, source_id, idempotency_key)
  VALUES
    (destination_storage.id, source_batch.good_id, p_quantity, source_batch.quality,
     source_batch.produced_tick, source_batch.expires_tick, 'market_transfer',
     source_batch.id::text, 'market-transfer-batch:' || p_idempotency_key)
  RETURNING id INTO new_batch_id;

  INSERT INTO game.inventory_movements
    (batch_id, movement_type, quantity_delta, source_type, source_id, idempotency_key, metadata)
  VALUES
    (source_batch.id, 'sale', -p_quantity, 'market_transfer', p_idempotency_key,
     'market-transfer-out:' || p_idempotency_key,
     jsonb_build_object('destinationBatchId', new_batch_id)),
    (new_batch_id, 'transfer_in', p_quantity, 'market_transfer', p_idempotency_key,
     'market-transfer-in:' || p_idempotency_key,
     jsonb_build_object('sourceBatchId', source_batch.id));

  UPDATE game.inventory_reservations AS reservation
     SET remaining_quantity = reservation.remaining_quantity - p_quantity,
         status = CASE WHEN reservation.remaining_quantity - p_quantity = 0
                       THEN 'consumed' ELSE 'active' END,
         resolved_at = CASE WHEN reservation.remaining_quantity - p_quantity = 0
                             THEN clock_timestamp() ELSE NULL END
   WHERE reservation.id = p_reservation_id
  RETURNING reservation.* INTO reservation_row;

  INSERT INTO game.inventory_transfers
    (world_id, reservation_id, source_batch_id, destination_batch_id,
     source_settlement_id, destination_settlement_id, quantity, idempotency_key)
  VALUES
    (source_world, p_reservation_id, source_batch.id, new_batch_id,
     source_settlement, destination_settlement, p_quantity, p_idempotency_key)
  RETURNING id INTO new_transfer_id;

  INSERT INTO game.audit_events (world_id, action, entity_type, entity_id, metadata)
  VALUES (source_world, 'market.inventory.transferred', 'inventory_transfer', new_transfer_id,
          jsonb_build_object('sourceSettlementId', source_settlement,
                             'destinationSettlementId', destination_settlement,
                             'goodId', source_batch.good_id,
                             'quantity', p_quantity,
                             'sourceBatchId', source_batch.id,
                             'destinationBatchId', new_batch_id));

  INSERT INTO game.outbox_events
    (world_id, aggregate_type, aggregate_id, event_type, payload, deduplication_key)
  VALUES
    (source_world, 'inventory_transfer', new_transfer_id, 'market.inventory.transferred',
     jsonb_build_object('sourceSettlementId', source_settlement,
                        'destinationSettlementId', destination_settlement,
                        'quantity', p_quantity,
                        'destinationBatchId', new_batch_id),
     'market-inventory-transfer:' || new_transfer_id::text);

  RETURN QUERY SELECT new_transfer_id, new_batch_id, true;
END;
$$;

COMMENT ON TABLE game.inventory_transfers IS
  'Immutable provenance-preserving transfers of reserved goods between settlement-owned stores in one world.';
COMMENT ON FUNCTION game.transfer_reserved_inventory IS
  'Moves an exact partial quantity from a market sell reservation to another settlement store; writes both inventory ledgers, decrements the hold, audits and emits outbox atomically.';
