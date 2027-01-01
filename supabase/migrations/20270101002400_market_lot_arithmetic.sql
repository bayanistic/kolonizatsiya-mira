-- Market quantity and price arithmetic.
-- One order quantity is an integer number of catalog-defined lots.
-- Initial lot size is one catalog unit; final per-good tuning follows simulation.

ALTER TABLE game.goods_catalog
  ADD COLUMN market_lot_size numeric(20,3) NOT NULL DEFAULT 1
  CHECK (market_lot_size > 0);

COMMENT ON COLUMN game.goods_catalog.market_lot_size IS
  'Exact number of inventory units in one market lot. Market orders use integer lots and integer silver coins per lot, avoiding fractional currency and per-fill rounding. Do not change while open orders or active market reservations reference the good.';
