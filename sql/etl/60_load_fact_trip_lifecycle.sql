-- Step: fact_trip_lifecycle (spec 10.7), an accumulating snapshot: ONE row per trip, updated
-- as the trip progresses. A milestone that is set is never reset to "not yet" (-2).
CREATE TEMP TABLE _counts (counter TEXT, n BIGINT) ON COMMIT DROP;

-- 1. The row as the source says it is now.
CREATE TEMP TABLE _trip ON COMMIT DROP AS
SELECT t.trip_id,
       to_char(t.service_date, 'YYYYMMDD')::INT AS service_date_key,
       COALESCE(dr.route_key, -1) AS route_key,
       COALESCE(db.bus_key, -1) AS bus_key,
       COALESCE(dd.driver_key, -1) AS driver_key,
       COALESCE(tp.trip_profile_key, -1) AS trip_profile_key,
       COALESCE(to_char(t.scheduled_start_ts   AT TIME ZONE 'Africa/Casablanca', 'HH24MI')::INT, -2) AS scheduled_start_time_key,
       COALESCE(to_char(t.actual_start_ts      AT TIME ZONE 'Africa/Casablanca', 'HH24MI')::INT, -2) AS actual_start_time_key,
       COALESCE(to_char(t.first_stop_ts        AT TIME ZONE 'Africa/Casablanca', 'HH24MI')::INT, -2) AS first_stop_time_key,
       COALESCE(to_char(t.last_stop_ts         AT TIME ZONE 'Africa/Casablanca', 'HH24MI')::INT, -2) AS last_stop_time_key,
       COALESCE(to_char(t.scheduled_arrival_ts AT TIME ZONE 'Africa/Casablanca', 'HH24MI')::INT, -2) AS scheduled_arrival_time_key,
       COALESCE(to_char(t.actual_arrival_ts    AT TIME ZONE 'Africa/Casablanca', 'HH24MI')::INT, -2) AS actual_arrival_time_key,
       ROUND(EXTRACT(EPOCH FROM (t.actual_start_ts - t.scheduled_start_ts)) / 60, 2)      AS start_delay_min,
       ROUND(EXTRACT(EPOCH FROM (t.first_stop_ts - t.actual_start_ts)) / 60, 2)           AS start_to_first_stop_min,
       ROUND(EXTRACT(EPOCH FROM (t.last_stop_ts - t.first_stop_ts)) / 60, 2)              AS first_to_last_stop_min,
       ROUND(EXTRACT(EPOCH FROM (t.actual_arrival_ts - t.last_stop_ts)) / 60, 2)          AS last_stop_to_arrival_min,
       ROUND(EXTRACT(EPOCH FROM (t.actual_arrival_ts - t.actual_start_ts)) / 60, 2)       AS total_duration_min,
       ROUND(EXTRACT(EPOCH FROM (t.actual_arrival_ts - t.scheduled_arrival_ts)) / 60, 2)  AS arrival_delay_min,
       (SELECT count(*) FROM staging.student_route_enrollments en
         WHERE en.route_id = t.route_id AND en.valid_from <= t.service_date
           AND (en.valid_to IS NULL OR en.valid_to >= t.service_date))::INT AS students_expected,
       COALESCE((SELECT sum(f.ridership_count) FROM dwh.fact_stop_event f WHERE f.trip_id = t.trip_id), 0)::INT AS students_served,
       COALESCE((SELECT sum(f.no_show_count) FROM dwh.fact_stop_event f WHERE f.trip_id = t.trip_id), 0)::INT AS students_no_show,
       (t.odometer_end_km - t.odometer_start_km) AS km_driven,
       (t.status IN ('COMPLETED', 'CANCELLED')) AS is_complete
FROM staging.trips t
LEFT JOIN dwh.dim_route dr ON dr.route_id = t.route_id
LEFT JOIN dwh.dim_bus db ON db.bus_id = t.bus_id
          AND t.service_date >= db.effective_date AND t.service_date < db.expiration_date
LEFT JOIN dwh.dim_driver dd ON dd.driver_id = t.driver_id
LEFT JOIN dwh.dim_trip_profile tp ON tp.direction = t.direction AND tp.trip_status = t.status
          AND tp.cancel_reason = COALESCE(t.cancel_reason, 'NONE');
INSERT INTO _counts SELECT 'read', count(*) FROM _trip;

-- 2. Keep every milestone that was already set: only a real time replaces "not yet" (-2).
CREATE TEMP TABLE _final ON COMMIT DROP AS
SELECT n.trip_id, n.service_date_key, n.route_key, n.bus_key, n.driver_key, n.trip_profile_key,
       n.scheduled_start_time_key,
       CASE WHEN n.actual_start_time_key <> -2 THEN n.actual_start_time_key
            ELSE COALESCE(o.actual_start_time_key, -2) END AS actual_start_time_key,
       CASE WHEN n.first_stop_time_key <> -2 THEN n.first_stop_time_key
            ELSE COALESCE(o.first_stop_time_key, -2) END AS first_stop_time_key,
       CASE WHEN n.last_stop_time_key <> -2 THEN n.last_stop_time_key
            ELSE COALESCE(o.last_stop_time_key, -2) END AS last_stop_time_key,
       n.scheduled_arrival_time_key,
       CASE WHEN n.actual_arrival_time_key <> -2 THEN n.actual_arrival_time_key
            ELSE COALESCE(o.actual_arrival_time_key, -2) END AS actual_arrival_time_key,
       n.start_delay_min, n.start_to_first_stop_min, n.first_to_last_stop_min,
       n.last_stop_to_arrival_min, n.total_duration_min, n.arrival_delay_min,
       n.students_expected, n.students_served, n.students_no_show, n.km_driven, n.is_complete
FROM _trip n
LEFT JOIN dwh.fact_trip_lifecycle o ON o.trip_id = n.trip_id;

-- 3. Upsert by trip_id; a row identical to the stored one is not touched at all.
WITH upserted AS (
    INSERT INTO dwh.fact_trip_lifecycle AS f (
        trip_id, service_date_key, route_key, bus_key, driver_key, trip_profile_key,
        scheduled_start_time_key, actual_start_time_key, first_stop_time_key, last_stop_time_key,
        scheduled_arrival_time_key, actual_arrival_time_key, start_delay_min,
        start_to_first_stop_min, first_to_last_stop_min, last_stop_to_arrival_min,
        total_duration_min, arrival_delay_min, students_expected, students_served,
        students_no_show, km_driven, is_complete, load_id)
    SELECT trip_id, service_date_key, route_key, bus_key, driver_key, trip_profile_key,
           scheduled_start_time_key, actual_start_time_key, first_stop_time_key, last_stop_time_key,
           scheduled_arrival_time_key, actual_arrival_time_key, start_delay_min,
           start_to_first_stop_min, first_to_last_stop_min, last_stop_to_arrival_min,
           total_duration_min, arrival_delay_min, students_expected, students_served,
           students_no_show, km_driven, is_complete, current_setting('etl.run_id')::INT
    FROM _final
    ON CONFLICT (trip_id) DO UPDATE SET
        service_date_key = EXCLUDED.service_date_key, route_key = EXCLUDED.route_key,
        bus_key = EXCLUDED.bus_key, driver_key = EXCLUDED.driver_key,
        trip_profile_key = EXCLUDED.trip_profile_key,
        scheduled_start_time_key = EXCLUDED.scheduled_start_time_key,
        actual_start_time_key = EXCLUDED.actual_start_time_key,
        first_stop_time_key = EXCLUDED.first_stop_time_key,
        last_stop_time_key = EXCLUDED.last_stop_time_key,
        scheduled_arrival_time_key = EXCLUDED.scheduled_arrival_time_key,
        actual_arrival_time_key = EXCLUDED.actual_arrival_time_key,
        start_delay_min = EXCLUDED.start_delay_min,
        start_to_first_stop_min = EXCLUDED.start_to_first_stop_min,
        first_to_last_stop_min = EXCLUDED.first_to_last_stop_min,
        last_stop_to_arrival_min = EXCLUDED.last_stop_to_arrival_min,
        total_duration_min = EXCLUDED.total_duration_min,
        arrival_delay_min = EXCLUDED.arrival_delay_min,
        students_expected = EXCLUDED.students_expected, students_served = EXCLUDED.students_served,
        students_no_show = EXCLUDED.students_no_show, km_driven = EXCLUDED.km_driven,
        is_complete = EXCLUDED.is_complete,
        last_updated_at = now(), load_id = EXCLUDED.load_id
    WHERE (f.service_date_key, f.route_key, f.bus_key, f.driver_key, f.trip_profile_key,
           f.scheduled_start_time_key, f.actual_start_time_key, f.first_stop_time_key,
           f.last_stop_time_key, f.scheduled_arrival_time_key, f.actual_arrival_time_key,
           f.start_delay_min, f.start_to_first_stop_min, f.first_to_last_stop_min,
           f.last_stop_to_arrival_min, f.total_duration_min, f.arrival_delay_min,
           f.students_expected, f.students_served, f.students_no_show, f.km_driven, f.is_complete)
          IS DISTINCT FROM
          (EXCLUDED.service_date_key, EXCLUDED.route_key, EXCLUDED.bus_key, EXCLUDED.driver_key,
           EXCLUDED.trip_profile_key, EXCLUDED.scheduled_start_time_key,
           EXCLUDED.actual_start_time_key, EXCLUDED.first_stop_time_key,
           EXCLUDED.last_stop_time_key, EXCLUDED.scheduled_arrival_time_key,
           EXCLUDED.actual_arrival_time_key, EXCLUDED.start_delay_min,
           EXCLUDED.start_to_first_stop_min, EXCLUDED.first_to_last_stop_min,
           EXCLUDED.last_stop_to_arrival_min, EXCLUDED.total_duration_min,
           EXCLUDED.arrival_delay_min, EXCLUDED.students_expected, EXCLUDED.students_served,
           EXCLUDED.students_no_show, EXCLUDED.km_driven, EXCLUDED.is_complete)
    RETURNING (xmax = 0) AS was_inserted
)
INSERT INTO _counts
SELECT CASE WHEN was_inserted THEN 'inserted' ELSE 'updated' END, count(*) FROM upserted GROUP BY 1;

SELECT coalesce(sum(n) FILTER (WHERE counter = 'read'), 0)     AS rows_read,
       coalesce(sum(n) FILTER (WHERE counter = 'inserted'), 0) AS rows_inserted,
       coalesce(sum(n) FILTER (WHERE counter = 'updated'), 0)  AS rows_updated,
       0                                                       AS rows_rejected
FROM _counts;