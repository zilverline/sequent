CREATE OR REPLACE PROCEDURE mark_aggregate_for_snapshotting(
  _aggregate_id uuid,
  _snapshot_version integer,
  _snapshot_outdated_at timestamp with time zone
)
LANGUAGE plpgsql SET search_path FROM CURRENT AS $$
BEGIN
  INSERT INTO aggregates_that_need_snapshots AS row (aggregate_id, aggregate_type_id, snapshot_version, snapshot_outdated_at)
  VALUES (
    _aggregate_id,
    (SELECT aggregate_type_id FROM aggregates WHERE aggregate_id = _aggregate_id),
    _snapshot_version,
    _snapshot_outdated_at
  )
      ON CONFLICT (aggregate_id, snapshot_version) DO UPDATE
     SET snapshot_outdated_at = LEAST(row.snapshot_outdated_at, EXCLUDED.snapshot_outdated_at),
         snapshot_scheduled_at = NULL;
END;
$$;
