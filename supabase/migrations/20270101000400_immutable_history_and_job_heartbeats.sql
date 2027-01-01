CREATE OR REPLACE FUNCTION game.prevent_immutable_record_mutation()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  RAISE EXCEPTION 'records in %.% are immutable', TG_TABLE_SCHEMA, TG_TABLE_NAME
    USING ERRCODE = '55000';
END;
$$;

CREATE TRIGGER world_time_configs_immutable
BEFORE UPDATE OR DELETE ON game.world_time_configs
FOR EACH ROW EXECUTE FUNCTION game.prevent_immutable_record_mutation();

CREATE TRIGGER settlement_ownership_history_immutable
BEFORE UPDATE OR DELETE ON game.settlement_ownership_history
FOR EACH ROW EXECUTE FUNCTION game.prevent_immutable_record_mutation();

CREATE TRIGGER audit_events_immutable
BEFORE UPDATE OR DELETE ON game.audit_events
FOR EACH ROW EXECUTE FUNCTION game.prevent_immutable_record_mutation();

CREATE OR REPLACE FUNCTION game.renew_scheduled_job_lease(
  p_job_id uuid,
  p_worker_id text,
  p_lease_seconds integer DEFAULT 60
) RETURNS boolean
LANGUAGE plpgsql
AS $$
DECLARE
  changed integer;
BEGIN
  IF p_lease_seconds < 5 OR p_lease_seconds > 3600 THEN
    RAISE EXCEPTION 'lease duration must be between 5 and 3600 seconds';
  END IF;

  UPDATE game.scheduled_jobs
  SET lease_expires_at = clock_timestamp() + make_interval(secs => p_lease_seconds),
      updated_at = clock_timestamp()
  WHERE id = p_job_id
    AND status = 'leased'
    AND lease_owner = p_worker_id
    AND lease_expires_at > clock_timestamp();

  GET DIAGNOSTICS changed = ROW_COUNT;
  RETURN changed = 1;
END;
$$;

COMMENT ON FUNCTION game.renew_scheduled_job_lease(uuid, text, integer) IS
  'Renews an active worker lease; expired leases cannot be resurrected.';
