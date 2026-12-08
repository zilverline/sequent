CREATE OR REPLACE PROCEDURE update_unique_keys(_stream_records jsonb)
LANGUAGE plpgsql SET search_path FROM CURRENT AS $$
DECLARE
  _aggregate jsonb;
  _aggregate_id aggregates.aggregate_id%TYPE;
  _aggregate_type_id aggregates.aggregate_type_id%TYPE;
  _aggregate_version events.sequence_number%TYPE;
  _unique_keys jsonb;
  _conflict record;
BEGIN
  FOR _aggregate IN SELECT aggregate FROM jsonb_array_elements(_stream_records) AS aggregate ORDER BY aggregate->>'aggregate_id' LOOP
    _aggregate_id = _aggregate->>'aggregate_id';
    _aggregate_version = _aggregate->>'aggregate_version';
    CONTINUE WHEN _aggregate_version IS NULL;

    -- Lock the aggregate before the query that reads its events, not in that same query. A query that waits for a
    -- lock still reads the events as they were when it started, so it misses those of the transaction it waited for.
    PERFORM FROM aggregates WHERE aggregate_id = _aggregate_id FOR NO KEY UPDATE;
    IF _aggregate_version <> COALESCE((
      SELECT e.sequence_number
        FROM aggregates a JOIN events e ON (a.aggregate_id, a.events_partition_key) = (e.aggregate_id, e.partition_key)
       WHERE a.aggregate_id = _aggregate_id
       ORDER BY e.sequence_number DESC
       LIMIT 1
    ), 0) THEN
      RAISE EXCEPTION USING
        ERRCODE = 'SQ001',
        MESSAGE = 'update_unique_keys: aggregate version is not equal to latest event sequence number for aggregate ' || _aggregate_id;
    END IF;
  END LOOP;

  FOR _aggregate IN SELECT aggregate FROM jsonb_array_elements(_stream_records) AS aggregate ORDER BY aggregate->>'aggregate_id' LOOP
    _aggregate_id = _aggregate->>'aggregate_id';
    _unique_keys = COALESCE(_aggregate->'unique_keys', '{}'::jsonb);

    DELETE FROM aggregate_unique_keys AS target
     WHERE target.aggregate_id = _aggregate_id
       AND (_unique_keys->target.scope) IS DISTINCT FROM target.key;
  END LOOP;

  -- No EXCEPTION block to report a conflict: it would start a subtransaction on every call. A key held by another
  -- aggregate is skipped here and reported by the query after the loop.
  FOR _aggregate IN SELECT aggregate FROM jsonb_array_elements(_stream_records) AS aggregate ORDER BY aggregate->>'aggregate_id' LOOP
    _aggregate_id = _aggregate->>'aggregate_id';
    _unique_keys = COALESCE(_aggregate->'unique_keys', '{}'::jsonb);
    CONTINUE WHEN _unique_keys = '{}'::jsonb;
    _aggregate_type_id = (SELECT aggregate_type_id FROM aggregates WHERE aggregate_id = _aggregate_id);
    IF _aggregate_type_id IS NULL THEN
      RAISE EXCEPTION USING
        ERRCODE = 'foreign_key_violation',
        MESSAGE = 'update_unique_keys: aggregate ' || _aggregate_id || ' does not exist',
        TABLE = 'aggregate_unique_keys';
    END IF;

    INSERT INTO aggregate_unique_keys (aggregate_id, aggregate_type_id, scope, key)
    SELECT _aggregate_id, _aggregate_type_id, key, value
      FROM jsonb_each(_unique_keys) AS x
     ORDER BY 1, 2
        ON CONFLICT DO NOTHING;
  END LOOP;

  SELECT n.aggregate->>'aggregate_type' AS aggregate_type,
         (n.aggregate->>'aggregate_id')::uuid AS aggregate_id,
         k.key AS scope,
         k.value AS key,
         t.aggregate_id AS existing_aggregate_id
    INTO _conflict
    FROM jsonb_array_elements(_stream_records) AS n (aggregate)
   CROSS JOIN jsonb_each(COALESCE(n.aggregate->'unique_keys', '{}'::jsonb)) AS k
    -- LIMIT 1 keeps the planner from joining the generic plan with a scan of the whole table.
    LEFT JOIN LATERAL (
      SELECT u.aggregate_id FROM aggregate_unique_keys u WHERE (u.scope, u.key) = (k.key, k.value) LIMIT 1
    ) AS t ON TRUE
   WHERE t.aggregate_id IS DISTINCT FROM (n.aggregate->>'aggregate_id')::uuid
   ORDER BY 2, 3
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = 'unique_violation',
      MESSAGE = 'duplicate unique key value for aggregate ' || _conflict.aggregate_type || ' ' || _conflict.aggregate_id,
      DETAIL = jsonb_build_object(
        'aggregate_type', _conflict.aggregate_type,
        'aggregate_id', _conflict.aggregate_id,
        'scope', _conflict.scope,
        'key', _conflict.key,
        'existing_aggregate_id', _conflict.existing_aggregate_id
      )::text,
      TABLE = 'aggregate_unique_keys';
  END IF;
END;
$$;
