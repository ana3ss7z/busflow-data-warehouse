-- Data-quality tests (spec section 11). Every test is a query that returns ZERO rows when it
-- passes. A line starting with "-- @test <ID> <SEVERITY>" begins a test; src/dq.py runs them.

-- @test DQ-E01 ERROR  exactly one current version per natural key in the SCD2 dimensions
SELECT 'dim_student' AS dimension, student_id AS natural_key,
       count(*) FILTER (WHERE is_current) AS current_versions
FROM dwh.dim_student GROUP BY student_id HAVING count(*) FILTER (WHERE is_current) <> 1
UNION ALL
SELECT 'dim_stop', stop_id, count(*) FILTER (WHERE is_current)
FROM dwh.dim_stop GROUP BY stop_id HAVING count(*) FILTER (WHERE is_current) <> 1
UNION ALL
SELECT 'dim_bus', bus_id, count(*) FILTER (WHERE is_current)
FROM dwh.dim_bus GROUP BY bus_id HAVING count(*) FILTER (WHERE is_current) <> 1;

-- @test DQ-E02 ERROR  validity intervals are contiguous, start on 1900-01-01, end on 9999-12-31
WITH v AS (
    SELECT 'dim_student' AS dimension, student_id AS natural_key, effective_date, expiration_date,
           LAG(expiration_date) OVER w AS previous_expiration,
           LEAD(effective_date) OVER w AS next_effective
    FROM dwh.dim_student WINDOW w AS (PARTITION BY student_id ORDER BY effective_date)
    UNION ALL
    SELECT 'dim_stop', stop_id, effective_date, expiration_date,
           LAG(expiration_date) OVER w, LEAD(effective_date) OVER w
    FROM dwh.dim_stop WINDOW w AS (PARTITION BY stop_id ORDER BY effective_date)
    UNION ALL
    SELECT 'dim_bus', bus_id, effective_date, expiration_date,
           LAG(expiration_date) OVER w, LEAD(effective_date) OVER w
    FROM dwh.dim_bus WINDOW w AS (PARTITION BY bus_id ORDER BY effective_date)
)
SELECT * FROM v
WHERE (previous_expiration IS NULL AND effective_date <> DATE '1900-01-01')   -- first version
   OR (previous_expiration IS NOT NULL AND previous_expiration <> effective_date)  -- gap or overlap
   OR (next_effective IS NULL AND expiration_date <> DATE '9999-12-31');      -- last version

-- @test DQ-E11 ERROR  special members exist in every dimension
SELECT 'dim_route' AS dimension, -1 AS missing_key
WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_route WHERE route_key = -1)
UNION ALL SELECT 'dim_driver', -1
WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_driver WHERE driver_key = -1)
UNION ALL SELECT 'dim_student', -1
WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_student WHERE student_key = -1)
UNION ALL SELECT 'dim_stop', -1
WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_stop WHERE stop_key = -1)
UNION ALL SELECT 'dim_bus', -1
WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_bus WHERE bus_key = -1)
UNION ALL SELECT 'dim_event_type', -1
WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_event_type WHERE event_type_key = -1)
UNION ALL SELECT 'dim_trip_profile', -1
WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_trip_profile WHERE trip_profile_key = -1)
UNION ALL SELECT 'dim_date', -1
WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_date WHERE date_key = -1)
UNION ALL SELECT 'dim_date', -2
WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_date WHERE date_key = -2)
UNION ALL SELECT 'dim_time_of_day', -1
WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_time_of_day WHERE time_key = -1)
UNION ALL SELECT 'dim_time_of_day', -2
WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_time_of_day WHERE time_key = -2);



-- @test DQ-E03 ERROR  grain uniqueness in every fact table
SELECT 'fact_stop_event' AS fact_table, trip_id || ':' || student_key AS grain, count(*) AS rows_found
FROM dwh.fact_stop_event GROUP BY trip_id, student_key HAVING count(*) > 1
UNION ALL
SELECT 'fact_trip_lifecycle', trip_id::TEXT, count(*)
FROM dwh.fact_trip_lifecycle GROUP BY trip_id HAVING count(*) > 1
UNION ALL
SELECT 'fact_bus_daily', service_date_key || ':' || bus_key, count(*)
FROM dwh.fact_bus_daily GROUP BY service_date_key, bus_key HAVING count(*) > 1;

-- @test DQ-E04 ERROR  no fact row references a missing dimension key
SELECT 'fact_stop_event' AS fact_table, f.stop_event_key AS fact_key, 'student_key' AS missing
FROM dwh.fact_stop_event f WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_student d WHERE d.student_key = f.student_key)
UNION ALL SELECT 'fact_stop_event', f.stop_event_key, 'stop_key'
FROM dwh.fact_stop_event f WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_stop d WHERE d.stop_key = f.stop_key)
UNION ALL SELECT 'fact_stop_event', f.stop_event_key, 'route_key'
FROM dwh.fact_stop_event f WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_route d WHERE d.route_key = f.route_key)
UNION ALL SELECT 'fact_stop_event', f.stop_event_key, 'bus_key'
FROM dwh.fact_stop_event f WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_bus d WHERE d.bus_key = f.bus_key)
UNION ALL SELECT 'fact_stop_event', f.stop_event_key, 'driver_key'
FROM dwh.fact_stop_event f WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_driver d WHERE d.driver_key = f.driver_key)
UNION ALL SELECT 'fact_stop_event', f.stop_event_key, 'service_date_key'
FROM dwh.fact_stop_event f WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_date d WHERE d.date_key = f.service_date_key)
UNION ALL SELECT 'fact_stop_event', f.stop_event_key, 'event_type_key'
FROM dwh.fact_stop_event f WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_event_type d WHERE d.event_type_key = f.event_type_key)
UNION ALL SELECT 'fact_stop_event', f.stop_event_key, 'scheduled_time_key'
FROM dwh.fact_stop_event f WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_time_of_day d WHERE d.time_key = f.scheduled_time_key)
UNION ALL SELECT 'fact_stop_event', f.stop_event_key, 'actual_time_key'
FROM dwh.fact_stop_event f WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_time_of_day d WHERE d.time_key = f.actual_time_key)
UNION ALL SELECT 'fact_trip_lifecycle', f.trip_lifecycle_key, 'route_key'
FROM dwh.fact_trip_lifecycle f WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_route d WHERE d.route_key = f.route_key)
UNION ALL SELECT 'fact_trip_lifecycle', f.trip_lifecycle_key, 'bus_key'
FROM dwh.fact_trip_lifecycle f WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_bus d WHERE d.bus_key = f.bus_key)
UNION ALL SELECT 'fact_trip_lifecycle', f.trip_lifecycle_key, 'driver_key'
FROM dwh.fact_trip_lifecycle f WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_driver d WHERE d.driver_key = f.driver_key)
UNION ALL SELECT 'fact_trip_lifecycle', f.trip_lifecycle_key, 'trip_profile_key'
FROM dwh.fact_trip_lifecycle f WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_trip_profile d WHERE d.trip_profile_key = f.trip_profile_key)
UNION ALL SELECT 'fact_bus_daily', f.service_date_key, 'bus_key'
FROM dwh.fact_bus_daily f WHERE NOT EXISTS (SELECT 1 FROM dwh.dim_bus d WHERE d.bus_key = f.bus_key);

-- @test DQ-E06 ERROR  reconciliation per service date: distinct (trip, student) pairs of the
-- deduplicated source events = fact_stop_event rows + rejected pairs that have no fact row
-- (source as visible at the last run's as-of time)
WITH asof AS (SELECT as_of_ts FROM ctl.etl_run ORDER BY run_id DESC LIMIT 1),
src AS (
    SELECT DISTINCT e.trip_id, e.student_id,
           COALESCE(t.service_date, (e.scheduled_ts AT TIME ZONE 'Africa/Casablanca')::DATE) AS service_date
    FROM oltp.stop_events e
    LEFT JOIN oltp.trips t ON t.trip_id = e.trip_id
    CROSS JOIN asof
    WHERE e.received_at <= asof.as_of_ts
      AND (t.trip_id IS NULL OR t.updated_at <= asof.as_of_ts)
      AND COALESCE(t.service_date, (e.scheduled_ts AT TIME ZONE 'Africa/Casablanca')::DATE)
          <= (asof.as_of_ts AT TIME ZONE 'Africa/Casablanca')::DATE
),
src_n AS (SELECT service_date, count(*) AS pairs FROM src GROUP BY service_date),
fact_n AS (SELECT to_date(service_date_key::TEXT, 'YYYYMMDD') AS service_date, count(*) AS fact_rows
           FROM dwh.fact_stop_event GROUP BY 1),
rej_n AS (SELECT (r.payload ->> 'service_date')::DATE AS service_date,
                 count(DISTINCT (r.payload ->> 'trip_id') || ':' || (r.payload ->> 'student_id')) AS rejected_pairs
          FROM dwh.reject_record r
          WHERE r.target_table = 'fact_stop_event'
            -- only pairs with no fact row: a pair with one valid and one rejected event is loaded
            AND NOT EXISTS (SELECT 1 FROM dwh.fact_stop_event f
                            JOIN dwh.dim_student s ON s.student_key = f.student_key
                            WHERE f.trip_id = (r.payload ->> 'trip_id')::BIGINT
                              AND s.student_id = (r.payload ->> 'student_id')::INT)
          GROUP BY 1)
SELECT COALESCE(s.service_date, f.service_date, r.service_date) AS service_date,
       COALESCE(s.pairs, 0) AS source_pairs, COALESCE(f.fact_rows, 0) AS fact_rows,
       COALESCE(r.rejected_pairs, 0) AS rejected_pairs
FROM src_n s
FULL JOIN fact_n f ON f.service_date = s.service_date
FULL JOIN rej_n r ON r.service_date = COALESCE(s.service_date, f.service_date)
WHERE COALESCE(s.pairs, 0) <> COALESCE(f.fact_rows, 0) + COALESCE(r.rejected_pairs, 0);

-- @test DQ-E07 ERROR  SUM(ridership_count) = number of deduplicated PICKUP and DROPOFF events in the source
WITH asof AS (SELECT as_of_ts FROM ctl.etl_run ORDER BY run_id DESC LIMIT 1),
served AS (
    SELECT DISTINCT e.trip_id, e.student_id
    FROM oltp.stop_events e
    JOIN oltp.trips t ON t.trip_id = e.trip_id
    JOIN oltp.students s ON s.student_id = e.student_id
    JOIN oltp.stops p ON p.stop_id = e.stop_id
    CROSS JOIN asof
    WHERE e.event_type <> 'NO_SHOW' AND e.received_at <= asof.as_of_ts AND t.updated_at <= asof.as_of_ts
      AND t.service_date <= (asof.as_of_ts AT TIME ZONE 'Africa/Casablanca')::DATE
)
SELECT (SELECT count(*) FROM served) AS source_served,
       (SELECT COALESCE(sum(ridership_count), 0) FROM dwh.fact_stop_event) AS fact_ridership
WHERE (SELECT count(*) FROM served) <> (SELECT COALESCE(sum(ridership_count), 0) FROM dwh.fact_stop_event);

-- @test DQ-E08 ERROR  trip chronology: actual start <= first stop <= last stop <= actual arrival (ignoring -2)
SELECT trip_id, actual_start_time_key, first_stop_time_key, last_stop_time_key, actual_arrival_time_key
FROM dwh.fact_trip_lifecycle
WHERE (actual_start_time_key <> -2 AND first_stop_time_key <> -2 AND actual_start_time_key > first_stop_time_key)
   OR (first_stop_time_key <> -2 AND last_stop_time_key <> -2 AND first_stop_time_key > last_stop_time_key)
   OR (last_stop_time_key <> -2 AND actual_arrival_time_key <> -2 AND last_stop_time_key > actual_arrival_time_key)
   OR (actual_start_time_key <> -2 AND actual_arrival_time_key <> -2 AND actual_start_time_key > actual_arrival_time_key);

-- @test DQ-E09 ERROR  fact_bus_daily trip counts = fact_trip_lifecycle counts per bus and date
SELECT b.service_date_key, b.bus_key, b.trips_completed, COALESCE(l.completed, 0) AS lifecycle_completed,
       b.trips_cancelled, COALESCE(l.cancelled, 0) AS lifecycle_cancelled
FROM dwh.fact_bus_daily b
LEFT JOIN (
    SELECT f.service_date_key, f.bus_key,
           count(*) FILTER (WHERE p.trip_status = 'COMPLETED') AS completed,
           count(*) FILTER (WHERE p.trip_status = 'CANCELLED') AS cancelled
    FROM dwh.fact_trip_lifecycle f
    JOIN dwh.dim_trip_profile p ON p.trip_profile_key = f.trip_profile_key
    GROUP BY f.service_date_key, f.bus_key) l
  ON l.service_date_key = b.service_date_key AND l.bus_key = b.bus_key
WHERE b.trips_completed <> COALESCE(l.completed, 0) OR b.trips_cancelled <> COALESCE(l.cancelled, 0);

-- @test DQ-E10 ERROR  capacity sanity: students_transported <= seat_trips_offered
SELECT service_date_key, bus_key, students_transported, seat_trips_offered
FROM dwh.fact_bus_daily WHERE students_transported > seat_trips_offered;

-- @test DQ-E13 ERROR  cancelled trips have no stop-event rows and a cancel reason other than NONE
SELECT l.trip_id, 'has stop events' AS problem
FROM dwh.fact_trip_lifecycle l
JOIN dwh.dim_trip_profile p ON p.trip_profile_key = l.trip_profile_key
WHERE p.trip_status = 'CANCELLED' AND EXISTS (SELECT 1 FROM dwh.fact_stop_event f WHERE f.trip_id = l.trip_id)
UNION ALL
SELECT l.trip_id, 'cancel reason is NONE'
FROM dwh.fact_trip_lifecycle l
JOIN dwh.dim_trip_profile p ON p.trip_profile_key = l.trip_profile_key
WHERE p.trip_status = 'CANCELLED' AND p.cancel_reason = 'NONE';

-- @test DQ-W01 WARNING  stop events on non-school days
SELECT f.service_date_key, count(*) AS events
FROM dwh.fact_stop_event f
JOIN dwh.dim_date d ON d.date_key = f.service_date_key
WHERE NOT d.is_school_day GROUP BY f.service_date_key;

-- @test DQ-W04 WARNING  stop delay outside the plausible range of -30 to +120 minutes
SELECT service_date_key, count(*) AS events
FROM dwh.fact_stop_event
WHERE delay_minutes < -30 OR delay_minutes > 120 GROUP BY service_date_key;