-- Step: stage the recent rows of the two large tables (spec 8.6, "recent rows of large tables").
-- Only what is VISIBLE at the as-of time is staged: a trip counts from its updated_at, an event
-- from its received_at. That is how a late event (S11) stays out until it has arrived.
TRUNCATE staging.trips, staging.stop_events;

INSERT INTO staging.trips
SELECT t.*
FROM oltp.trips t, ctl.etl_run r
WHERE r.run_id = current_setting('etl.run_id')::INT
  AND t.service_date BETWEEN r.window_start AND r.window_end
  AND t.updated_at <= r.as_of_ts;

INSERT INTO staging.stop_events
SELECT e.*
FROM oltp.stop_events e, ctl.etl_run r
WHERE r.run_id = current_setting('etl.run_id')::INT
  AND e.received_at <= r.as_of_ts
  AND (e.scheduled_ts AT TIME ZONE 'Africa/Casablanca')::DATE BETWEEN r.window_start AND r.window_end
  -- an event whose trip exists but is not visible yet waits for its trip; an event whose trip
  -- does not exist at all is kept, and rejected later as ORPHAN_TRIP
  AND NOT EXISTS (SELECT 1 FROM oltp.trips t WHERE t.trip_id = e.trip_id AND t.updated_at > r.as_of_ts);

SELECT n AS rows_read, n AS rows_inserted, 0 AS rows_updated, 0 AS rows_rejected
FROM (SELECT (SELECT count(*) FROM staging.trips) + (SELECT count(*) FROM staging.stop_events) AS n) t;