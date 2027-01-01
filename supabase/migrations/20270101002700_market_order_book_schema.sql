-- Persistent order book and immutable trade records.
-- Matching and settlement are added only after this schema is verified in CI.

CREATE TABLE game.market_orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  world_id uuid NOT NULL REFERENCES game.worlds(id) ON DELETE RESTRICT,
  settlement_id uuid NOT NULL REFERENCES game.settlements(id) ON DELETE RESTRICT,
  player_id uuid NOT NULL REFERENCES game.players(id) ON DELETE RESTRICT,
  good_id uuid NOT NULL REFERENCES game.goods_catalog(id) ON DELETE RESTRICT,
  side text NOT NULL CHECK (side IN ('buy', 'sell')),
  limit_price_per_lot bigint NOT NULL CHECK (limit_price_per_lot > 0),
  market_lot_size_snapshot numeric(20,3) NOT NULL CHECK (market_lot_size_snapshot > 0),
  original_lots bigint NOT NULL CHECK (original_lots > 0),
  filled_lots bigint NOT NULL DEFAULT 0 CHECK (filled_lots >= 0),
  remaining_lots bigint NOT NULL CHECK (remaining_lots >= 0),
  status text NOT NULL DEFAULT 'open'
    CHECK (status IN ('open', 'partially_filled', 'filled', 'cancelled', 'expired')),
  time_in_force text NOT NULL DEFAULT 'gtc'
    CHECK (time_in_force IN ('gtc', 'ioc', 'day')),
  financial_reservation_id uuid UNIQUE
    REFERENCES game.financial_account_reservations(id) ON DELETE RESTRICT,
  idempotency_key text NOT NULL UNIQUE,
  request_fingerprint text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  closed_at timestamptz,
  CHECK (filled_lots + remaining_lots = original_lots),
  CHECK (
    (status = 'open' AND filled_lots = 0 AND remaining_lots = original_lots AND closed_at IS NULL)
    OR (status = 'partially_filled' AND filled_lots > 0 AND remaining_lots > 0 AND closed_at IS NULL)
    OR (status = 'filled' AND filled_lots = original_lots AND remaining_lots = 0 AND closed_at IS NOT NULL)
    OR (status IN ('cancelled', 'expired') AND remaining_lots >= 0 AND closed_at IS NOT NULL)
  ),
  CHECK (
    (side = 'buy' AND financial_reservation_id IS NOT NULL)
    OR (side = 'sell' AND financial_reservation_id IS NULL)
  )
);

CREATE INDEX market_orders_book_priority_idx
  ON game.market_orders (world_id, good_id, side, limit_price_per_lot, created_at, id)
  WHERE status IN ('open', 'partially_filled');
CREATE INDEX market_orders_owner_history_idx
  ON game.market_orders (player_id, created_at DESC, id DESC);
CREATE INDEX market_orders_settlement_history_idx
  ON game.market_orders (settlement_id, created_at DESC, id DESC);

CREATE TABLE game.market_order_inventory_reservations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id uuid NOT NULL REFERENCES game.market_orders(id) ON DELETE RESTRICT,
  inventory_reservation_id uuid NOT NULL UNIQUE
    REFERENCES game.inventory_reservations(id) ON DELETE RESTRICT,
  reserved_quantity numeric(20,3) NOT NULL CHECK (reserved_quantity > 0),
  remaining_quantity numeric(20,3) NOT NULL CHECK (
    remaining_quantity >= 0 AND remaining_quantity <= reserved_quantity
  ),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CHECK (remaining_quantity <= reserved_quantity)
);
CREATE INDEX market_order_inventory_reservations_order_idx
  ON game.market_order_inventory_reservations (order_id)
  WHERE remaining_quantity > 0;

CREATE TABLE game.market_trades (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  world_id uuid NOT NULL REFERENCES game.worlds(id) ON DELETE RESTRICT,
  good_id uuid NOT NULL REFERENCES game.goods_catalog(id) ON DELETE RESTRICT,
  buy_order_id uuid NOT NULL REFERENCES game.market_orders(id) ON DELETE RESTRICT,
  sell_order_id uuid NOT NULL REFERENCES game.market_orders(id) ON DELETE RESTRICT,
  buyer_settlement_id uuid NOT NULL REFERENCES game.settlements(id) ON DELETE RESTRICT,
  seller_settlement_id uuid NOT NULL REFERENCES game.settlements(id) ON DELETE RESTRICT,
  quantity_lots bigint NOT NULL CHECK (quantity_lots > 0),
  execution_price_per_lot bigint NOT NULL CHECK (execution_price_per_lot > 0),
  silver_amount bigint NOT NULL CHECK (silver_amount > 0),
  inventory_transfer_id uuid NOT NULL UNIQUE
    REFERENCES game.inventory_transfers(id) ON DELETE RESTRICT,
  financial_transaction_id uuid NOT NULL UNIQUE
    REFERENCES game.financial_transactions(id) ON DELETE RESTRICT,
  idempotency_key text NOT NULL UNIQUE,
  executed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CHECK (buy_order_id <> sell_order_id),
  CHECK (buyer_settlement_id <> seller_settlement_id),
  CHECK (silver_amount = quantity_lots * execution_price_per_lot)
);
CREATE INDEX market_trades_world_history_idx
  ON game.market_trades (world_id, executed_at DESC, id DESC);
CREATE INDEX market_trades_good_history_idx
  ON game.market_trades (world_id, good_id, executed_at DESC, id DESC);
CREATE INDEX market_trades_buyer_history_idx
  ON game.market_trades (buyer_settlement_id, executed_at DESC, id DESC);
CREATE INDEX market_trades_seller_history_idx
  ON game.market_trades (seller_settlement_id, executed_at DESC, id DESC);

CREATE FUNCTION game.prevent_market_trade_mutation()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'market trade history is immutable'
    USING ERRCODE = '55000';
END;
$$;
CREATE TRIGGER market_trades_immutable
BEFORE UPDATE OR DELETE ON game.market_trades
FOR EACH ROW EXECUTE FUNCTION game.prevent_market_trade_mutation();

CREATE FUNCTION game.guard_market_order_mutation()
RETURNS trigger LANGUAGE plpgsql AS $$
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
     OR NEW.filled_lots < OLD.filled_lots
     OR NEW.remaining_lots > OLD.remaining_lots
     OR NEW.updated_at < OLD.updated_at THEN
    RAISE EXCEPTION 'market order identity is immutable and fill progress cannot be reversed'
      USING ERRCODE = '55000';
  END IF;

  IF OLD.status IN ('filled', 'cancelled', 'expired') THEN
    RAISE EXCEPTION 'closed market orders cannot be modified'
      USING ERRCODE = '55000';
  END IF;

  RETURN NEW;
END;
$$;
CREATE TRIGGER market_orders_guard
BEFORE UPDATE OR DELETE ON game.market_orders
FOR EACH ROW EXECUTE FUNCTION game.guard_market_order_mutation();

CREATE FUNCTION game.prevent_market_order_reservation_mutation()
RETURNS trigger LANGUAGE plpgsql AS $$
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
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER market_order_inventory_reservations_guard
BEFORE UPDATE OR DELETE ON game.market_order_inventory_reservations
FOR EACH ROW EXECUTE FUNCTION game.prevent_market_order_reservation_mutation();

COMMENT ON TABLE game.market_orders IS
  'Persistent world-scoped limit order book. Matching and all settlement side effects must run in one database transaction.';
COMMENT ON TABLE game.market_order_inventory_reservations IS
  'Maps sell orders to their FEFO inventory reservations, allowing one order to span multiple warehouse batches.';
COMMENT ON TABLE game.market_trades IS
  'Immutable executed market trades linked to the exact inventory transfer and balanced financial ledger transaction.';
