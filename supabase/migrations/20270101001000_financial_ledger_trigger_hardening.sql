-- Correct deferred ledger trigger dispatch and prevent postings being appended after posting.

CREATE OR REPLACE FUNCTION game.check_financial_transaction_balance_trigger()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
  target_transaction_id uuid;
BEGIN
  IF TG_TABLE_NAME = 'financial_postings' THEN
    IF TG_OP = 'DELETE' THEN
      target_transaction_id := OLD.transaction_id;
    ELSE
      target_transaction_id := NEW.transaction_id;
    END IF;
  ELSE
    IF TG_OP = 'DELETE' THEN
      target_transaction_id := OLD.id;
    ELSE
      target_transaction_id := NEW.id;
    END IF;
  END IF;

  PERFORM game.assert_financial_transaction_balanced(target_transaction_id);
  RETURN NULL;
END;
$$;

CREATE FUNCTION game.prevent_posted_financial_posting_insert()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
  parent_status text;
BEGIN
  SELECT status INTO parent_status
  FROM game.financial_transactions
  WHERE id = NEW.transaction_id
  FOR KEY SHARE;

  IF parent_status = 'posted' THEN
    RAISE EXCEPTION 'cannot append postings to a posted financial transaction'
      USING ERRCODE = '55000';
  END IF;

  RETURN NEW;
END;
$$;

CREATE TRIGGER financial_postings_reject_insert_after_posting
BEFORE INSERT ON game.financial_postings
FOR EACH ROW
EXECUTE FUNCTION game.prevent_posted_financial_posting_insert();
