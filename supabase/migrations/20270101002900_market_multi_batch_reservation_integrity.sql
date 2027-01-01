-- Allow one sell order to reserve stock across multiple warehouse batches.
-- Per-row checks validate each reservation; a deferred aggregate check validates
-- that the complete set of batch reservations covers the order exactly.

CREATE OR REPLACE FUNCTION game.guard_market_order_inventory_reservation_link()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  order_row game.market_orders%ROWTYPE;
  reservation_row game.inventory_reservations%ROWTYPE;
  batch_row game.inventory_batches%ROWTYPE;
  storage_settlement_id uuid;
  order_total_quantity numeric(30,3);
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'market order reservation history cannot be deleted'
      USING ERRCODE = '55000';
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF NEW.id <> OLD.id
       OR NEW.order_id <> OLD.order_id
       OR NEW.inventory_reservation_id <> OLD.inventory_reservation_id
       OR NEW.reserved_quantity <> OLD.reserved_quantity
       OR NEW.created_at <> OLD.created_at
       OR NEW.remaining_quantity > OLD.remaining_quantity THEN
      RAISE EXCEPTION 'market order reservation identity is immutable and remaining quantity can only decrease'
        USING ERRCODE = '55000';
    END IF;
    RETURN NEW;
  END IF;

  SELECT * INTO order_row
    FROM game.market_orders
   WHERE id = NEW.order_id
   FOR UPDATE;
  IF NOT FOUND OR order_row.side <> 'sell'
     OR order_row.status NOT IN ('open', 'partially_filled') THEN
    RAISE EXCEPTION 'active sell order required for inventory reservation link'
      USING ERRCODE = '23514';
  END IF;

  SELECT * INTO reservation_row
    FROM game.inventory_reservations
   WHERE id = NEW.inventory_reservation_id
   FOR UPDATE;
  IF NOT FOUND OR reservation_row.purpose_type <> 'market_sell'
     OR reservation_row.purpose_id <> order_row.id::text
     OR reservation_row.status <> 'active'
     OR reservation_row.remaining_quantity <> NEW.remaining_quantity
     OR reservation_row.quantity <> NEW.reserved_quantity THEN
    RAISE EXCEPTION 'inventory reservation does not belong to this sell order or quantity differs'
      USING ERRCODE = '23514';
  END IF;

  SELECT batch.* INTO batch_row
    FROM game.inventory_batches AS batch
   WHERE batch.id = reservation_row.batch_id;
  SELECT owner.settlement_id INTO storage_settlement_id
    FROM game.storage_locations AS storage
    JOIN game.asset_owners AS owner ON owner.id = storage.asset_owner_id
   WHERE storage.id = batch_row.storage_location_id
     AND storage.status = 'active';

  order_total_quantity := order_row.market_lot_size_snapshot * order_row.original_lots;
  IF batch_row.good_id <> order_row.good_id
     OR storage_settlement_id <> order_row.settlement_id
     OR NEW.reserved_quantity > order_total_quantity THEN
    RAISE EXCEPTION 'each reserved batch must match the order good and owner and not exceed total order quantity'
      USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END;
$$;

CREATE FUNCTION game.assert_market_sell_order_inventory_fully_reserved()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  order_row game.market_orders%ROWTYPE;
  total_reserved numeric(30,3);
  expected_total numeric(30,3);
BEGIN
  SELECT * INTO order_row
    FROM game.market_orders
   WHERE id = NEW.order_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'sell order disappeared before reservation validation'
      USING ERRCODE = '23503';
  END IF;

  SELECT COALESCE(sum(link.reserved_quantity), 0)
    INTO total_reserved
    FROM game.market_order_inventory_reservations AS link
   WHERE link.order_id = order_row.id;

  expected_total := order_row.market_lot_size_snapshot * order_row.original_lots;
  IF total_reserved <> expected_total THEN
    RAISE EXCEPTION 'sell order inventory reservations must equal the complete order quantity'
      USING ERRCODE = '23514';
  END IF;
  RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER market_sell_order_inventory_total_check
AFTER INSERT ON game.market_order_inventory_reservations
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION game.assert_market_sell_order_inventory_fully_reserved();

COMMENT ON FUNCTION game.assert_market_sell_order_inventory_fully_reserved IS
  'At transaction commit, verifies that all batch reservations together cover the sell order exactly.';
