-- Step: fact_bus_daily (spec 10.7), a periodic snapshot: one row per bus per CLOSED school day,
-- including days on which the bus made no trip. A day is closed once the as-of date is past it.
CREATE TEMP TABLE _counts (counter TEXT, n BIGINT) ON COMMIT DROP;
CREATE TEMP TABLE _w ON COMMIT DROP AS
SELECT run_id, window_start, window_end - 1 AS last_closed_day,
       to_char(window_start, 'YYYYMMDD')::INT AS start_key,
       to_char(window_end - 1, 'YYYYMMDD')::INT AS end_key
FROM ctl.etl_run WHERE run_id = current_setting('etl.run_id')::INT;

CREATE TEMP TABLE _days ON COMMIT DROP AS
SELECT d.date_key, d.full_date
FROM dwh.dim_date d, _w
WHERE d.date_key > 0 AND d.is_school_day AND d.full_date BETWEEN _w.window_start AND _w.last_closed_day;
INSERT INTO _counts SELECT 'read', count(*) FROM _days;

WITH replaced AS (
    DELETE FROM dwh.fact_bus_daily
    WHERE service_date_key BETWEEN (SELECT start_key FROM _w) AND (SELECT end_key FROM _w)
    RETURNING 1
)
INSERT INTO _counts SELECT 'replaced', count(*) FROM replaced;

-- Trips and riders are aggregated SEPARATELY (they have different grains) and joined by bus and day.
WITH inserted AS (
    INSERT INTO dwh.fact_bus_daily (service_date_key, bus_key, trips_scheduled, trips_completed,
        trips_cancelled, km_driven, students_transported, seat_capacity, seat_trips_offered, load_id)
    SELECT dy.date_key, b.bus_key,
           COALESCE(l.scheduled, 0), COALESCE(l.completed, 0), COALESCE(l.cancelled, 0),
           COALESCE(l.km, 0), COALESCE(e.riders, 0), b.seat_capacity,
           b.seat_capacity * COALESCE(l.completed, 0), (SELECT run_id FROM _w)
    FROM _days dy
    JOIN dwh.dim_bus b ON b.bus_key > 0 AND b.bus_status <> 'RETIRED'
         AND dy.full_date >= b.effective_date AND dy.full_date < b.expiration_date
    LEFT JOIN (
        SELECT f.service_date_key, f.bus_key, count(*) AS scheduled,
               count(*) FILTER (WHERE p.trip_status = 'COMPLETED') AS completed,
               count(*) FILTER (WHERE p.trip_status = 'CANCELLED') AS cancelled,
               COALESCE(sum(f.km_driven), 0) AS km
        FROM dwh.fact_trip_lifecycle f
        JOIN dwh.dim_trip_profile p ON p.trip_profile_key = f.trip_profile_key
        GROUP BY f.service_date_key, f.bus_key) l
      ON l.service_date_key = dy.date_key AND l.bus_key = b.bus_key
    LEFT JOIN (
        SELECT service_date_key, bus_key, sum(ridership_count) AS riders
        FROM dwh.fact_stop_event GROUP BY service_date_key, bus_key) e
      ON e.service_date_key = dy.date_key AND e.bus_key = b.bus_key
    RETURNING 1
)
INSERT INTO _counts SELECT 'inserted', count(*) FROM inserted;

SELECT coalesce(sum(n) FILTER (WHERE counter = 'read'), 0)     AS rows_read,
       coalesce(sum(n) FILTER (WHERE counter = 'inserted'), 0) AS rows_inserted,
       coalesce(sum(n) FILTER (WHERE counter = 'replaced'), 0) AS rows_updated,
       0                                                       AS rows_rejected
FROM _counts;