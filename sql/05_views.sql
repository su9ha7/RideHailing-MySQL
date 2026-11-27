-- =====================================================================
-- 05_views.sql
-- Reporting layer: business-friendly views on top of the star schema.
-- Analysts and dashboards query these, never the raw tables.
-- =====================================================================
USE ride_dw;

-- One wide row per trip with every dimension attribute resolved.
CREATE OR REPLACE VIEW vw_trip_detail AS
SELECT f.trip_id,
       dd.full_date AS trip_date, dd.day_name, dd.is_weekend, dd.is_holiday, dd.holiday_name,
       dd.yr_month, dd.quarter_num, dd.year_num,
       tm.hour_24, tm.day_part, tm.is_peak,
       c.customer_id, c.full_name AS customer_name, c.membership_tier AS tier_at_trip_time,
       c.home_city, c.signup_month,
       d.driver_id, d.full_name AS driver_name, d.vehicle_type, d.fuel_type,
       fn_experience_band(d.join_date, dd.full_date) AS driver_experience,
       pl.zone_name AS pickup_zone, pl.area_type AS pickup_area_type, pl.city, pl.state,
       dl.zone_name AS drop_zone,
       pm.payment_method, pm.method_category,
       st.trip_status, st.is_completed, st.is_cancelled, st.cancelled_by,
       f.distance_km, f.duration_min, f.wait_min, f.surge_multiplier,
       f.gross_fare, f.surge_amount, f.discount, f.net_fare, f.tip,
       f.platform_commission, f.driver_earning, f.driver_rating, f.customer_rating
FROM fact_trip f
JOIN dim_date dd           ON dd.date_key    = f.date_key
JOIN dim_time tm           ON tm.time_key    = f.time_key
JOIN dim_customer c        ON c.customer_sk  = f.customer_sk
JOIN dim_driver d          ON d.driver_sk    = f.driver_sk
JOIN dim_location pl       ON pl.location_sk = f.pickup_location_sk
JOIN dim_location dl       ON dl.location_sk = f.drop_location_sk
JOIN dim_payment_method pm ON pm.payment_sk  = f.payment_sk
JOIN dim_trip_status st    ON st.status_sk   = f.status_sk;

-- Driver scorecard across all versions of a driver (history-aware).
CREATE OR REPLACE VIEW vw_driver_scorecard AS
SELECT d.driver_id,
       MAX(CASE WHEN d.is_current = 1 THEN d.full_name END)    AS driver_name,
       MAX(CASE WHEN d.is_current = 1 THEN d.vehicle_type END) AS current_vehicle,
       MAX(CASE WHEN d.is_current = 1 THEN d.base_city END)    AS base_city,
       COUNT(*)                                                AS requests,
       SUM(st.is_completed)                                    AS completed_trips,
       SUM(st.cancelled_by = 'Driver')                         AS driver_cancellations,
       ROUND(100 * SUM(st.is_completed) / COUNT(*), 1)         AS completion_pct,
       ROUND(AVG(f.driver_rating), 2)                          AS avg_rating,
       SUM(f.driver_earning)                                   AS total_earning,
       ROUND(SUM(f.distance_km), 1)                            AS total_km
FROM fact_trip f
JOIN dim_driver d       ON d.driver_sk = f.driver_sk
JOIN dim_trip_status st ON st.status_sk = f.status_sk
WHERE d.driver_id > 0
GROUP BY d.driver_id;

-- Daily zone KPIs from the pre-aggregated summary table (fast for dashboards).
CREATE OR REPLACE VIEW vw_zone_daily AS
SELECT dd.full_date, dd.day_name, l.state, l.city, l.zone_name, a.requests, a.completed_trips,
       a.cancelled_trips, a.cancellation_pct, a.net_revenue, a.surge_revenue, a.avg_surge, a.avg_wait_min
FROM agg_zone_daily a
JOIN dim_date dd     ON dd.date_key = a.date_key
JOIN dim_location l  ON l.location_sk = a.location_sk;

-- Current snapshot of every customer + lifetime value.
CREATE OR REPLACE VIEW vw_customer_360 AS
SELECT c.customer_id, c.full_name, c.membership_tier AS current_tier, c.home_city, c.signup_month,
       (SELECT COUNT(*) FROM dim_customer h WHERE h.customer_id = c.customer_id) AS versions,
       COUNT(f.trip_id)                     AS total_requests,
       COALESCE(SUM(st.is_completed), 0)    AS completed_trips,
       COALESCE(SUM(f.net_fare), 0)         AS lifetime_spend,
       MAX(dd.full_date)                    AS last_trip_date
FROM dim_customer c
JOIN dim_customer allv     ON allv.customer_id = c.customer_id
LEFT JOIN fact_trip f      ON f.customer_sk = allv.customer_sk
LEFT JOIN dim_trip_status st ON st.status_sk = f.status_sk
LEFT JOIN dim_date dd      ON dd.date_key = f.date_key
WHERE c.is_current = 1 AND c.customer_id > 0
GROUP BY c.customer_id, c.full_name, c.membership_tier, c.home_city, c.signup_month;

-- ETL monitoring: history of batches with reject breakdown.
CREATE OR REPLACE VIEW vw_etl_monitor AS
SELECT b.batch_id, b.started_at, b.status,
       ROUND(TIMESTAMPDIFF(MICROSECOND, b.started_at, b.finished_at) / 1e6, 3) AS seconds,
       b.trips_extracted, b.trips_rejected, b.facts_inserted, b.facts_updated,
       b.cust_versions, b.driver_versions, b.message,
       (SELECT GROUP_CONCAT(CONCAT(r.rule_name, '=', r.n) ORDER BY r.n DESC SEPARATOR ', ')
        FROM (SELECT rule_name, COUNT(*) n FROM etl_reject WHERE batch_id = b.batch_id GROUP BY rule_name) r
       ) AS reject_breakdown
FROM etl_batch b;
