-- A sell order must never commit without its complete inventory backing.
-- This complements the deferred aggregate check fired by reservation-link inserts.

CREATE FUNCTION game.assert_market_sell_order_has_inventory_reservation()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  total_reserved numeric(30,3);
  expected_total numeric(30,3);
BEGIN
  IF NEW.side <> 'sell' THEN
    RETURN NULL;
  END IF;

  SELECT COALESCE(sum(link.reserved_quantity), 0)
    INTO total_reserved
    FROM game.market_order_inventory_reservations AS link
   WHERE link.order_id = NEW.id;

  expected_total := NEW.market_lot_size_snapshot * NEW.original_lots;
  IF total_reserved <> expected_total THEN
    RAISE EXCEPTION 'sell orders must commit with inventory reservations covering the complete order quantity'
      USING ERRCODE = '23514';
  END IF;
  RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER market_sell_order_requires_inventory_reservation
AFTER INSERT ON game.market_orders
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION game.assert_market_sell_order_has_inventory_reservation();

COMMENT ON FUNCTION game.assert_market_sell_order_has_inventory_reservation IS
  'Prevents a sell order from committing unless its complete quantity is backed by one or more inventory reservations.';
