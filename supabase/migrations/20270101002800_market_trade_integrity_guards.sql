-- Cross-aggregate integrity guards for market orders and executed trades.
-- These constraints make the immutable trade record prove that inventory and
-- silver moved between the exact counterparties represented by the orders.

CREATE OR REPLACE FUNCTION game.guard_market_order_progress()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  filled_delta bigint;
  remaining_delta bigint;
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'market order history cannot be deleted'
      USING ERRCODE = '55000';
  END IF;

  IF NEW.id <> OLD.id
     OR NEW.world_id <> OLD.world_id
     OR NEW.settlement_id <> OLD.settlement_id
     OR NEW.player_id <> OLD.player_id
     OR NEW.good_id <> OLD.good_id
     OR NEW.side <> OLD.side
     OR NEW.limit_price_per_lot <> OLD.limit_price_per_lot
     OR NEW.market_lot_size_snapshot <> OLD.market_lot_size_snapshot
     OR NEW.original_lots <> OLD.original_lots
     OR NEW.time_in_force <> OLD.time_in_force
     OR NEW.financial_reservation_id IS DISTINCT FROM OLD.financial_reservation_id
     OR NEW.idempotency_key <> OLD.idempotency_key
     OR NEW.request_fingerprint <> OLD.request_fingerprint
     OR NEW.created_at <> OLD.created_at
     OR NEW.updated_at < OLD.updated_at THEN
    RAISE EXCEPTION 'market order identity is immutable'
      USING ERRCODE = '55000';
  END IF;

  IF OLD.status IN ('filled', 'cancelled', 'expired') THEN
    RAISE EXCEPTION 'closed market orders cannot be modified'
      USING ERRCODE = '55000';
  END IF;

  filled_delta := NEW.filled_lots - OLD.filled_lots;
  remaining_delta := OLD.remaining_lots - NEW.remaining_lots;
  IF filled_delta < 0 OR remaining_delta < 0 OR filled_delta <> remaining_delta THEN
    RAISE EXCEPTION 'market order fill progress must move filled and remaining lots by the same amount'
      USING ERRCODE = '23514';
  END IF;

  IF NEW.status = 'cancelled' AND NEW.remaining_lots = 0 THEN
    RAISE EXCEPTION 'an exhausted order must be marked filled, not cancelled'
      USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER market_orders_guard ON game.market_orders;
CREATE TRIGGER market_orders_guard
BEFORE UPDATE OR DELETE ON game.market_orders
FOR EACH ROW EXECUTE FUNCTION game.guard_market_order_progress();

CREATE FUNCTION game.guard_market_order_inventory_reservation_link()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  order_row game.market_orders%ROWTYPE;
  reservation_row game.inventory_reservations%ROWTYPE;
  batch_row game.inventory_batches%ROWTYPE;
  storage_settlement_id uuid;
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

  IF batch_row.good_id <> order_row.good_id
     OR storage_settlement_id <> order_row.settlement_id
     OR NEW.reserved_quantity <> order_row.market_lot_size_snapshot * order_row.original_lots THEN
    RAISE EXCEPTION 'reserved inventory must match the order good, owner and exact lot quantity'
      USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER market_order_inventory_reservations_guard ON game.market_order_inventory_reservations;
CREATE TRIGGER market_order_inventory_reservations_guard
BEFORE INSERT OR UPDATE OR DELETE ON game.market_order_inventory_reservations
FOR EACH ROW EXECUTE FUNCTION game.guard_market_order_inventory_reservation_link();

CREATE FUNCTION game.sync_market_order_inventory_reservation_remaining()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.remaining_quantity < OLD.remaining_quantity THEN
    UPDATE game.market_order_inventory_reservations
       SET remaining_quantity = NEW.remaining_quantity
     WHERE inventory_reservation_id = NEW.id
       AND remaining_quantity > NEW.remaining_quantity;
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER inventory_reservation_market_order_sync
AFTER UPDATE OF remaining_quantity ON game.inventory_reservations
FOR EACH ROW EXECUTE FUNCTION game.sync_market_order_inventory_reservation_remaining();

CREATE FUNCTION game.validate_market_trade_integrity()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  buy_row game.market_orders%ROWTYPE;
  sell_row game.market_orders%ROWTYPE;
  transfer_row game.inventory_transfers%ROWTYPE;
  transaction_row game.financial_transactions%ROWTYPE;
  buyer_player_id uuid;
  seller_player_id uuid;
  buyer_debit numeric(30,0);
  seller_credit numeric(30,0);
  expected_quantity numeric(20,3);
BEGIN
  SELECT * INTO buy_row FROM game.market_orders WHERE id = NEW.buy_order_id FOR UPDATE;
  SELECT * INTO sell_row FROM game.market_orders WHERE id = NEW.sell_order_id FOR UPDATE;

  IF buy_row.id IS NULL OR sell_row.id IS NULL
     OR buy_row.side <> 'buy' OR sell_row.side <> 'sell'
     OR buy_row.world_id <> NEW.world_id OR sell_row.world_id <> NEW.world_id
     OR buy_row.good_id <> NEW.good_id OR sell_row.good_id <> NEW.good_id
     OR buy_row.settlement_id <> NEW.buyer_settlement_id
     OR sell_row.settlement_id <> NEW.seller_settlement_id
     OR buy_row.player_id = sell_row.player_id
     OR NEW.execution_price_per_lot > buy_row.limit_price_per_lot
     OR NEW.execution_price_per_lot < sell_row.limit_price_per_lot
     OR NEW.quantity_lots > buy_row.remaining_lots
     OR NEW.quantity_lots > sell_row.remaining_lots THEN
    RAISE EXCEPTION 'trade does not satisfy its buy and sell orders'
      USING ERRCODE = '23514';
  END IF;

  expected_quantity := NEW.quantity_lots * buy_row.market_lot_size_snapshot;
  IF buy_row.market_lot_size_snapshot <> sell_row.market_lot_size_snapshot THEN
    RAISE EXCEPTION 'market lot snapshots differ between counterparties'
      USING ERRCODE = '23514';
  END IF;

  SELECT * INTO transfer_row
    FROM game.inventory_transfers
   WHERE id = NEW.inventory_transfer_id;
  IF NOT FOUND
     OR transfer_row.world_id <> NEW.world_id
     OR transfer_row.source_settlement_id <> NEW.seller_settlement_id
     OR transfer_row.destination_settlement_id <> NEW.buyer_settlement_id
     OR transfer_row.quantity <> expected_quantity THEN
    RAISE EXCEPTION 'trade inventory transfer does not match counterparties and lot quantity'
      USING ERRCODE = '23514';
  END IF;

  SELECT * INTO transaction_row
    FROM game.financial_transactions
   WHERE id = NEW.financial_transaction_id
     AND status = 'posted';
  IF NOT FOUND OR transaction_row.world_id <> NEW.world_id THEN
    RAISE EXCEPTION 'posted same-world financial transaction required for trade'
      USING ERRCODE = '23514';
  END IF;

  SELECT account.player_id INTO buyer_player_id
    FROM game.financial_postings AS posting
    JOIN game.financial_accounts AS account ON account.id = posting.account_id
   WHERE posting.transaction_id = transaction_row.id
     AND posting.side = 'debit'
     AND account.account_type = 'player_wallet'
     AND account.settlement_id IS NULL;

  SELECT account.player_id INTO seller_player_id
    FROM game.financial_postings AS posting
    JOIN game.financial_accounts AS account ON account.id = posting.account_id
   WHERE posting.transaction_id = transaction_row.id
     AND posting.side = 'credit'
     AND account.account_type = 'player_wallet'
     AND account.settlement_id IS NULL;

  SELECT COALESCE(sum(posting.amount), 0) INTO buyer_debit
    FROM game.financial_postings AS posting
    JOIN game.financial_accounts AS account ON account.id = posting.account_id
   WHERE posting.transaction_id = transaction_row.id
     AND posting.side = 'debit'
     AND account.account_type = 'player_wallet'
     AND account.player_id = buy_row.player_id;

  SELECT COALESCE(sum(posting.amount), 0) INTO seller_credit
    FROM game.financial_postings AS posting
    JOIN game.financial_accounts AS account ON account.id = posting.account_id
   WHERE posting.transaction_id = transaction_row.id
     AND posting.side = 'credit'
     AND account.account_type = 'player_wallet'
     AND account.player_id = sell_row.player_id;

  IF buyer_player_id <> buy_row.player_id
     OR seller_player_id <> sell_row.player_id
     OR buyer_debit <> NEW.silver_amount
     OR seller_credit <> NEW.silver_amount
     OR NEW.silver_amount <> NEW.quantity_lots * NEW.execution_price_per_lot THEN
    RAISE EXCEPTION 'trade ledger postings do not match buyer, seller and exact silver amount'
      USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END;
$$;
CREATE TRIGGER market_trades_integrity
BEFORE INSERT ON game.market_trades
FOR EACH ROW EXECUTE FUNCTION game.validate_market_trade_integrity();

COMMENT ON FUNCTION game.validate_market_trade_integrity IS
  'Rejects market trade records unless the linked orders, physical inventory transfer and posted silver ledger all agree exactly.';
