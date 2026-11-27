-- =====================================================================
-- 12_failure_recovery_demo.sql
-- Proves the ETL is atomic: if any step fails, NOTHING is half-loaded.
--   1. change one trip in the source (tip +10)
--   2. break the last ETL step on purpose (hide agg_zone_daily)
--   3. run the ETL -> batch FAILED, error logged, watermark and facts unchanged
--   4. repair, run again -> the same change is picked up and loaded
--   5. undo the demo change so the data is back to normal
-- =====================================================================
SET SQL_SAFE_UPDATES = 0;   -- MySQL Workbench enables safe-update mode by default
USE ride_dw;

UPDATE ride_oltp.trip SET tip = tip + 10, updated_at = '2026-11-03 09:00:00' WHERE trip_id = 300002;

SELECT 'before' AS moment, (SELECT watermark_ts FROM etl_watermark WHERE source_table = 'trip') AS trip_watermark,
       (SELECT tip FROM fact_trip WHERE trip_id = 300002) AS fact_tip;

RENAME TABLE agg_zone_daily TO agg_zone_daily_hidden;      -- simulate an outage
CALL sp_run_etl();                                         -- -> FAILED

SELECT 'after failure' AS moment, (SELECT watermark_ts FROM etl_watermark WHERE source_table = 'trip') AS trip_watermark,
       (SELECT tip FROM fact_trip WHERE trip_id = 300002) AS fact_tip;

RENAME TABLE agg_zone_daily_hidden TO agg_zone_daily;      -- repair
CALL sp_run_etl();                                         -- -> SUCCESS, picks up the change

SELECT 'after retry' AS moment, (SELECT watermark_ts FROM etl_watermark WHERE source_table = 'trip') AS trip_watermark,
       (SELECT tip FROM fact_trip WHERE trip_id = 300002) AS fact_tip;

SELECT batch_id, status, trips_extracted, facts_updated, message FROM etl_batch ORDER BY batch_id;

-- put the data back
UPDATE ride_oltp.trip SET tip = tip - 10, updated_at = '2026-11-03 09:05:00' WHERE trip_id = 300002;
CALL sp_run_etl();
CALL sp_run_tests();
