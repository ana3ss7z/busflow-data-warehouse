-- Step: advance the watermarks. This is the LAST step of a run, so a failed run never moves
-- them. They never go backwards.
INSERT INTO ctl.etl_watermark AS w (source_table, last_received_at)
SELECT 'stop_events', max(received_at) FROM staging.stop_events HAVING count(*) > 0
ON CONFLICT (source_table) DO UPDATE
    SET last_received_at = GREATEST(w.last_received_at, EXCLUDED.last_received_at);

INSERT INTO ctl.etl_watermark AS w (source_table, last_updated_at)
SELECT 'trips', max(updated_at) FROM staging.trips HAVING count(*) > 0
ON CONFLICT (source_table) DO UPDATE
    SET last_updated_at = GREATEST(w.last_updated_at, EXCLUDED.last_updated_at);

SELECT 0 AS rows_read, 0 AS rows_inserted,
       (SELECT count(*) FROM ctl.etl_watermark) AS rows_updated, 0 AS rows_rejected;