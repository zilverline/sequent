CREATE OR REPLACE PROCEDURE register_snapshot_versions(_snapshot_version_by_type jsonb)
LANGUAGE plpgsql SET search_path FROM CURRENT AS $$
BEGIN
  WITH existing_versions AS (
    SELECT s.aggregate_id,
           any_value(s.aggregate_type_id) AS aggregate_type_id,
           MAX(snapshot_sequence_number_high_water_mark) AS snapshot_sequence_number_high_water_mark,
           MAX(snapshot_outdated_at) AS snapshot_outdated_at,
           array_agg(snapshot_version) AS existing_snapshot_versions
      FROM aggregates_that_need_snapshots s
     GROUP BY 1
  )
  INSERT INTO aggregates_that_need_snapshots (
                aggregate_id,
                aggregate_type_id,
                snapshot_sequence_number_high_water_mark,
                snapshot_outdated_at,
                snapshot_version
              )
  SELECT s.aggregate_id,
         s.aggregate_type_id,
         s.snapshot_sequence_number_high_water_mark,
         COALESCE(s.snapshot_outdated_at, NOW()),
         (_snapshot_version_by_type->(t.type))::integer
    FROM existing_versions s
    JOIN aggregate_types t ON s.aggregate_type_id = t.id
   WHERE (_snapshot_version_by_type->(t.type))::integer <> ALL (s.existing_snapshot_versions)
      ON CONFLICT (aggregate_id, snapshot_version) DO NOTHING;
END;
$$;
