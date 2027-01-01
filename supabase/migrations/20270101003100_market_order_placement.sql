-- Server-side creation of fully collateralized limit orders.
-- Matching and cancellation are separate operations. Until their lifecycle handlers
-- exist, only GTC orders are accepted.

CREATE FUNCTION game.place_market_order(
  p_player_id uuid,
  p_world_id uuid,
  p_good_id uuid,
  p_side text,
  p_limit_price_per_lot bigint,
  p_quantity_lots bigint,
  p_time_in_force text,
  p_idempotency_key text,
  p_request_fingerprint text
)
RETURNS TABLE(order_id uuid, applied boolean, order_status text)
LANGUAGE plpgsql AS $$
DECLARE
  existing_order game.market_orders%ROWTYPE;
  membership_row game.player_world_memberships%ROWTYPE;
  good_row game.goods_catalog%ROWTYPE;
  wallet_id uuid;
  order_uuid uuid := gen_random_uuid();
  reservation_uuid uuid;
  total_quantity numeric(20,3);
  required_silver numeric(30,0);
  current_tick bigint;
  batch_row record;
  available_quantity numeric(20,3);
  batch_lots bigint;
  remaining_lots bigint;
  reserved_quantity numeric(20,3);
  reservation_result record;
BEGIN
  IF p_player_id IS NULL OR p_world_id IS NULL OR p_good_id IS NULL
     OR p_side NOT IN ('buy', 'sell')
     OR p_limit_price_per_lot IS NULL OR p_limit_price_per_lot <= 0
     OR p_quantity_lots IS NULL OR p_quantity_lots <= 0
     OR p_time_in_force <> 'gtc'
     OR p_idempotency_key IS NULL OR length(trim(p_idempotency_key)) < 8
     OR length(p_idempotency_key) > 128
     OR p_request_fingerprint IS NULL OR length(trim(p_request_fingerprint)) <> 64
     OR p_request_fingerprint !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'invalid market order request'
      USING ERRCODE = '22023';
  END IF;

  -- Resolve a retry before creating any new reservation.
  SELECT * INTO existing_order
    FROM game.market_orders
   WHERE idempotency_key = p_idempotency_key
   FOR UPDATE;
  IF FOUND THEN
    IF existing_order.player_id <> p_player_id
       OR existing_order.world_id <> p_world_id
       OR existing_order.request_fingerprint <> p_request_fingerprint THEN
      RAISE EXCEPTION 'market order idempotency key conflicts with another request'
        USING ERRCODE = '23505';
    END IF;
    RETURN QUERY SELECT existing_order.id, false, existing_order.status;
    RETURN;
  END IF;

  SELECT * INTO membership_row
    FROM game.player_world_memberships
   WHERE player_id = p_player_id
     AND world_id = p_world_id
     AND status = 'active'
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'active player membership in this world is required'
      USING ERRCODE = '42501';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM game.players player
     WHERE player.id = p_player_id AND player.status = 'active'
  ) THEN
    RAISE EXCEPTION 'active player account is required'
      USING ERRCODE = '42501';
  END IF;

  SELECT * INTO good_row
    FROM game.goods_catalog
   WHERE id = p_good_id AND status = 'available';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'good is not available for market trading'
      USING ERRCODE = '22023';
  END IF;

  total_quantity := good_row.market_lot_size * p_quantity_lots;
  IF total_quantity <= 0 OR total_quantity > 99999999999999999.999 THEN
    RAISE EXCEPTION 'market order quantity is outside supported precision'
      USING ERRCODE = '22003';
  END IF;

  IF p_side = 'buy' THEN
    required_silver := p_limit_price_per_lot::numeric * p_quantity_lots::numeric;
    IF required_silver > 9223372036854775807 THEN
      RAISE EXCEPTION 'market order silver reservation exceeds supported range'
        USING ERRCODE = '22003';
    END IF;

    SELECT account.id INTO wallet_id
      FROM game.financial_accounts account
     WHERE account.world_id = p_world_id
       AND account.player_id = p_player_id
       AND account.account_type = 'player_wallet'
       AND account.status = 'active'
     FOR UPDATE;
    IF wallet_id IS NULL THEN
      RAISE EXCEPTION 'active player silver wallet is required'
        USING ERRCODE = '42501';
    END IF;

    SELECT reserved.reservation_id INTO reservation_uuid
      FROM game.reserve_player_silver(
        wallet_id, p_player_id, required_silver::bigint,
        'market_buy', order_uuid::text,
        'market-buy-reserve:' || order_uuid::text,
        p_request_fingerprint, NULL
      ) AS reserved;

    INSERT INTO game.market_orders
      (id, world_id, settlement_id, player_id, good_id, side,
       limit_price_per_lot, market_lot_size_snapshot,
       original_lots, filled_lots, remaining_lots, status,
       time_in_force, financial_reservation_id,
       idempotency_key, request_fingerprint)
    VALUES
      (order_uuid, p_world_id, membership_row.settlement_id, p_player_id, p_good_id, p_side,
       p_limit_price_per_lot, good_row.market_lot_size,
       p_quantity_lots, 0, p_quantity_lots, 'open',
       'gtc', reservation_uuid, p_idempotency_key, p_request_fingerprint);
  ELSE
    current_tick := game.current_world_tick(p_world_id);
    remaining_lots := p_quantity_lots;

    INSERT INTO game.market_orders
      (id, world_id, settlement_id, player_id, good_id, side,
       limit_price_per_lot, market_lot_size_snapshot,
       original_lots, filled_lots, remaining_lots, status,
       time_in_force, financial_reservation_id,
       idempotency_key, request_fingerprint)
    VALUES
      (order_uuid, p_world_id, membership_row.settlement_id, p_player_id, p_good_id, p_side,
       p_limit_price_per_lot, good_row.market_lot_size,
       p_quantity_lots, 0, p_quantity_lots, 'open',
       'gtc', NULL, p_idempotency_key, p_request_fingerprint);

    FOR batch_row IN
      SELECT batch.id, batch.expires_tick, batch.produced_tick, batch.created_at
        FROM game.inventory_batches batch
        JOIN game.storage_locations storage ON storage.id = batch.storage_location_id
        JOIN game.asset_owners owner ON owner.id = storage.asset_owner_id
       WHERE owner.settlement_id = membership_row.settlement_id
         AND storage.status = 'active'
         AND batch.good_id = p_good_id
         AND (batch.expires_tick IS NULL OR batch.expires_tick > current_tick)
       ORDER BY batch.expires_tick ASC NULLS LAST,
                batch.produced_tick ASC NULLS LAST,
                batch.created_at ASC, batch.id ASC
       FOR UPDATE OF batch
    LOOP
      EXIT WHEN remaining_lots = 0;

      available_quantity := game.inventory_batch_balance(batch_row.id)
                          - game.inventory_batch_reserved(batch_row.id);
      IF available_quantity <= 0 THEN
        CONTINUE;
      END IF;

      batch_lots := LEAST(
        remaining_lots,
        floor(available_quantity / good_row.market_lot_size)::bigint
      );
      IF batch_lots <= 0 THEN
        CONTINUE;
      END IF;

      reserved_quantity := batch_lots * good_row.market_lot_size;
      SELECT reserved.reservation_id INTO reservation_uuid
        FROM game.reserve_inventory(
          batch_row.id, reserved_quantity, 'market_sell', order_uuid::text,
          'market-sell:' || order_uuid::text || ':' || batch_row.id::text, NULL
        ) AS reserved;

      INSERT INTO game.market_order_inventory_reservations
        (order_id, inventory_reservation_id, reserved_quantity, remaining_quantity)
      VALUES
        (order_uuid, reservation_uuid, reserved_quantity, reserved_quantity);

      remaining_lots := remaining_lots - batch_lots;
    END LOOP;

    IF remaining_lots <> 0 THEN
      RAISE EXCEPTION 'insufficient unreserved inventory for the complete sell order'
        USING ERRCODE = '23514';
    END IF;
  END IF;

  INSERT INTO game.audit_events
    (world_id, actor_player_id, action, entity_type, entity_id, metadata)
  VALUES
    (p_world_id, p_player_id, 'market.order.placed', 'market_order', order_uuid,
     jsonb_build_object('side', p_side, 'goodId', p_good_id,
                        'limitPricePerLot', p_limit_price_per_lot,
                        'quantityLots', p_quantity_lots,
                        'marketLotSize', good_row.market_lot_size,
                        'timeInForce', 'gtc'));

  INSERT INTO game.outbox_events
    (world_id, aggregate_type, aggregate_id, event_type, payload, deduplication_key)
  VALUES
    (p_world_id, 'market_order', order_uuid, 'market.order.placed',
     jsonb_build_object('playerId', p_player_id, 'settlementId', membership_row.settlement_id,
                        'side', p_side, 'goodId', p_good_id,
                        'limitPricePerLot', p_limit_price_per_lot,
                        'quantityLots', p_quantity_lots),
     'market-order-placed:' || order_uuid::text);

  RETURN QUERY SELECT order_uuid, true, 'open'::text;
END;
$$;

COMMENT ON FUNCTION game.place_market_order IS
  'Creates a GTC limit order only when the full sell quantity or maximum buy silver is reserved. The caller must compute the canonical SHA-256 request fingerprint. All effects are in the caller transaction.';
