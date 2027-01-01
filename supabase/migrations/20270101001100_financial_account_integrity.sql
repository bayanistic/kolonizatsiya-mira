-- Protect financial account ownership and serialize posting insertion against transaction posting.

CREATE OR REPLACE FUNCTION game.prevent_posted_financial_posting_insert()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
  parent_status text;
BEGIN
  -- FOR UPDATE conflicts with the status update that posts the parent transaction.
  -- This closes the race between a concurrent INSERT and the posting transition.
  SELECT status INTO parent_status
  FROM game.financial_transactions
  WHERE id = NEW.transaction_id
  FOR UPDATE;

  IF parent_status IS NULL THEN
    RAISE EXCEPTION 'financial transaction does not exist'
      USING ERRCODE = '23503';
  END IF;

  IF parent_status = 'posted' THEN
    RAISE EXCEPTION 'cannot append postings to a posted financial transaction'
      USING ERRCODE = '55000';
  END IF;

  RETURN NEW;
END;
$$;

CREATE FUNCTION game.protect_financial_account_identity()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.world_id IS DISTINCT FROM OLD.world_id
     OR NEW.account_type IS DISTINCT FROM OLD.account_type
     OR NEW.player_id IS DISTINCT FROM OLD.player_id
     OR NEW.settlement_id IS DISTINCT FROM OLD.settlement_id
     OR NEW.system_code IS DISTINCT FROM OLD.system_code
     OR NEW.currency_code IS DISTINCT FROM OLD.currency_code
     OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'financial account identity is immutable'
      USING ERRCODE = '55000';
  END IF;

  IF OLD.status = 'closed' AND NEW.status <> 'closed' THEN
    RAISE EXCEPTION 'closed financial accounts cannot be reactivated'
      USING ERRCODE = '55000';
  END IF;

  RETURN NEW;
END;
$$;

CREATE TRIGGER financial_accounts_identity_immutable
BEFORE UPDATE ON game.financial_accounts
FOR EACH ROW
EXECUTE FUNCTION game.protect_financial_account_identity();
