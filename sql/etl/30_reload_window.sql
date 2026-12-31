-- Step: compute the fact reload window (spec 10.5) and store it on the run.
-- The window is [window_start, window_end]; window_end is the as-of date. window_start is the
-- EARLIEST of the following, so that every fact that may have changed is rebuilt:
--   1. as-of date minus LOOKBACK_DAYS                       (late events, S11)
--   2. the as-of date of the previous successful run        (no day is ever skipped between runs)
--   3. the oldest trip changed since the trips watermark
--   4. the oldest service date of an event received since the events watermark
--   5. the oldest effective date of an SCD2 version created in this run (back-dated changes, S03)
--   6. the oldest trip that is not complete yet             (an in-progress trip, S09)
--   7. the oldest visible trip, on the very first load (no watermark yet)
CREATE TEMP TABLE _p ON COMMIT DROP AS
SELECT current_setting('etl.run_id')::INT AS run_id,
       current_setting('etl.as_of_ts')::TIMESTAMPTZ AS as_of_ts,
       (current_setting('etl.as_of_ts')::TIMESTAMPTZ AT TIME ZONE 'Africa/Casablanca')::DATE AS as_of_date,
       current_setting('etl.lookback_days')::INT AS lookback_days;

WITH wm AS (
    SELECT (SELECT last_updated_at  FROM ctl.etl_watermark WHERE source_table = 'trips')       AS trips_wm,
           (SELECT last_received_at FROM ctl.etl_watermark WHERE source_table = 'stop_events') AS events_wm
)
UPDATE ctl.etl_run r
SET window_end = p.as_of_date,
    window_start = LEAST(
        p.as_of_date - p.lookback_days,
        (SELECT (max(x.as_of_ts) AT TIME ZONE 'Africa/Casablanca')::DATE
           FROM ctl.etl_run x WHERE x.status = 'SUCCESS' AND x.run_id > 0 AND x.run_id < p.run_id),
        (SELECT min(t.service_date) FROM oltp.trips t
          WHERE t.updated_at > wm.trips_wm AND t.updated_at <= p.as_of_ts),
        (SELECT min((e.scheduled_ts AT TIME ZONE 'Africa/Casablanca')::DATE) FROM oltp.stop_events e
          WHERE e.received_at > wm.events_wm AND e.received_at <= p.as_of_ts),
        (SELECT min(v.effective_date) FROM (
              SELECT effective_date FROM dwh.dim_student
               WHERE created_load_id = p.run_id AND effective_date > DATE '1900-01-01'
              UNION ALL
              SELECT effective_date FROM dwh.dim_stop
               WHERE created_load_id = p.run_id AND effective_date > DATE '1900-01-01'
              UNION ALL
              SELECT effective_date FROM dwh.dim_bus
               WHERE created_load_id = p.run_id AND effective_date > DATE '1900-01-01') v),
        (SELECT min(d.full_date) FROM dwh.fact_trip_lifecycle f
           JOIN dwh.dim_date d ON d.date_key = f.service_date_key WHERE NOT f.is_complete),
        (SELECT min(t.service_date) FROM oltp.trips t
          WHERE wm.trips_wm IS NULL AND t.updated_at <= p.as_of_ts)
    )
FROM _p p, wm
WHERE r.run_id = p.run_id;

-- counters: the number of days of the window
SELECT (window_end - window_start + 1) AS rows_read, 0 AS rows_inserted,
       0 AS rows_updated, 0 AS rows_rejected
FROM ctl.etl_run WHERE run_id = current_setting('etl.run_id')::INT;