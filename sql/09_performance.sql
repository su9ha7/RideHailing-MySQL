-- =====================================================================
-- 09_performance.sql
-- How the design keeps queries fast, shown with EXPLAIN.
--   1. Partition pruning on fact_trip (quarterly RANGE partitions)
--   2. Composite / covering indexes
--   3. Summary table (agg_zone_daily) vs scanning the fact table
-- Run in the mysql client; read the "partitions", "type", "key" and "rows" columns.
-- =====================================================================
USE ride_dw;
ANALYZE TABLE fact_trip, agg_zone_daily, dim_date, dim_location, dim_customer, dim_driver;

-- ---------------------------------------------------------------- 1. partition pruning
-- A filter on date_key for October only reads partition p2026q4, not the whole table.
EXPLAIN
SELECT SUM(net_fare) FROM fact_trip WHERE date_key BETWEEN 20261001 AND 20261031;

-- Without a date filter every partition is read (compare the "partitions" column).
EXPLAIN
SELECT SUM(net_fare) FROM fact_trip;

-- ---------------------------------------------------------------- 2. indexes
-- ix_fact_pickup (pickup_location_sk, date_key) serves "one zone over a period".
EXPLAIN
SELECT COUNT(*), SUM(net_fare)
FROM fact_trip
WHERE pickup_location_sk = 1 AND date_key BETWEEN 20261001 AND 20261031;

-- SCD-2 point-in-time lookup uses ix_cust_range (customer_id, effective_from, effective_to).
EXPLAIN
SELECT customer_sk FROM dim_customer
WHERE customer_id = 148 AND '2026-11-01 19:30:00' >= effective_from AND '2026-11-01 19:30:00' < effective_to;

-- EXPLAIN ANALYZE actually runs the query and reports real time per step (MySQL 8.0.18+).
EXPLAIN ANALYZE
SELECT l.city, SUM(f.net_fare)
FROM fact_trip f JOIN dim_location l ON l.location_sk = f.pickup_location_sk
WHERE f.date_key BETWEEN 20261001 AND 20261031
GROUP BY l.city;

-- ---------------------------------------------------------------- 3. summary table
-- Same answer (October revenue per city) from the fact table and from the aggregate:
-- the aggregate reads ~9x fewer rows (one row per zone per day instead of per trip).
SELECT 'fact_trip' AS source, l.city, SUM(f.net_fare) AS revenue
FROM fact_trip f JOIN dim_location l ON l.location_sk = f.pickup_location_sk
WHERE f.date_key BETWEEN 20261001 AND 20261031 GROUP BY l.city
UNION ALL
SELECT 'agg_zone_daily', l.city, SUM(a.net_revenue)
FROM agg_zone_daily a JOIN dim_location l ON l.location_sk = a.location_sk
WHERE a.date_key BETWEEN 20261001 AND 20261031 GROUP BY l.city
ORDER BY city, source;

SELECT (SELECT COUNT(*) FROM fact_trip      WHERE date_key BETWEEN 20261001 AND 20261031) AS fact_rows_read,
       (SELECT COUNT(*) FROM agg_zone_daily WHERE date_key BETWEEN 20261001 AND 20261031) AS agg_rows_read;

-- ---------------------------------------------------------------- storage per table
SELECT table_name, table_rows,
       ROUND(data_length / 1024 / 1024, 2)  AS data_mb,
       ROUND(index_length / 1024 / 1024, 2) AS index_mb
FROM information_schema.tables
WHERE table_schema = 'ride_dw' AND table_type = 'BASE TABLE'
ORDER BY data_length DESC;
