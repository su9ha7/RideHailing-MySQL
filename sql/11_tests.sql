-- =====================================================================
-- 11_tests.sql
-- Automated test suite: 15 checks that the warehouse is complete and
-- correct. CALL sp_run_tests() prints PASS / FAIL for each one.
-- =====================================================================
USE ride_dw;
DROP PROCEDURE IF EXISTS sp_run_tests;

DELIMITER $$
CREATE PROCEDURE sp_run_tests()
BEGIN
    DROP TEMPORARY TABLE IF EXISTS test_result;
    CREATE TEMPORARY TABLE test_result (
        test_id  CHAR(3), area VARCHAR(20), test_name VARCHAR(80), result CHAR(4), detail VARCHAR(120)
    );

    -- ------------------------------------------------------------ completeness
    INSERT INTO test_result
    SELECT 'T01', 'Completeness', 'Every source trip is either in the fact table or rejected',
           IF(src = fact + rej, 'PASS', 'FAIL'),
           CONCAT('source=', src, ' fact=', fact, ' still_rejected=', rej)
    FROM (SELECT (SELECT COUNT(*) FROM ride_oltp.trip) AS src,
                 (SELECT COUNT(*) FROM fact_trip) AS fact,
                 (SELECT COUNT(DISTINCT r.source_id) FROM etl_reject r
                   WHERE NOT EXISTS (SELECT 1 FROM fact_trip f WHERE f.trip_id = r.source_id)) AS rej) x;

    INSERT INTO test_result
    SELECT 'T02', 'Completeness', 'Fact revenue equals source revenue for loaded trips',
           IF(ABS(src - fact) < 0.01, 'PASS', 'FAIL'), CONCAT('source=', src, ' fact=', fact)
    FROM (SELECT (SELECT SUM(COALESCE(t.fare_amount, 0)) FROM ride_oltp.trip t
                   WHERE EXISTS (SELECT 1 FROM fact_trip f WHERE f.trip_id = t.trip_id)) AS src,
                 (SELECT SUM(net_fare) FROM fact_trip) AS fact) x;

    INSERT INTO test_result
    SELECT 'T03', 'Completeness', 'Every customer and driver in the source has a current version',
           IF(missing = 0, 'PASS', 'FAIL'), CONCAT('missing=', missing)
    FROM (SELECT (SELECT COUNT(*) FROM ride_oltp.customer c WHERE NOT EXISTS
                    (SELECT 1 FROM dim_customer d WHERE d.customer_id = c.customer_id AND d.is_current = 1))
               + (SELECT COUNT(*) FROM ride_oltp.driver r WHERE NOT EXISTS
                    (SELECT 1 FROM dim_driver d WHERE d.driver_id = r.driver_id AND d.is_current = 1)) AS missing) x;

    -- ------------------------------------------------------------ integrity
    INSERT INTO test_result
    SELECT 'T04', 'Integrity', 'No duplicate trips in the fact table',
           IF(COUNT(*) = 0, 'PASS', 'FAIL'), CONCAT('duplicates=', COUNT(*))
    FROM (SELECT trip_id FROM fact_trip GROUP BY trip_id HAVING COUNT(*) > 1) d;

    INSERT INTO test_result
    SELECT 'T05', 'Integrity', 'No orphan surrogate keys (fact has no FKs, so check them)',
           IF(orphans = 0, 'PASS', 'FAIL'), CONCAT('orphans=', orphans)
    FROM (SELECT COUNT(*) AS orphans FROM fact_trip f
          WHERE NOT EXISTS (SELECT 1 FROM dim_date x WHERE x.date_key = f.date_key)
             OR NOT EXISTS (SELECT 1 FROM dim_time x WHERE x.time_key = f.time_key)
             OR NOT EXISTS (SELECT 1 FROM dim_customer x WHERE x.customer_sk = f.customer_sk)
             OR NOT EXISTS (SELECT 1 FROM dim_driver x WHERE x.driver_sk = f.driver_sk)
             OR NOT EXISTS (SELECT 1 FROM dim_location x WHERE x.location_sk = f.pickup_location_sk)
             OR NOT EXISTS (SELECT 1 FROM dim_location x WHERE x.location_sk = f.drop_location_sk)
             OR NOT EXISTS (SELECT 1 FROM dim_payment_method x WHERE x.payment_sk = f.payment_sk)
             OR NOT EXISTS (SELECT 1 FROM dim_trip_status x WHERE x.status_sk = f.status_sk)) x;

    INSERT INTO test_result
    SELECT 'T06', 'Integrity', 'No fact row fell back to an Unknown (-1) member',
           IF(n = 0, 'PASS', 'FAIL'), CONCAT('rows=', n)
    FROM (SELECT COUNT(*) AS n FROM fact_trip
          WHERE -1 IN (date_key, customer_sk, driver_sk, pickup_location_sk, drop_location_sk, status_sk)) x;

    INSERT INTO test_result
    SELECT 'T07', 'Integrity', 'Only completed or no-show trips have a payment',
           IF(n = 0, 'PASS', 'FAIL'), CONCAT('violations=', n)
    FROM (SELECT COUNT(*) AS n FROM fact_trip f JOIN dim_trip_status s ON s.status_sk = f.status_sk
          WHERE (f.payment_sk = -1) = (s.trip_status IN ('Completed', 'No-Show'))) x;

    -- ------------------------------------------------------------ SCD type 2
    INSERT INTO test_result
    SELECT 'T08', 'SCD-2', 'Exactly one current version per customer and per driver',
           IF(bad = 0, 'PASS', 'FAIL'), CONCAT('violations=', bad)
    FROM (SELECT (SELECT COUNT(*) FROM (SELECT customer_id FROM dim_customer WHERE customer_id > 0
                   GROUP BY customer_id HAVING SUM(is_current) <> 1) a)
               + (SELECT COUNT(*) FROM (SELECT driver_id FROM dim_driver WHERE driver_id > 0
                   GROUP BY driver_id HAVING SUM(is_current) <> 1) b) AS bad) x;

    INSERT INTO test_result
    SELECT 'T09', 'SCD-2', 'Version ranges have no gaps and no overlaps',
           IF(COUNT(*) = 0, 'PASS', 'FAIL'), CONCAT('broken_links=', COUNT(*))
    FROM (SELECT effective_to, LEAD(effective_from) OVER (PARTITION BY customer_id ORDER BY version_no) AS nxt
          FROM dim_customer
          UNION ALL
          SELECT effective_to, LEAD(effective_from) OVER (PARTITION BY driver_id ORDER BY version_no)
          FROM dim_driver) v
    WHERE nxt IS NOT NULL AND nxt <> effective_to;

    INSERT INTO test_result
    SELECT 'T10', 'SCD-2', 'Each trip points to the version valid at request time',
           IF(COUNT(*) = 0, 'PASS', 'FAIL'), CONCAT('wrong_version=', COUNT(*))
    FROM fact_trip f
    JOIN ride_oltp.trip t ON t.trip_id = f.trip_id
    JOIN dim_customer c   ON c.customer_sk = f.customer_sk
    JOIN dim_driver d     ON d.driver_sk = f.driver_sk
    WHERE NOT (t.request_time >= c.effective_from AND t.request_time < c.effective_to)
       OR NOT (t.request_time >= d.effective_from AND t.request_time < d.effective_to);

    -- ------------------------------------------------------------ business rules
    INSERT INTO test_result
    SELECT 'T11', 'Business rule', 'Commission + driver earning = net fare + tip',
           IF(COUNT(*) = 0, 'PASS', 'FAIL'), CONCAT('mismatches=', COUNT(*))
    FROM fact_trip WHERE ABS(platform_commission + driver_earning - net_fare - tip) > 0.02;

    INSERT INTO test_result
    SELECT 'T12', 'Business rule', 'Loaded ratings are within 1..5 (soft DQ rule applied)',
           IF(COUNT(*) = 0, 'PASS', 'FAIL'), CONCAT('bad_ratings=', COUNT(*))
    FROM fact_trip WHERE driver_rating NOT BETWEEN 1 AND 5 OR customer_rating NOT BETWEEN 1 AND 5;

    INSERT INTO test_result
    SELECT 'T13', 'Business rule', 'No completed trip with zero/negative distance in the fact table',
           IF(COUNT(*) = 0, 'PASS', 'FAIL'), CONCAT('rows=', COUNT(*))
    FROM fact_trip f JOIN dim_trip_status s ON s.status_sk = f.status_sk
    WHERE s.is_completed = 1 AND (f.distance_km IS NULL OR f.distance_km <= 0);

    -- ------------------------------------------------------------ aggregates & ETL health
    INSERT INTO test_result
    SELECT 'T14', 'Aggregate', 'agg_zone_daily matches fact_trip for every day and zone',
           IF(COUNT(*) = 0, 'PASS', 'FAIL'), CONCAT('mismatched_cells=', COUNT(*))
    FROM (SELECT date_key, pickup_location_sk, COUNT(*) AS n, SUM(net_fare) AS rev
          FROM fact_trip GROUP BY date_key, pickup_location_sk) f
    LEFT JOIN agg_zone_daily a ON a.date_key = f.date_key AND a.location_sk = f.pickup_location_sk
    WHERE a.date_key IS NULL OR a.requests <> f.n OR ABS(a.net_revenue - f.rev) > 0.01;

    INSERT INTO test_result
    SELECT 'T15', 'ETL health', 'Last ETL batch succeeded and watermarks are current',
           IF(st = 'SUCCESS' AND wm >= src, 'PASS', 'FAIL'),
           CONCAT('last_batch=', st, ' trip_watermark=', wm)
    FROM (SELECT (SELECT status FROM etl_batch ORDER BY batch_id DESC LIMIT 1) AS st,
                 (SELECT watermark_ts FROM etl_watermark WHERE source_table = 'trip') AS wm,
                 (SELECT MAX(updated_at) FROM ride_oltp.trip) AS src) x;

    SELECT test_id, area, test_name, result, detail FROM test_result ORDER BY test_id;
    SELECT SUM(result = 'PASS') AS passed, SUM(result = 'FAIL') AS failed, COUNT(*) AS total FROM test_result;
END$$
DELIMITER ;

CALL sp_run_tests();
