-- =====================================================================
-- 07_incremental_demo.sql
-- Shows what makes this a real warehouse and not a one-time copy:
--   1. new trips for 1-2 Nov 2026 arrive in the OLTP system
--   2. loyalty campaign: 68 heavy Basic riders become Plus at 00:00 on 1 Nov (SCD Type 2)
--      and customer 148 is upgraded Basic -> Elite at 12:00 on 1 Nov         (SCD Type 2)
--   3. driver 21 swaps a diesel sedan for an EV at 08:00 on 1 Nov             (SCD Type 2)
--   4. customer 131's name is corrected                                      (SCD Type 1)
--   5. rejected trip 3630 (negative distance) is fixed at source             (DQ re-try)
--   6. a late rating arrives for an October trip                             (fact upsert)
-- Then ONE call to sp_run_etl() picks up only these changes.
-- =====================================================================
SET SQL_SAFE_UPDATES = 0;   -- MySQL Workbench enables safe-update mode by default
USE ride_oltp;

-- ---------------------------------------------------------------- 1. new trips
-- Two new days, modelled on the same weekdays one week earlier.
INSERT INTO trip (trip_id, customer_id, driver_id, vehicle_id, pickup_zone_id, drop_zone_id, request_time,
                  pickup_time, drop_time, distance_km, duration_min, wait_min, surge_multiplier, status,
                  cancel_reason, fare_amount, discount, tip, updated_at)
SELECT trip_id + d.offset_id, customer_id, driver_id, vehicle_id, pickup_zone_id, drop_zone_id,
       request_time + INTERVAL 7 DAY, pickup_time + INTERVAL 7 DAY, drop_time + INTERVAL 7 DAY,
       distance_km, duration_min, wait_min, surge_multiplier, status, cancel_reason, fare_amount,
       discount, tip, request_time + INTERVAL 7 DAY + INTERVAL 40 MINUTE
FROM trip
JOIN (SELECT DATE '2026-10-25' AS src_day, 100000 AS offset_id
      UNION ALL SELECT DATE '2026-10-26', 200000) d ON DATE(trip.request_time) = d.src_day
WHERE driver_id <> 21;              -- driver 21's day is written by hand below

INSERT INTO payment (payment_id, trip_id, method, amount, paid_at, status)
SELECT p.payment_id + d.offset_id, p.trip_id + d.offset_id, p.method, p.amount,
       t.request_time + INTERVAL 7 DAY + INTERVAL 40 MINUTE, p.status
FROM payment p
JOIN trip t ON t.trip_id = p.trip_id
JOIN (SELECT DATE '2026-10-25' AS src_day, 100000 AS offset_id
      UNION ALL SELECT DATE '2026-10-26', 200000) d ON DATE(t.request_time) = d.src_day
WHERE t.driver_id <> 21;

INSERT INTO rating (trip_id, driver_rating, customer_rating, rated_at)
SELECT r.trip_id + d.offset_id, r.driver_rating, r.customer_rating,
       t.request_time + INTERVAL 7 DAY + INTERVAL 40 MINUTE
FROM rating r
JOIN trip t ON t.trip_id = r.trip_id
JOIN (SELECT DATE '2026-10-25' AS src_day, 100000 AS offset_id
      UNION ALL SELECT DATE '2026-10-26', 200000) d ON DATE(t.request_time) = d.src_day
WHERE t.driver_id <> 21;

-- ---------------------------------------------------------------- 2. membership changes
-- Loyalty campaign: Basic riders with 60+ completed trips become Plus (trigger logs each one)
UPDATE customer c
JOIN (SELECT customer_id FROM trip WHERE status = 'Completed' AND request_time < '2026-11-01'
      GROUP BY customer_id HAVING COUNT(*) >= 60) heavy ON heavy.customer_id = c.customer_id
SET c.membership_tier = 'Plus', c.updated_at = '2026-11-01 00:00:00'
WHERE c.membership_tier = 'Basic' AND c.customer_id <> 148;

-- One individual upgrade in the middle of the day
UPDATE customer SET membership_tier = 'Elite', updated_at = '2026-11-01 12:00:00'
WHERE customer_id = 148;

-- ---------------------------------------------------------------- 3. driver vehicle swap
UPDATE vehicle SET is_active = 0, updated_at = '2026-11-01 08:00:00' WHERE driver_id = 21;
INSERT INTO vehicle (vehicle_id, driver_id, reg_no, vehicle_type, model, fuel_type, seats, is_active, updated_at)
VALUES (81, 21, 'TG 11 EV 2121', 'Sedan', 'Tata Tigor EV', 'EV', 4, 1, '2026-11-01 08:00:00');

-- Three hand-written trips that straddle the two changes:
--   300001  07:15  driver 21 in his OLD diesel sedan        (before the 08:00 swap)
--   300002  09:10  customer 148 while still Basic            (before the 12:00 upgrade)
--   300003  19:30  customer 148 as Elite, driver 21 in the EV (after both)
INSERT INTO trip (trip_id, customer_id, driver_id, vehicle_id, pickup_zone_id, drop_zone_id, request_time,
                  pickup_time, drop_time, distance_km, duration_min, wait_min, surge_multiplier, status,
                  cancel_reason, fare_amount, discount, tip, updated_at) VALUES
(300001, 228, 21, 21, 4, 1, '2026-11-01 07:15:00', '2026-11-01 07:21:00', '2026-11-01 07:45:00',
         9.4, 24, 6, 1.0, 'Completed', NULL, 252.40,  0.00,  0, '2026-11-01 07:50:00'),
(300002, 148, 11, 11, 2, 3, '2026-11-01 09:10:00', '2026-11-01 09:18:00', '2026-11-01 09:56:00',
        11.2, 38, 8, 1.4, 'Completed', NULL, 427.98,  0.00,  0, '2026-11-01 10:00:00'),
(300003, 148, 21, 81, 3, 2, '2026-11-01 19:30:00', '2026-11-01 19:37:00', '2026-11-01 20:18:00',
        11.6, 41, 7, 1.6, 'Completed', NULL, 431.60, 76.16, 20, '2026-11-01 20:25:00');
INSERT INTO payment (payment_id, trip_id, method, amount, paid_at) VALUES
(900001, 300001, 'UPI',    252.40, '2026-11-01 07:50:00'),
(900002, 300002, 'Card',   427.98, '2026-11-01 10:00:00'),
(900003, 300003, 'Wallet', 451.60, '2026-11-01 20:25:00');
INSERT INTO rating VALUES (300001, 5, 5, '2026-11-01 07:50:00'), (300003, 5, 5, '2026-11-01 20:25:00');

-- ---------------------------------------------------------------- 4. name correction (Type 1)
UPDATE customer SET full_name = 'Sravani Murthy Konda', updated_at = '2026-11-02 11:00:00' WHERE customer_id = 131;

-- ---------------------------------------------------------------- 5. fix a rejected trip
UPDATE trip SET distance_km = 16.1, updated_at = '2026-11-02 09:00:00' WHERE trip_id = 3630;

-- ---------------------------------------------------------------- 6. late rating
INSERT INTO rating (trip_id, driver_rating, customer_rating, rated_at) VALUES (15403, 5, 4, '2026-11-02 10:00:00');

-- ================================================================ RUN THE ETL (batch 2)
USE ride_dw;
CALL sp_run_etl();

-- ================================================================ CHECK THE RESULT
-- a) batch history
SELECT batch_id, status, seconds, trips_extracted, trips_rejected, facts_inserted, facts_updated,
       cust_versions, driver_versions, reject_breakdown
FROM vw_etl_monitor ORDER BY batch_id;

-- b) SCD Type 2 history: two versions each, the old one closed at the change time
SELECT customer_sk, customer_id, full_name, membership_tier, effective_from, effective_to, is_current, version_no
FROM dim_customer WHERE customer_id IN (148, 131) ORDER BY customer_id, version_no;

SELECT driver_sk, driver_id, vehicle_type, fuel_type, vehicle_model, vehicle_reg,
       effective_from, effective_to, is_current, version_no
FROM dim_driver WHERE driver_id = 21 ORDER BY version_no;

-- c) point-in-time lookup: each trip points to the version valid AT TRIP TIME
SELECT f.trip_id, CONCAT(dd.full_date, ' ', LPAD(f.time_key, 4, '0')) AS requested,
       c.customer_id, c.membership_tier AS tier_at_trip, d.driver_id, d.fuel_type AS fuel_at_trip,
       f.net_fare, f.discount
FROM fact_trip f
JOIN dim_date dd ON dd.date_key = f.date_key
JOIN dim_customer c ON c.customer_sk = f.customer_sk
JOIN dim_driver d ON d.driver_sk = f.driver_sk
WHERE f.trip_id IN (300001, 300002, 300003) ORDER BY f.trip_id;

-- d) the fixed trip is now loaded; the late rating updated an existing fact row
SELECT trip_id, distance_km, net_fare, driver_rating, customer_rating, etl_batch_id
FROM fact_trip WHERE trip_id IN (3630, 15403);

-- e) the OLTP audit trail written by the triggers
SELECT table_name, column_name, old_value, new_value, COUNT(*) AS changes
FROM ride_oltp.audit_log GROUP BY table_name, column_name, old_value, new_value;

-- ================================================================ RUN AGAIN (batch 3)
-- Nothing changed in the source, so nothing is extracted: the load is idempotent.
CALL sp_run_etl();
