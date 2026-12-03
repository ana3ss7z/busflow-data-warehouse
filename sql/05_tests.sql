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