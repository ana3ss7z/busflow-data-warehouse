-- Step: SCD1 dimension dim_route. New routes are inserted, changed attributes overwritten.
CREATE TEMP TABLE _counts (counter TEXT, n BIGINT) ON COMMIT DROP;
INSERT INTO _counts SELECT 'read', count(*) FROM staging.routes;

WITH upserted AS (
    INSERT INTO dwh.dim_route AS d (route_id, route_name, planned_distance_km, is_active,
                                    created_load_id, updated_load_id)
    SELECT s.route_id, s.route_name, s.planned_distance_km, s.is_active,
           current_setting('etl.run_id')::INT, current_setting('etl.run_id')::INT
    FROM staging.routes s
    ON CONFLICT (route_id) DO UPDATE
        SET route_name = EXCLUDED.route_name,
            planned_distance_km = EXCLUDED.planned_distance_km,
            is_active = EXCLUDED.is_active,
            updated_load_id = EXCLUDED.updated_load_id,
            updated_at = now()
        WHERE (d.route_name, d.planned_distance_km, d.is_active)
              IS DISTINCT FROM (EXCLUDED.route_name, EXCLUDED.planned_distance_km, EXCLUDED.is_active)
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