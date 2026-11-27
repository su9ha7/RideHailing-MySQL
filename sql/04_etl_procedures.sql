-- =====================================================================
-- 04_etl_procedures.sql
-- The whole ETL is written in MySQL stored programs (no external tool).
--
--   sp_run_etl()                       master procedure, one transaction
--     |- sp_ensure_dim_date()          make sure every trip date exists
--     |- sp_extract(batch)             incremental pull using watermarks
--     |- sp_validate(batch)            data-quality rules -> etl_reject
--     |- sp_load_dim_location()        SCD Type 1 (upsert)
--     |- sp_load_dim_small()           payment method + trip status
--     |- sp_load_dim_customer(batch)   SCD Type 2 (+ Type 1 for name)
--     |- sp_load_dim_driver(batch)     SCD Type 2 (vehicle swaps)
--     |- sp_load_fact_trip(batch)      surrogate-key lookups, point-in-time
--     |- sp_refresh_agg(batch)         rebuild touched days of agg table
--     `- watermarks advanced, batch logged
--
--   Helper functions: fn_day_part, fn_experience_band, fn_mask_phone
--   Scheduler:        ev_nightly_etl runs sp_run_etl() every night 02:00
-- =====================================================================
USE ride_dw;

DROP FUNCTION  IF EXISTS fn_day_part;
DROP FUNCTION  IF EXISTS fn_experience_band;
DROP FUNCTION  IF EXISTS fn_mask_phone;
DROP PROCEDURE IF EXISTS sp_build_dim_date;
DROP PROCEDURE IF EXISTS sp_build_dim_time;
DROP PROCEDURE IF EXISTS sp_ensure_dim_date;
DROP PROCEDURE IF EXISTS sp_extract;
DROP PROCEDURE IF EXISTS sp_validate;
DROP PROCEDURE IF EXISTS sp_load_dim_location;
DROP PROCEDURE IF EXISTS sp_load_dim_small;
DROP PROCEDURE IF EXISTS sp_load_dim_customer;
DROP PROCEDURE IF EXISTS sp_load_dim_driver;
DROP PROCEDURE IF EXISTS sp_load_fact_trip;
DROP PROCEDURE IF EXISTS sp_refresh_agg;
DROP PROCEDURE IF EXISTS sp_run_etl;
DROP EVENT     IF EXISTS ev_nightly_etl;

DELIMITER $$

-- ================================================================ FUNCTIONS
CREATE FUNCTION fn_day_part(p_hour INT) RETURNS VARCHAR(15)
DETERMINISTIC NO SQL
BEGIN
    RETURN CASE
        WHEN p_hour BETWEEN 0  AND 4  THEN 'Late Night'
        WHEN p_hour BETWEEN 5  AND 7  THEN 'Early Morning'
        WHEN p_hour BETWEEN 8  AND 10 THEN 'Morning Peak'
        WHEN p_hour BETWEEN 11 AND 17 THEN 'Daytime'
        WHEN p_hour BETWEEN 18 AND 21 THEN 'Evening Peak'
        ELSE 'Night'
    END;
END$$

-- How experienced a driver was ON A GIVEN DATE (used in analytics).
CREATE FUNCTION fn_experience_band(p_join DATE, p_as_of DATE) RETURNS VARCHAR(10)
DETERMINISTIC NO SQL
BEGIN
    DECLARE v_years DECIMAL(5,2);
    IF p_join IS NULL THEN RETURN 'Unknown'; END IF;
    SET v_years = DATEDIFF(p_as_of, p_join) / 365.25;
    RETURN CASE WHEN v_years < 1 THEN '< 1 yr'
                WHEN v_years < 3 THEN '1-3 yrs'
                ELSE '3+ yrs' END;
END$$

CREATE FUNCTION fn_mask_phone(p_phone VARCHAR(15)) RETURNS VARCHAR(15)
DETERMINISTIC NO SQL
BEGIN
    RETURN CONCAT(LEFT(p_phone, 2), REPEAT('X', CHAR_LENGTH(p_phone) - 4), RIGHT(p_phone, 2));
END$$

-- ================================================================ CALENDAR DIMENSIONS
-- Generates one row per day with a recursive CTE. Safe to re-run (INSERT IGNORE).
CREATE PROCEDURE sp_build_dim_date(IN p_start DATE, IN p_end DATE)
BEGIN
    SET SESSION cte_max_recursion_depth = 20000;
    INSERT IGNORE INTO dim_date (date_key, full_date, day_of_month, day_name, day_of_week, week_of_year,
                                 month_num, month_name, quarter_num, year_num, yr_month, is_weekend)
    WITH RECURSIVE cal AS (
        SELECT p_start AS d
        UNION ALL
        SELECT d + INTERVAL 1 DAY FROM cal WHERE d < p_end
    )
    SELECT CAST(DATE_FORMAT(d, '%Y%m%d') AS UNSIGNED), d, DAY(d), DAYNAME(d), WEEKDAY(d) + 1, WEEK(d, 3),
           MONTH(d), MONTHNAME(d), QUARTER(d), YEAR(d), DATE_FORMAT(d, '%Y-%m'), WEEKDAY(d) >= 5
    FROM cal;

    UPDATE dim_date dd
    JOIN ref_holiday h ON h.holiday_date = dd.full_date
    SET dd.is_holiday = 1,
        dd.holiday_name = IF(h.applies_to = 'Both', h.holiday_name, CONCAT(h.holiday_name, ' (', h.applies_to, ')'));
END$$

CREATE PROCEDURE sp_build_dim_time()
BEGIN
    SET SESSION cte_max_recursion_depth = 2000;
    INSERT IGNORE INTO dim_time (time_key, hour_24, minute_num, hour_label, am_pm, day_part, is_peak)
    WITH RECURSIVE m AS (SELECT 0 AS n UNION ALL SELECT n + 1 FROM m WHERE n < 1439)
    SELECT (n DIV 60) * 100 + (n MOD 60), n DIV 60, n MOD 60,
           CONCAT(LPAD(n DIV 60, 2, '0'), ':00'),
           IF(n DIV 60 < 12, 'AM', 'PM'),
           fn_day_part(n DIV 60),
           fn_day_part(n DIV 60) IN ('Morning Peak', 'Evening Peak')
    FROM m;
END$$

-- Called by the ETL: extends dim_date if staged trips fall outside it.
CREATE PROCEDURE sp_ensure_dim_date()
BEGIN
    DECLARE v_min DATE; DECLARE v_max DATE;
    SELECT DATE(MIN(request_time)), DATE(MAX(request_time)) INTO v_min, v_max FROM stg_trip;
    IF v_min IS NOT NULL AND
       (SELECT COUNT(*) FROM dim_date WHERE full_date BETWEEN v_min AND v_max) < DATEDIFF(v_max, v_min) + 1 THEN
        CALL sp_build_dim_date(v_min, v_max);
    END IF;
END$$

-- ================================================================ EXTRACT
-- Incremental extract: only rows changed since the last successful run.
--  * look-back window: re-read rows changed shortly BEFORE the watermark too,
--    because a row can be committed after a newer one (late commit).
--  * a trip whose current version is already loaded (or already rejected) is
--    skipped, so re-reading the window never double-counts -> idempotent.
--  * a late rating on an old trip also re-extracts that trip (rating watermark).
CREATE PROCEDURE sp_extract(IN p_batch INT, OUT p_trips INT)
BEGIN
    DECLARE v_wm_trip, v_wm_rating, v_wm_cust, v_wm_drv DATETIME;

    SELECT watermark_ts - INTERVAL lookback_minutes MINUTE INTO v_wm_trip   FROM etl_watermark WHERE source_table = 'trip';
    SELECT watermark_ts - INTERVAL lookback_minutes MINUTE INTO v_wm_rating FROM etl_watermark WHERE source_table = 'rating';
    SELECT watermark_ts - INTERVAL lookback_minutes MINUTE INTO v_wm_cust   FROM etl_watermark WHERE source_table = 'customer';
    SELECT watermark_ts - INTERVAL lookback_minutes MINUTE INTO v_wm_drv    FROM etl_watermark WHERE source_table = 'driver';

    DELETE FROM stg_trip;  DELETE FROM stg_customer;  DELETE FROM stg_driver;

    INSERT INTO stg_trip (trip_id, customer_id, driver_id, vehicle_id, pickup_zone_id, drop_zone_id,
                          request_time, pickup_time, drop_time, distance_km, duration_min, wait_min,
                          surge_multiplier, status, fare_amount, discount, tip, payment_method,
                          driver_rating, customer_rating, updated_at, source_version)
    SELECT * FROM (
        SELECT t.trip_id, t.customer_id, t.driver_id, t.vehicle_id, t.pickup_zone_id, t.drop_zone_id,
               t.request_time, t.pickup_time, t.drop_time, t.distance_km, t.duration_min, t.wait_min,
               t.surge_multiplier, t.status, t.fare_amount, t.discount, t.tip, p.method,
               r.driver_rating, r.customer_rating, t.updated_at,
               GREATEST(t.updated_at, COALESCE(r.rated_at, t.updated_at)) AS source_version
        FROM ride_oltp.trip t
        LEFT JOIN ride_oltp.payment p ON p.trip_id = t.trip_id AND p.status = 'Success'
        LEFT JOIN ride_oltp.rating  r ON r.trip_id = t.trip_id
        WHERE t.updated_at > v_wm_trip
           OR r.rated_at   > v_wm_rating
    ) src
    WHERE NOT EXISTS (SELECT 1 FROM fact_trip f
                      WHERE f.trip_id = src.trip_id AND f.source_version >= src.source_version)
      AND NOT EXISTS (SELECT 1 FROM etl_reject j
                      WHERE j.source_id = src.trip_id AND j.source_version >= src.source_version);
    SET p_trips = ROW_COUNT();

    -- Customers: changed rows + hash of the columns tracked as SCD Type 2
    INSERT INTO stg_customer (customer_id, full_name, gender, signup_date, membership_tier,
                              home_zone, home_city, updated_at, row_hash)
    SELECT c.customer_id, c.full_name, c.gender, c.signup_date, c.membership_tier,
           z.zone_name, z.city, c.updated_at,
           MD5(CONCAT_WS('|', c.membership_tier, z.zone_name))
    FROM ride_oltp.customer c
    JOIN ride_oltp.city_zone z ON z.zone_id = c.home_zone_id
    WHERE c.updated_at > v_wm_cust;

    -- Drivers: a change to the driver OR to his active vehicle counts
    INSERT INTO stg_driver (driver_id, full_name, gender, join_date, driver_status, vehicle_type,
                            vehicle_model, fuel_type, vehicle_reg, base_city, updated_at, row_hash)
    SELECT d.driver_id, d.full_name, d.gender, d.join_date, d.status, v.vehicle_type,
           v.model, v.fuel_type, v.reg_no,
           CASE WHEN v.reg_no LIKE 'TG 03%' THEN 'Warangal'
                WHEN v.reg_no LIKE 'TG%'    THEN 'Hyderabad'
                ELSE 'Andhra Pradesh' END,
           GREATEST(d.updated_at, v.updated_at),
           MD5(CONCAT_WS('|', d.status, v.vehicle_type, v.model, v.fuel_type, v.reg_no))
    FROM ride_oltp.driver d
    JOIN ride_oltp.vehicle v ON v.driver_id = d.driver_id AND v.is_active = 1
    WHERE d.updated_at > v_wm_drv OR v.updated_at > v_wm_drv;

    -- advance watermarks (rolled back with everything else if the batch fails)
    UPDATE etl_watermark SET watermark_ts = GREATEST(watermark_ts,
           COALESCE((SELECT MAX(updated_at) FROM ride_oltp.trip), watermark_ts)) WHERE source_table = 'trip';
    UPDATE etl_watermark SET watermark_ts = GREATEST(watermark_ts,
           COALESCE((SELECT MAX(rated_at) FROM ride_oltp.rating), watermark_ts)) WHERE source_table = 'rating';
    UPDATE etl_watermark SET watermark_ts = GREATEST(watermark_ts,
           COALESCE((SELECT MAX(updated_at) FROM stg_customer), watermark_ts)) WHERE source_table = 'customer';
    UPDATE etl_watermark SET watermark_ts = GREATEST(watermark_ts,
           COALESCE((SELECT MAX(updated_at) FROM stg_driver), watermark_ts)) WHERE source_table = 'driver';
END$$

-- ================================================================ VALIDATE (data quality)
-- Hard rules reject the row (kept in etl_reject as JSON for investigation).
-- Soft rules fix the value and record a warning; the row is still loaded.
CREATE PROCEDURE sp_validate(IN p_batch INT, OUT p_rejected INT)
BEGIN
    UPDATE stg_trip SET
        dq_rule = CASE
            WHEN status = 'Completed' AND (distance_km IS NULL OR distance_km <= 0 OR distance_km > 150)
                 THEN 'INVALID_DISTANCE'
            WHEN status = 'Completed' AND (drop_time IS NULL OR pickup_time IS NULL OR drop_time <= pickup_time)
                 THEN 'DROP_NOT_AFTER_PICKUP'
            WHEN status = 'Completed' AND pickup_time < request_time
                 THEN 'PICKUP_BEFORE_REQUEST'
            WHEN status = 'Completed' AND fare_amount IS NULL
                 THEN 'MISSING_FARE'
            WHEN surge_multiplier NOT BETWEEN 1.0 AND 3.0
                 THEN 'INVALID_SURGE'
            ELSE NULL END;

    UPDATE stg_trip SET dq_status = IF(dq_rule IS NULL, 'VALID', 'REJECTED');

    -- soft rule: ratings must be 1..5, otherwise treated as "not rated"
    UPDATE stg_trip
    SET dq_warning = 'RATING_OUT_OF_RANGE',
        driver_rating   = IF(driver_rating   BETWEEN 1 AND 5, driver_rating,   NULL),
        customer_rating = IF(customer_rating BETWEEN 1 AND 5, customer_rating, NULL)
    WHERE dq_status = 'VALID'
      AND (driver_rating NOT BETWEEN 1 AND 5 OR customer_rating NOT BETWEEN 1 AND 5);

    INSERT INTO etl_reject (batch_id, source_table, source_id, source_version, rule_name, raw_record)
    SELECT p_batch, 'trip', trip_id, source_version, dq_rule,
           JSON_OBJECT('trip_id', trip_id, 'status', status, 'request_time', request_time,
                       'pickup_time', pickup_time, 'drop_time', drop_time,
                       'distance_km', distance_km, 'fare_amount', fare_amount,
                       'surge_multiplier', surge_multiplier)
    FROM stg_trip WHERE dq_status = 'REJECTED';
    SET p_rejected = ROW_COUNT();
END$$

-- ================================================================ SMALL DIMENSIONS
CREATE PROCEDURE sp_load_dim_location()
BEGIN
    -- SCD Type 1: insert new zones, overwrite attributes of existing ones
    INSERT INTO dim_location (zone_id, zone_name, area_type, city, state)
    SELECT * FROM (SELECT zone_id, zone_name, area_type, city, state FROM ride_oltp.city_zone) AS src
    ON DUPLICATE KEY UPDATE zone_name = src.zone_name, area_type = src.area_type,
                            city = src.city, state = src.state;
END$$

CREATE PROCEDURE sp_load_dim_small()
BEGIN
    INSERT IGNORE INTO dim_payment_method (payment_method, method_category)
    SELECT DISTINCT payment_method, IF(payment_method = 'Cash', 'Cash', 'Digital')
    FROM stg_trip WHERE payment_method IS NOT NULL;

    INSERT IGNORE INTO dim_trip_status (trip_status, is_completed, is_cancelled, cancelled_by)
    SELECT DISTINCT status,
           status = 'Completed',
           status IN ('Cancelled-Customer', 'Cancelled-Driver', 'No-Show'),
           CASE status WHEN 'Cancelled-Customer' THEN 'Customer'
                       WHEN 'Cancelled-Driver'   THEN 'Driver'
                       WHEN 'No-Show'            THEN 'No-Show' END
    FROM stg_trip;
END$$

-- ================================================================ SCD TYPE 2: CUSTOMER
-- Tracked (Type 2): membership_tier, home_zone  -> new version on change
-- Overwritten (Type 1): full_name, gender       -> corrected on all versions
CREATE PROCEDURE sp_load_dim_customer(IN p_batch INT, OUT p_new_versions INT)
BEGIN
    -- 1. Type 1 attributes
    UPDATE dim_customer d JOIN stg_customer s ON s.customer_id = d.customer_id
    SET d.full_name = s.full_name, d.gender = s.gender
    WHERE d.full_name <> s.full_name OR d.gender <> s.gender;

    -- 2. Expire the current version when a tracked attribute changed
    UPDATE dim_customer d JOIN stg_customer s ON s.customer_id = d.customer_id AND d.is_current = 1
    SET d.effective_to = s.updated_at, d.is_current = 0
    WHERE d.row_hash <> s.row_hash;
    SET p_new_versions = ROW_COUNT();

    -- 3. Insert a current version for new customers and for those just expired.
    --    First version is valid "from the beginning"; later ones from the change time.
    INSERT INTO dim_customer (customer_id, full_name, gender, signup_date, signup_month, membership_tier,
                              home_zone, home_city, row_hash, effective_from, effective_to, is_current, version_no)
    SELECT s.customer_id, s.full_name, s.gender, s.signup_date, DATE_FORMAT(s.signup_date, '%Y-%m'),
           s.membership_tier, s.home_zone, s.home_city, s.row_hash,
           IF(v.max_version IS NULL, '2000-01-01', s.updated_at), '9999-12-31', 1,
           COALESCE(v.max_version, 0) + 1
    FROM stg_customer s
    LEFT JOIN dim_customer cur ON cur.customer_id = s.customer_id AND cur.is_current = 1
    LEFT JOIN (SELECT customer_id, MAX(version_no) AS max_version
               FROM dim_customer GROUP BY customer_id) v ON v.customer_id = s.customer_id
    WHERE cur.customer_sk IS NULL;
END$$

-- ================================================================ SCD TYPE 2: DRIVER
CREATE PROCEDURE sp_load_dim_driver(IN p_batch INT, OUT p_new_versions INT)
BEGIN
    UPDATE dim_driver d JOIN stg_driver s ON s.driver_id = d.driver_id
    SET d.full_name = s.full_name, d.gender = s.gender, d.join_date = s.join_date
    WHERE d.full_name <> s.full_name OR d.gender <> s.gender OR NOT (d.join_date <=> s.join_date);

    UPDATE dim_driver d JOIN stg_driver s ON s.driver_id = d.driver_id AND d.is_current = 1
    SET d.effective_to = s.updated_at, d.is_current = 0
    WHERE d.row_hash <> s.row_hash;
    SET p_new_versions = ROW_COUNT();

    INSERT INTO dim_driver (driver_id, full_name, gender, join_date, driver_status, vehicle_type, vehicle_model,
                            fuel_type, vehicle_reg, base_city, row_hash, effective_from, effective_to,
                            is_current, version_no)
    SELECT s.driver_id, s.full_name, s.gender, s.join_date, s.driver_status, s.vehicle_type, s.vehicle_model,
           s.fuel_type, s.vehicle_reg, s.base_city, s.row_hash,
           IF(v.max_version IS NULL, '2000-01-01', s.updated_at), '9999-12-31', 1,
           COALESCE(v.max_version, 0) + 1
    FROM stg_driver s
    LEFT JOIN dim_driver cur ON cur.driver_id = s.driver_id AND cur.is_current = 1
    LEFT JOIN (SELECT driver_id, MAX(version_no) AS max_version
               FROM dim_driver GROUP BY driver_id) v ON v.driver_id = s.driver_id
    WHERE cur.driver_sk IS NULL;
END$$

-- ================================================================ FACT
-- Surrogate-key lookups. Customer and driver are joined POINT-IN-TIME:
-- the version that was valid when the trip was requested, not today's.
-- Missing lookups fall back to the Unknown member (-1). Re-extracted trips
-- (late rating, corrected data) are updated in place (upsert).
CREATE PROCEDURE sp_load_fact_trip(IN p_batch INT, OUT p_inserted INT, OUT p_updated INT)
BEGIN
    SELECT COUNT(*) INTO p_updated
    FROM stg_trip s
    WHERE s.dq_status = 'VALID'
      AND EXISTS (SELECT 1 FROM fact_trip f WHERE f.trip_id = s.trip_id);
    SELECT COUNT(*) - p_updated INTO p_inserted FROM stg_trip WHERE dq_status = 'VALID';

    INSERT INTO fact_trip (trip_id, date_key, time_key, customer_sk, driver_sk, pickup_location_sk,
                           drop_location_sk, payment_sk, status_sk, distance_km, duration_min, wait_min,
                           surge_multiplier, gross_fare, surge_amount, discount, net_fare, tip,
                           platform_commission, driver_earning, driver_rating, customer_rating,
                           source_version, etl_batch_id)
    SELECT * FROM (
        SELECT s.trip_id,
               COALESCE(dd.date_key, -1)                                   AS date_key,
               HOUR(s.request_time) * 100 + MINUTE(s.request_time)         AS time_key,
               COALESCE(c.customer_sk, -1)                                 AS customer_sk,
               COALESCE(d.driver_sk, -1)                                   AS driver_sk,
               COALESCE(pl.location_sk, -1)                                AS pickup_location_sk,
               COALESCE(dl.location_sk, -1)                                AS drop_location_sk,
               COALESCE(pm.payment_sk, -1)                                 AS payment_sk,
               COALESCE(st.status_sk, -1)                                  AS status_sk,
               s.distance_km, s.duration_min, s.wait_min, s.surge_multiplier,
               COALESCE(s.fare_amount, 0) + s.discount                     AS gross_fare,
               ROUND((COALESCE(s.fare_amount, 0) + s.discount)
                     * (1 - 1 / s.surge_multiplier), 2)                    AS surge_amount,
               s.discount,
               COALESCE(s.fare_amount, 0)                                  AS net_fare,
               s.tip,
               ROUND(COALESCE(s.fare_amount, 0) * 0.20, 2)                 AS platform_commission,
               ROUND(COALESCE(s.fare_amount, 0) * 0.80 + s.tip, 2)         AS driver_earning,
               s.driver_rating, s.customer_rating, s.source_version,
               p_batch                                                     AS etl_batch_id
        FROM stg_trip s
        LEFT JOIN dim_date dd           ON dd.full_date = DATE(s.request_time)
        LEFT JOIN dim_customer c        ON c.customer_id = s.customer_id
                                       AND s.request_time >= c.effective_from AND s.request_time < c.effective_to
        LEFT JOIN dim_driver d          ON d.driver_id = s.driver_id
                                       AND s.request_time >= d.effective_from AND s.request_time < d.effective_to
        LEFT JOIN dim_location pl       ON pl.zone_id = s.pickup_zone_id
        LEFT JOIN dim_location dl       ON dl.zone_id = s.drop_zone_id
        LEFT JOIN dim_payment_method pm ON pm.payment_method = s.payment_method
        LEFT JOIN dim_trip_status st    ON st.trip_status = s.status
        WHERE s.dq_status = 'VALID'
    ) AS src
    ON DUPLICATE KEY UPDATE
        customer_sk = src.customer_sk, driver_sk = src.driver_sk,
        pickup_location_sk = src.pickup_location_sk, drop_location_sk = src.drop_location_sk,
        payment_sk = src.payment_sk, status_sk = src.status_sk, distance_km = src.distance_km,
        duration_min = src.duration_min, wait_min = src.wait_min, surge_multiplier = src.surge_multiplier,
        gross_fare = src.gross_fare, surge_amount = src.surge_amount, discount = src.discount,
        net_fare = src.net_fare, tip = src.tip, platform_commission = src.platform_commission,
        driver_earning = src.driver_earning, driver_rating = src.driver_rating,
        customer_rating = src.customer_rating, source_version = src.source_version,
        etl_batch_id = src.etl_batch_id;
END$$

-- ================================================================ AGGREGATE
-- Rebuilds only the days touched by this batch (incremental aggregate refresh).
CREATE PROCEDURE sp_refresh_agg(IN p_batch INT)
BEGIN
    DROP TEMPORARY TABLE IF EXISTS tmp_days;
    CREATE TEMPORARY TABLE tmp_days (date_key INT PRIMARY KEY)
        SELECT DISTINCT date_key FROM fact_trip WHERE etl_batch_id = p_batch;

    DELETE a FROM agg_zone_daily a JOIN tmp_days t ON t.date_key = a.date_key;

    INSERT INTO agg_zone_daily (date_key, location_sk, requests, completed_trips, cancelled_trips,
                                cancellation_pct, net_revenue, surge_revenue, avg_surge, avg_wait_min)
    SELECT f.date_key, f.pickup_location_sk, COUNT(*), SUM(st.is_completed), SUM(st.is_cancelled),
           ROUND(100 * SUM(st.is_cancelled) / COUNT(*), 2),
           SUM(f.net_fare), SUM(f.surge_amount),
           ROUND(AVG(IF(st.is_completed = 1, f.surge_multiplier, NULL)), 2),
           ROUND(AVG(f.wait_min), 2)
    FROM fact_trip f
    JOIN tmp_days t ON t.date_key = f.date_key
    JOIN dim_trip_status st ON st.status_sk = f.status_sk
    GROUP BY f.date_key, f.pickup_location_sk;

    DROP TEMPORARY TABLE tmp_days;
END$$

-- ================================================================ MASTER
CREATE PROCEDURE sp_run_etl()
BEGIN
    DECLARE v_batch, v_extracted, v_rejected, v_ins, v_upd, v_cv, v_dv INT DEFAULT 0;
    DECLARE v_msg TEXT;

    -- any SQL error: undo the whole batch, log it, release the lock
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        GET DIAGNOSTICS CONDITION 1 v_msg = MESSAGE_TEXT;
        ROLLBACK;
        UPDATE etl_batch SET status = 'FAILED', finished_at = NOW(3), message = LEFT(v_msg, 500)
        WHERE batch_id = v_batch;
        DO RELEASE_LOCK('ride_dw_etl');
        SELECT v_batch AS batch_id, 'FAILED' AS status, v_msg AS error_message;
    END;

    SET SESSION sql_safe_updates = 0;   -- bulk UPDATE/DELETE on staging (Workbench turns this on)

    -- only one ETL run at a time (e.g. manual run while the nightly event fires)
    IF GET_LOCK('ride_dw_etl', 0) = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Another ETL run is in progress';
    END IF;

    INSERT INTO etl_batch (started_at, status) VALUES (NOW(3), 'RUNNING');   -- committed on its own
    SET v_batch = LAST_INSERT_ID();

    START TRANSACTION;
        CALL sp_extract(v_batch, v_extracted);
        CALL sp_ensure_dim_date();
        CALL sp_validate(v_batch, v_rejected);
        CALL sp_load_dim_location();
        CALL sp_load_dim_small();
        CALL sp_load_dim_customer(v_batch, v_cv);
        CALL sp_load_dim_driver(v_batch, v_dv);
        CALL sp_load_fact_trip(v_batch, v_ins, v_upd);
        CALL sp_refresh_agg(v_batch);

        UPDATE etl_batch
        SET status = 'SUCCESS', finished_at = NOW(3), trips_extracted = v_extracted,
            trips_rejected = v_rejected, facts_inserted = v_ins, facts_updated = v_upd,
            cust_versions = v_cv, driver_versions = v_dv,
            message = IF(v_extracted = 0, 'No changes in source', 'OK')
        WHERE batch_id = v_batch;
    COMMIT;
    DO RELEASE_LOCK('ride_dw_etl');

    SELECT batch_id, status, trips_extracted, trips_rejected, facts_inserted, facts_updated,
           cust_versions AS new_customer_versions, driver_versions AS new_driver_versions,
           TIMESTAMPDIFF(MICROSECOND, started_at, finished_at) / 1e6 AS seconds
    FROM etl_batch WHERE batch_id = v_batch;
END$$

-- ================================================================ SCHEDULER
-- Nightly incremental load at 02:00. Needs event_scheduler = ON (default in MySQL 8).
CREATE EVENT ev_nightly_etl
ON SCHEDULE EVERY 1 DAY
STARTS (CURRENT_DATE + INTERVAL 1 DAY + INTERVAL 2 HOUR)
ON COMPLETION PRESERVE
ENABLE
COMMENT 'Nightly incremental ETL from ride_oltp into ride_dw'
DO CALL sp_run_etl()$$

DELIMITER ;
