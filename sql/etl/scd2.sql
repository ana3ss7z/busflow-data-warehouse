-- Template for the SCD2 dimensions (student, stop, bus), spec 10.3 and 10.4.
-- Rendered by src/etl.py: the curly-brace names are replaced by table and column names.
CREATE TEMP TABLE _counts (counter TEXT, n BIGINT) ON COMMIT DROP;
INSERT INTO _counts SELECT 'read', count(*) FROM {stg};

-- 1. Compare every staged row with the current version of the same natural key.
CREATE TEMP TABLE _chg ON COMMIT DROP AS
WITH src AS (
    SELECT s.*, md5(concat_ws('|', {hash_parts})) AS _hash,
           (s.updated_at AT TIME ZONE 'Africa/Casablanca')::DATE AS _updated_local
    FROM {stg} s
)
SELECT src.*, d.{key} AS _cur_key, d.effective_date AS _cur_effective,
       CASE WHEN d.{key} IS NULL THEN 'NEW'
            WHEN d.scd2_hash = src._hash THEN 'SAME'
            ELSE 'CHANGE' END AS _action,
       -- the date the new version starts (NULL = no valid date, the change is skipped)
       CASE WHEN d.{key} IS NULL THEN DATE '1900-01-01'
            WHEN src.{eff_from} > d.effective_date THEN src.{eff_from}
            WHEN src._updated_local > d.effective_date THEN src._updated_local
       END AS _new_effective
FROM src LEFT JOIN dwh.{dim} d ON d.{nk} = src.{nk} AND d.is_current;

-- 2. Issues: DQ-W03 when the updated_at date had to replace the source's effective date,
--    DQ-E05 when no valid effective date exists and the change was skipped.
INSERT INTO dwh.dq_issue (run_id, rule_id, severity, details)
SELECT current_setting('etl.run_id')::INT, 'DQ-W03', 'WARNING',
       jsonb_build_object('dimension', '{dim}', '{nk}', {nk},
                          'source_effective_from', {eff_from},
                          'used_effective_date', _new_effective)
FROM _chg
WHERE _action = 'CHANGE' AND _new_effective IS NOT NULL AND NOT ({eff_from} > _cur_effective);

INSERT INTO dwh.dq_issue (run_id, rule_id, severity, details)
SELECT current_setting('etl.run_id')::INT, 'DQ-E05', 'ERROR',
       jsonb_build_object('dimension', '{dim}', '{nk}', {nk},
                          'source_effective_from', {eff_from},
                          'current_version_effective', _cur_effective,
                          'updated_local_date', _updated_local)
FROM _chg
WHERE _action = 'CHANGE' AND _new_effective IS NULL;

-- 3. Close the current version of every changed key. This must come BEFORE the insert:
--    the partial unique index would reject a second current version.
WITH closed AS (
    UPDATE dwh.{dim} d
    SET expiration_date = c._new_effective, is_current = FALSE,
        updated_load_id = current_setting('etl.run_id')::INT, updated_at = now()
    FROM _chg c
    WHERE d.{key} = c._cur_key AND c._action = 'CHANGE' AND c._new_effective IS NOT NULL
    RETURNING 1
)
INSERT INTO _counts SELECT 'closed', count(*) FROM closed;

-- 4. Insert the first version of new keys and the new version of changed keys.
WITH inserted AS (
    INSERT INTO dwh.{dim} ({nk}, {insert_cols}, effective_date, expiration_date, is_current,
                           scd2_hash, created_load_id, updated_load_id)
    SELECT {nk}, {select_cols}, _new_effective, DATE '9999-12-31', TRUE, _hash,
           current_setting('etl.run_id')::INT, current_setting('etl.run_id')::INT
    FROM _chg
    WHERE _new_effective IS NOT NULL AND _action IN ('NEW', 'CHANGE')
    RETURNING 1
)
INSERT INTO _counts SELECT 'inserted', count(*) FROM inserted;

INSERT INTO _counts
SELECT 'skipped', count(*) FROM _chg WHERE _action = 'CHANGE' AND _new_effective IS NULL;

-- 5. SCD1 attributes: a correction updates EVERY version of the natural key (spec 10.4).
WITH corrected AS (
    UPDATE dwh.{dim} d
    SET {scd1_set}, updated_load_id = current_setting('etl.run_id')::INT, updated_at = now()
    FROM {stg} s
    WHERE d.{nk} = s.{nk}
      AND ({scd1_dim_tuple}) IS DISTINCT FROM ({scd1_src_tuple})
    RETURNING 1
)
INSERT INTO _counts SELECT 'scd1', count(*) FROM corrected;

SELECT coalesce(sum(n) FILTER (WHERE counter = 'read'), 0)                     AS rows_read,
       coalesce(sum(n) FILTER (WHERE counter = 'inserted'), 0)                 AS rows_inserted,
       coalesce(sum(n) FILTER (WHERE counter IN ('closed', 'scd1')), 0)        AS rows_updated,
       coalesce(sum(n) FILTER (WHERE counter = 'skipped'), 0)                  AS rows_rejected
FROM _counts;