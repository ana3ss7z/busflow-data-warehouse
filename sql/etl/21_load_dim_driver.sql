-- Step: SCD1 dimension dim_driver.
CREATE TEMP TABLE _counts (counter TEXT, n BIGINT) ON COMMIT DROP;
INSERT INTO _counts SELECT 'read', count(*) FROM staging.drivers;

WITH upserted AS (
    INSERT INTO dwh.dim_driver AS d (driver_id, driver_name, hire_date, driver_status,
                                     created_load_id, updated_load_id)
    SELECT s.driver_id, s.full_name, s.hire_date, s.status,
           current_setting('etl.run_id')::INT, current_setting('etl.run_id')::INT
    FROM staging.drivers s
    ON CONFLICT (driver_id) DO UPDATE
        SET driver_name = EXCLUDED.driver_name,
            hire_date = EXCLUDED.hire_date,
            driver_status = EXCLUDED.driver_status,
            updated_load_id = EXCLUDED.updated_load_id,
            updated_at = now()
        WHERE (d.driver_name, d.hire_date, d.driver_status)
              IS DISTINCT FROM (EXCLUDED.driver_name, EXCLUDED.hire_date, EXCLUDED.driver_status)
    RETURNING (xmax = 0) AS was_inserted
)
INSERT INTO _counts
SELECT CASE WHEN was_inserted THEN 'inserted' ELSE 'updated' END, count(*)
FROM upserted GROUP BY 1;

SELECT coalesce(sum(n) FILTER (WHERE counter = 'read'), 0)     AS rows_read,
       coalesce(sum(n) FILTER (WHERE counter = 'inserted'), 0) AS rows_inserted,
       coalesce(sum(n) FILTER (WHERE counter = 'updated'), 0)  AS rows_updated,
       0                                                       AS rows_rejected
FROM _counts;