-- Re-run upkeep scheduling after the corrected day baseline function is installed.
DO $$
DECLARE settlement_record record;
BEGIN
  FOR settlement_record IN
    SELECT initialization.settlement_id
    FROM game.settlement_initializations initialization
  LOOP
    PERFORM game.schedule_settlement_food_upkeep(settlement_record.settlement_id);
  END LOOP;
END;
$$;
