-- =====================================================================
-- 06_initial_load.sql
-- First (full) load of the warehouse: calendar dimensions + ETL batch 1.
-- =====================================================================
SET SQL_SAFE_UPDATES = 0;   -- MySQL Workbench enables safe-update mode by default
USE ride_dw;

CALL sp_build_dim_date('2025-01-01', '2027-12-31');
CALL sp_build_dim_time();

-- Batch 1: every source row is "new" because all watermarks start at 1900-01-01
CALL sp_run_etl();

-- What landed where
SELECT 'dim_date' AS table_name, COUNT(*) AS row_count FROM dim_date
UNION ALL SELECT 'dim_time', COUNT(*) FROM dim_time
UNION ALL SELECT 'dim_location', COUNT(*) FROM dim_location
UNION ALL SELECT 'dim_customer', COUNT(*) FROM dim_customer
UNION ALL SELECT 'dim_driver', COUNT(*) FROM dim_driver
UNION ALL SELECT 'dim_payment_method', COUNT(*) FROM dim_payment_method
UNION ALL SELECT 'dim_trip_status', COUNT(*) FROM dim_trip_status
UNION ALL SELECT 'fact_trip', COUNT(*) FROM fact_trip
UNION ALL SELECT 'agg_zone_daily', COUNT(*) FROM agg_zone_daily
UNION ALL SELECT 'etl_reject', COUNT(*) FROM etl_reject;

-- Rows stopped by the data-quality rules
SELECT rule_name, COUNT(*) AS rejected_trips FROM etl_reject GROUP BY rule_name ORDER BY 2 DESC;

-- Rows per partition of the fact table (quarterly partitions)
SELECT partition_name, table_rows
FROM information_schema.partitions
WHERE table_schema = 'ride_dw' AND table_name = 'fact_trip'
ORDER BY partition_ordinal_position;
