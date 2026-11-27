-- =====================================================================
-- LIVE_DEMO.sql  -  run this in front of the examiner, ONE STEP AT A TIME
-- (click inside a step and press Ctrl+Enter in MySQL Workbench).
-- Run ALL_IN_ONE.sql first. To repeat the demo, run ALL_IN_ONE.sql again.
-- =====================================================================
SET SQL_SAFE_UPDATES = 0;
USE ride_dw;

-- STEP 1. What is in the warehouse right now
SELECT * FROM vw_etl_monitor;
SELECT COUNT(*) AS trips_in_warehouse FROM fact_trip;

-- STEP 2. Customer 16 as the warehouse knows her today (one version, Basic)
SELECT customer_id, full_name, membership_tier, effective_from, effective_to, is_current
FROM dim_customer WHERE customer_id = 16;

-- STEP 3. Things happen in the APP database (ride_oltp)
--   a) customer 16 is upgraded to Elite
UPDATE ride_oltp.customer SET membership_tier = 'Elite' WHERE customer_id = 16;
--   b) she takes a new trip, HITEC City -> Gachibowli
INSERT INTO ride_oltp.trip (trip_id, customer_id, driver_id, vehicle_id, pickup_zone_id, drop_zone_id,
  request_time, pickup_time, drop_time, distance_km, duration_min, wait_min, surge_multiplier, status, fare_amount)
VALUES (400001, 16, 11, 11, 1, 2, NOW() + INTERVAL 1 MINUTE, NOW() + INTERVAL 6 MINUTE, NOW() + INTERVAL 30 MINUTE,
        8.5, 24, 5, 1.2, 'Completed', 263.40);
INSERT INTO ride_oltp.payment (payment_id, trip_id, method, amount, paid_at)
VALUES (990001, 400001, 'UPI', 263.40, NOW());
--   c) a buggy trip with a NEGATIVE distance arrives
INSERT INTO ride_oltp.trip (trip_id, customer_id, driver_id, vehicle_id, pickup_zone_id, drop_zone_id,
  request_time, pickup_time, drop_time, distance_km, duration_min, wait_min, surge_multiplier, status, fare_amount)
VALUES (400002, 16, 11, 11, 2, 1, NOW() + INTERVAL 2 MINUTE, NOW() + INTERVAL 7 MINUTE, NOW() + INTERVAL 31 MINUTE,
        -5.0, 24, 5, 1.0, 'Completed', 180.00);

-- STEP 4. Run the ETL: it picks up ONLY these changes
CALL sp_run_etl();

-- STEP 5. The results
-- History kept: old Basic version closed, new Elite version open
SELECT customer_id, membership_tier, effective_from, effective_to, is_current
FROM dim_customer WHERE customer_id = 16;
-- The new trip is in the fact table, linked to the Elite version
SELECT f.trip_id, c.membership_tier AS tier_at_trip_time, l.zone_name AS pickup, l.city, f.net_fare
FROM fact_trip f
JOIN dim_customer c ON c.customer_sk = f.customer_sk
JOIN dim_location l ON l.location_sk = f.pickup_location_sk
WHERE f.trip_id = 400001;
-- The buggy trip was stopped and logged
SELECT source_id, rule_name, raw_record FROM etl_reject WHERE source_id = 400002;

-- STEP 6. Run again with no changes: nothing is loaded twice
CALL sp_run_etl();

-- STEP 7. OLAP: roll-up of revenue zone -> city -> state
SELECT IF(GROUPING(l.state) = 1, 'ALL STATES', l.state) AS state,
       IF(GROUPING(l.city) = 1, '(subtotal)', l.city) AS city,
       SUM(f.net_fare) AS revenue_inr
FROM fact_trip f JOIN dim_location l ON l.location_sk = f.pickup_location_sk
GROUP BY l.state, l.city WITH ROLLUP;

-- STEP 8. Prove everything is still correct
CALL sp_run_tests();
