-- Step: fact_stop_event (spec 10.6). Grain: one student on one trip.
-- Reject orphans, remove duplicates, look up the dimension versions valid on the service date,
-- then delete and re-insert the whole reload window in this one transaction.
CREATE TEMP TABLE _counts (counter TEXT, n BIGINT) ON COMMIT DROP;
CREATE TEMP TABLE _w ON COMMIT DROP AS
SELECT run_id, window_start, window_end,
       to_char(window_start, 'YYYYMMDD')::INT AS start_key,
       to_char(window_end, 'YYYYMMDD')::INT AS end_key
FROM ctl.etl_run WHERE run_id = current_setting('etl.run_id')::INT;

-- 1. Classify every staged event: valid, or rejected because its trip, student or stop is unknown.
CREATE TEMP TABLE _ev ON COMMIT DROP AS
SELECT e.*, t.service_date, t.direction, t.route_id, t.bus_id, t.driver_id,
       (e.scheduled_ts AT TIME ZONE 'Africa/Casablanca')::DATE AS scheduled_local_date,
       CASE WHEN t.trip_id IS NULL THEN 'ORPHAN_TRIP'
            WHEN s.student_id IS NULL THEN 'ORPHAN_STUDENT'
            WHEN p.stop_id IS NULL THEN 'ORPHAN_STOP' END AS reject_reason
FROM staging.stop_events e
LEFT JOIN staging.trips t ON t.trip_id = e.trip_id
LEFT JOIN staging.students s ON s.student_id = e.student_id
LEFT JOIN staging.stops p ON p.stop_id = e.stop_id;
INSERT INTO _counts SELECT 'read', count(*) FROM _ev;

-- 2. Rejects of the window are rebuilt, so a re-run never accumulates duplicates.
DELETE FROM dwh.reject_record
WHERE target_table = 'fact_stop_event'
  AND (payload ->> 'service_date')::DATE BETWEEN (SELECT window_start FROM _w) AND (SELECT window_end FROM _w);

WITH rejected AS (
    INSERT INTO dwh.reject_record (run_id, target_table, source_key, reason_code, payload)
    SELECT DISTINCT ON (trip_id, student_id, stop_id, event_type, scheduled_ts)
           (SELECT run_id FROM _w), 'fact_stop_event',
           trip_id || ':' || student_id || ':' || stop_id || ':' || event_type, reject_reason,
           jsonb_build_object('trip_id', trip_id, 'student_id', student_id, 'stop_id', stop_id,
                              'event_type', event_type, 'scheduled_ts', scheduled_ts,
                              'actual_ts', actual_ts, 'received_at', received_at,
                              'service_date', COALESCE(service_date, scheduled_local_date))
    FROM _ev
    WHERE reject_reason IS NOT NULL
    ORDER BY trip_id, student_id, stop_id, event_type, scheduled_ts, received_at, event_id
    RETURNING 1
)
INSERT INTO _counts SELECT 'rejected', count(*) FROM rejected;

-- 3. Deduplicate per (trip, student): a service event wins over a NO_SHOW, then the earliest
--    arrival wins (a retry always arrives later than the original).
CREATE TEMP TABLE _ranked ON COMMIT DROP AS
SELECT *,
       ROW_NUMBER() OVER (PARTITION BY trip_id, student_id
                          ORDER BY (event_type = 'NO_SHOW'), received_at, event_id) AS rn,
       count(*) FILTER (WHERE event_type = 'NO_SHOW') OVER (PARTITION BY trip_id, student_id) AS n_no_show,
       count(*) FILTER (WHERE event_type <> 'NO_SHOW') OVER (PARTITION BY trip_id, student_id) AS n_service
FROM _ev
WHERE reject_reason IS NULL;

-- DQ-W02: a student with both a service event and a NO_SHOW on the same trip.
DELETE FROM dwh.dq_issue
WHERE rule_id = 'DQ-W02'
  AND (details ->> 'service_date')::DATE BETWEEN (SELECT window_start FROM _w) AND (SELECT window_end FROM _w);
INSERT INTO dwh.dq_issue (run_id, rule_id, severity, details)
SELECT (SELECT run_id FROM _w), 'DQ-W02', 'WARNING',
       jsonb_build_object('trip_id', trip_id, 'student_id', student_id, 'service_date', service_date,
                          'kept_event_type', event_type, 'no_show_events', n_no_show)
FROM _ranked WHERE rn = 1 AND n_no_show > 0 AND n_service > 0;

-- 4. Build the fact rows. SCD2 dimensions are joined on the SERVICE date, with the half-open
--    interval effective_date <= date < expiration_date.
CREATE TEMP TABLE _fact ON COMMIT DROP AS
SELECT x.*,
       CASE WHEN x.delay_minutes > current_setting('etl.late_threshold_min')::NUMERIC THEN 1 ELSE 0 END AS late_count
FROM (
    SELECT r.trip_id,
           to_char(r.service_date, 'YYYYMMDD')::INT AS service_date_key,
           to_char(r.scheduled_ts AT TIME ZONE 'Africa/Casablanca', 'HH24MI')::INT AS scheduled_time_key,
           CASE WHEN r.event_type = 'NO_SHOW' THEN -2
                ELSE to_char(r.actual_ts AT TIME ZONE 'Africa/Casablanca', 'HH24MI')::INT END AS actual_time_key,
           COALESCE(ds.student_key, -1) AS student_key,
           COALESCE(dp.stop_key, -1)    AS stop_key,
           COALESCE(dr.route_key, -1)   AS route_key,
           COALESCE(db.bus_key, -1)     AS bus_key,
           COALESCE(dd.driver_key, -1)  AS driver_key,
           COALESCE(et.event_type_key, -1) AS event_type_key,
           CASE WHEN r.event_type = 'NO_SHOW' THEN NULL
                ELSE ROUND(EXTRACT(EPOCH FROM (r.actual_ts - r.scheduled_ts)) / 60, 2) END AS delay_minutes,
           (r.event_type <> 'NO_SHOW')::INT AS ridership_count,
           (r.event_type = 'NO_SHOW')::INT  AS no_show_count
    FROM _ranked r
    LEFT JOIN dwh.dim_student ds ON ds.student_id = r.student_id
          AND r.service_date >= ds.effective_date AND r.service_date < ds.expiration_date
    LEFT JOIN dwh.dim_stop dp ON dp.stop_id = r.stop_id
          AND r.service_date >= dp.effective_date AND r.service_date < dp.expiration_date
    LEFT JOIN dwh.dim_bus db ON db.bus_id = r.bus_id
          AND r.service_date >= db.effective_date AND r.service_date < db.expiration_date
    LEFT JOIN dwh.dim_route dr ON dr.route_id = r.route_id
    LEFT JOIN dwh.dim_driver dd ON dd.driver_id = r.driver_id
    LEFT JOIN dwh.dim_event_type et ON et.event_type_code = r.event_type AND et.direction = r.direction
    WHERE r.rn = 1
) x;

-- 5. Delete and re-insert the window.
WITH replaced AS (
    DELETE FROM dwh.fact_stop_event
    WHERE service_date_key BETWEEN (SELECT start_key FROM _w) AND (SELECT end_key FROM _w)
    RETURNING 1
)
INSERT INTO _counts SELECT 'replaced', count(*) FROM replaced;

WITH inserted AS (
    INSERT INTO dwh.fact_stop_event (trip_id, service_date_key, scheduled_time_key, actual_time_key,
        student_key, stop_key, route_key, bus_key, driver_key, event_type_key, delay_minutes,
        ridership_count, no_show_count, late_count, load_id)
    SELECT trip_id, service_date_key, scheduled_time_key, actual_time_key, student_key, stop_key,
           route_key, bus_key, driver_key, event_type_key, delay_minutes, ridership_count,
           no_show_count, late_count, (SELECT run_id FROM _w)
    FROM _fact
    RETURNING 1
)
INSERT INTO _counts SELECT 'inserted', count(*) FROM inserted;

SELECT coalesce(sum(n) FILTER (WHERE counter = 'read'), 0)     AS rows_read,
       coalesce(sum(n) FILTER (WHERE counter = 'inserted'), 0) AS rows_inserted,
       coalesce(sum(n) FILTER (WHERE counter = 'replaced'), 0) AS rows_updated,
       coalesce(sum(n) FILTER (WHERE counter = 'rejected'), 0) AS rows_rejected
FROM _counts;