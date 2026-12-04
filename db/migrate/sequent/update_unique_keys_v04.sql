CREATE OR REPLACE PROCEDURE update_unique_keys(_stream_records jsonb)
LANGUAGE plpgsql SET search_path FROM CURRENT AS $$
DECLARE
  _aggregate jsonb;
  _aggregate_id aggregates.aggregate_id%TYPE;
  _aggregate_type_id aggregates.aggregate_type_id%TYPE;
  _aggregate_version events.sequence_number%TYPE;
  _unique_keys jsonb;
BEGIN
  FOR _aggregate IN SELECT aggregate FROM jsonb_array_elements(_stream_records) AS aggregate ORDER BY aggregate->>'aggregate_id' LOOP
    _aggregate_id = _aggregate->>'aggregate_id';
    _aggregate_version = _aggregate->>'aggregate_version';
    IF _aggregate_version <> (
      SELECT e.sequence_number AS aggregate_version
        FROM aggregates a LEFT JOIN events e ON (a.aggregate_id, a.events_partition_key) = (e.aggregate_id, e.partition_key)
       WHERE a.aggregate_id = _aggregate_id
       ORDER BY e.sequence_number DESC
       LIMIT 1
         FOR NO KEY UPDATE OF a
    ) THEN
      RAISE EXCEPTION 'update_unique_keys: aggregate version is not equal to latest event sequence number for aggregate %', _aggregate_id;
    END IF;
  END LOOP;

  FOR _aggregate IN SELECT aggregate FROM jsonb_array_elements(_stream_records) AS aggregate ORDER BY aggregate->>'aggregate_id' LOOP
    _aggregate_id = _aggregate->>'aggregate_id';
    _unique_keys = COALESCE(_aggregate->'unique_keys', '{}'::jsonb);

    DELETE FROM aggregate_unique_keys AS target
     WHERE target.aggregate_id = _aggregate_id
       AND NOT (_unique_keys ? target.scope);
  END LOOP;

  FOR _aggregate IN SELECT aggregate FROM jsonb_array_elements(_stream_records) AS aggregate ORDER BY aggregate->>'aggregate_id' LOOP
    _aggregate_id = _aggregate->>'aggregate_id';
    _unique_keys = COALESCE(_aggregate->'unique_keys', '{}'::jsonb);
    CONTINUE WHEN _unique_keys = '{}'::jsonb;
    _aggregate_type_id = (SELECT aggregate_type_id FROM aggregates WHERE aggregate_id = _aggregate_id);

    INSERT INTO aggregate_unique_keys AS target (aggregate_id, aggregate_type_id, scope, key)
    SELECT _aggregate_id, _aggregate_type_id, key, value
      FROM jsonb_each(_unique_keys) AS x
     ORDER BY 1, 2
        ON CONFLICT (aggregate_id, scope) DO UPDATE
       SET key = EXCLUDED.key
     WHERE target.key <> EXCLUDED.key;
  END LOOP;
EXCEPTION
  WHEN unique_violation THEN
    RAISE unique_violation
    USING MESSAGE = 'duplicate unique key value for aggregate ' || (_aggregate->>'aggregate_type') || ' ' || _aggregate_id || ' (' || SQLERRM || ')';
END;
$$;
