CREATE OR REPLACE PROCEDURE delete_snapshots_of_aggregates(_aggregate_ids jsonb, _now timestamp with time zone)
LANGUAGE plpgsql SET search_path FROM CURRENT AS $$
DECLARE
  _ids uuid[] = ARRAY(SELECT id::uuid FROM jsonb_array_elements_text(_aggregate_ids) AS ids (id));
BEGIN
  PERFORM FROM aggregates_that_need_snapshots
    WHERE aggregate_id = ANY (_ids)
    ORDER BY aggregate_id, snapshot_version
      FOR NO KEY UPDATE;

  DELETE FROM snapshot_records
   WHERE aggregate_id = ANY (_ids);

  UPDATE aggregates_that_need_snapshots
     SET snapshot_outdated_at = _now
   WHERE aggregate_id = ANY (_ids)
     AND snapshot_outdated_at IS NULL;
END;
$$;
