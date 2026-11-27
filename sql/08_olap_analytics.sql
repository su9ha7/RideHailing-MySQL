-- =====================================================================
-- 08_olap_analytics.sql
-- 20 analytical queries on the star schema.
--   A. Classic OLAP operations   : roll-up, drill-down, slice, dice, pivot
--   B. Window-function analytics : rankings, running totals, moving averages, growth
--   C. Customer analytics        : RFM segmentation, cohort retention, Pareto
--   D. Operations analytics      : surge, routes, wait time, anomalies, SCD-2 insight
-- =====================================================================
USE ride_dw;

-- "Today" for recency / churn = the last date that has data in the warehouse
SET @as_of = (SELECT MAX(dd.full_date) FROM fact_trip f JOIN dim_date dd ON dd.date_key = f.date_key);

-- =====================================================================
-- A. OLAP OPERATIONS
-- =====================================================================

-- Q1. ROLL-UP: revenue up the location hierarchy zone -> city -> state -> grand total.
--     GROUPING() marks the subtotal rows produced by WITH ROLLUP.
SELECT IF(GROUPING(l.state) = 1, '** ALL STATES **', l.state)        AS state,
       IF(GROUPING(l.city)  = 1, IF(GROUPING(l.state) = 1, '', '* state total *'), l.city) AS city,
       IF(GROUPING(l.zone_name) = 1, IF(GROUPING(l.city) = 1, '', '- city total -'), l.zone_name) AS zone,
       SUM(st.is_completed)        AS completed_trips,
       SUM(f.net_fare)             AS net_revenue_inr
FROM fact_trip f
JOIN dim_location l     ON l.location_sk = f.pickup_location_sk
JOIN dim_trip_status st ON st.status_sk = f.status_sk
WHERE f.date_key BETWEEN 20260701 AND 20261031
GROUP BY l.state, l.city, l.zone_name WITH ROLLUP;

-- Q2. DRILL-DOWN (step 1): month level, then step 2 (day) and step 3 (hour) for the busiest month.
SELECT dd.yr_month, dd.month_name, COUNT(*) AS requests, SUM(f.net_fare) AS net_revenue_inr
FROM fact_trip f JOIN dim_date dd ON dd.date_key = f.date_key
GROUP BY dd.yr_month, dd.month_name ORDER BY dd.yr_month;

-- Q3. DRILL-DOWN (step 2 + 3): October 2026 by day part and hour -> where the peaks really are.
SELECT tm.day_part, tm.hour_label, COUNT(*) AS requests,
       ROUND(AVG(f.surge_multiplier), 2) AS avg_surge,
       SUM(f.net_fare) AS net_revenue_inr
FROM fact_trip f
JOIN dim_date dd ON dd.date_key = f.date_key
JOIN dim_time tm ON tm.time_key = f.time_key
WHERE dd.yr_month = '2026-10'
GROUP BY tm.day_part, tm.hour_24, tm.hour_label
ORDER BY tm.hour_24;

-- Q4. SLICE: one value of one dimension (Hyderabad only) -> revenue by payment method.
SELECT pm.payment_method, pm.method_category,
       COUNT(*) AS paid_trips,
       SUM(f.net_fare + f.tip) AS amount_collected_inr,
       ROUND(100 * SUM(f.net_fare + f.tip) / SUM(SUM(f.net_fare + f.tip)) OVER (), 1) AS share_pct
FROM fact_trip f
JOIN dim_payment_method pm ON pm.payment_sk = f.payment_sk
JOIN dim_location l        ON l.location_sk = f.pickup_location_sk
WHERE l.city = 'Hyderabad' AND pm.payment_sk <> -1
GROUP BY pm.payment_method, pm.method_category
ORDER BY amount_collected_inr DESC;

-- Q5. DICE: several dimensions at once -> premium cars (SUV/Sedan), IT hubs, evening peak, weekdays.
SELECT l.city, l.zone_name, d.vehicle_type,
       COUNT(*) AS trips, ROUND(AVG(f.distance_km), 1) AS avg_km,
       ROUND(AVG(f.net_fare), 2) AS avg_fare_inr, ROUND(AVG(f.surge_multiplier), 2) AS avg_surge
FROM fact_trip f
JOIN dim_driver d       ON d.driver_sk = f.driver_sk
JOIN dim_location l     ON l.location_sk = f.pickup_location_sk
JOIN dim_time tm        ON tm.time_key = f.time_key
JOIN dim_date dd        ON dd.date_key = f.date_key
JOIN dim_trip_status st ON st.status_sk = f.status_sk
WHERE d.vehicle_type IN ('SUV', 'Sedan') AND l.area_type = 'IT Hub'
  AND tm.day_part = 'Evening Peak' AND dd.is_weekend = 0 AND st.is_completed = 1
GROUP BY l.city, l.zone_name, d.vehicle_type
ORDER BY trips DESC;

-- Q6. PIVOT: cancellation % per city (rows) x day part (columns) with conditional aggregation.
SELECT l.city,
       ROUND(100 * SUM(IF(tm.day_part = 'Early Morning', st.is_cancelled, 0)) / NULLIF(SUM(tm.day_part = 'Early Morning'), 0), 1) AS early_morning,
       ROUND(100 * SUM(IF(tm.day_part = 'Morning Peak',  st.is_cancelled, 0)) / NULLIF(SUM(tm.day_part = 'Morning Peak'), 0), 1)  AS morning_peak,
       ROUND(100 * SUM(IF(tm.day_part = 'Daytime',       st.is_cancelled, 0)) / NULLIF(SUM(tm.day_part = 'Daytime'), 0), 1)       AS daytime,
       ROUND(100 * SUM(IF(tm.day_part = 'Evening Peak',  st.is_cancelled, 0)) / NULLIF(SUM(tm.day_part = 'Evening Peak'), 0), 1)  AS evening_peak,
       ROUND(100 * SUM(IF(tm.day_part IN ('Night', 'Late Night'), st.is_cancelled, 0))
             / NULLIF(SUM(tm.day_part IN ('Night', 'Late Night')), 0), 1)                                                         AS night,
       ROUND(100 * SUM(st.is_cancelled) / COUNT(*), 1)                                                                            AS overall
FROM fact_trip f
JOIN dim_location l     ON l.location_sk = f.pickup_location_sk
JOIN dim_time tm        ON tm.time_key = f.time_key
JOIN dim_trip_status st ON st.status_sk = f.status_sk
GROUP BY l.city
ORDER BY overall DESC;

-- Q7. CUBE-style subtotals: state x vehicle type with every combination of subtotals.
--     MySQL has no CUBE, so two ROLLUPs are combined with UNION.
SELECT state, vehicle_type, revenue_inr FROM (
    SELECT IF(GROUPING(l.state) = 1, 'ALL', l.state) AS state,
           IF(GROUPING(d.vehicle_type) = 1, 'ALL', d.vehicle_type) AS vehicle_type,
           SUM(f.net_fare) AS revenue_inr
    FROM fact_trip f JOIN dim_location l ON l.location_sk = f.pickup_location_sk
                     JOIN dim_driver d ON d.driver_sk = f.driver_sk
    GROUP BY l.state, d.vehicle_type WITH ROLLUP
    UNION
    SELECT 'ALL', d.vehicle_type, SUM(f.net_fare)
    FROM fact_trip f JOIN dim_driver d ON d.driver_sk = f.driver_sk
    GROUP BY d.vehicle_type
) cube_result
ORDER BY state = 'ALL', state, vehicle_type = 'ALL', revenue_inr DESC;

-- =====================================================================
-- B. WINDOW FUNCTIONS
-- =====================================================================

-- Q8. DRIVER LEADERBOARD per city: RANK by earnings, quartile with NTILE, rating percentile.
WITH drv AS (
    SELECT d.driver_id, MAX(d.full_name) AS driver_name, MAX(l.city) AS city,
           SUM(st.is_completed) AS trips, SUM(f.driver_earning) AS earnings,
           ROUND(AVG(f.driver_rating), 2) AS avg_rating
    FROM fact_trip f
    JOIN dim_driver d       ON d.driver_sk = f.driver_sk
    JOIN dim_location l     ON l.location_sk = f.pickup_location_sk
    JOIN dim_trip_status st ON st.status_sk = f.status_sk
    GROUP BY d.driver_id
)
SELECT * FROM (
    SELECT city, driver_name, trips, earnings, avg_rating,
           RANK()  OVER (PARTITION BY city ORDER BY earnings DESC)   AS earnings_rank,
           NTILE(4) OVER (PARTITION BY city ORDER BY earnings DESC)  AS earnings_quartile,
           ROUND(PERCENT_RANK() OVER (ORDER BY avg_rating), 2)       AS rating_percentile
    FROM drv
) ranked
WHERE earnings_rank <= 3
ORDER BY city, earnings_rank;

-- Q9. RUNNING TOTAL + 7-DAY MOVING AVERAGE of daily revenue (window frames).
SELECT dd.full_date, dd.day_name,
       SUM(a.net_revenue) AS daily_revenue_inr,
       SUM(SUM(a.net_revenue)) OVER (PARTITION BY dd.yr_month ORDER BY dd.full_date) AS month_to_date_inr,
       ROUND(AVG(SUM(a.net_revenue)) OVER (ORDER BY dd.full_date
             ROWS BETWEEN 6 PRECEDING AND CURRENT ROW), 0)                        AS moving_avg_7d_inr
FROM agg_zone_daily a JOIN dim_date dd ON dd.date_key = a.date_key
WHERE dd.full_date BETWEEN '2026-10-01' AND '2026-10-31'
GROUP BY dd.full_date, dd.day_name, dd.yr_month
ORDER BY dd.full_date;

-- Q10. MONTH-OVER-MONTH GROWTH per city with LAG().
WITH m AS (
    SELECT l.city, dd.yr_month, SUM(f.net_fare) AS revenue
    FROM fact_trip f JOIN dim_date dd ON dd.date_key = f.date_key
                     JOIN dim_location l ON l.location_sk = f.pickup_location_sk
    WHERE dd.yr_month BETWEEN '2026-07' AND '2026-10'
    GROUP BY l.city, dd.yr_month
)
SELECT city, yr_month, revenue AS revenue_inr,
       LAG(revenue) OVER (PARTITION BY city ORDER BY yr_month) AS prev_month_inr,
       ROUND(100 * (revenue / LAG(revenue) OVER (PARTITION BY city ORDER BY yr_month) - 1), 1) AS mom_growth_pct
FROM m ORDER BY city, yr_month;

-- Q11. HOLIDAY EFFECT: demand and surge on holidays vs normal weekdays vs weekends.
SELECT CASE WHEN dd.is_holiday = 1 THEN 'Holiday'
            WHEN dd.is_weekend = 1 THEN 'Weekend'
            ELSE 'Working day' END                       AS day_type,
       COUNT(DISTINCT dd.date_key)                       AS days,
       ROUND(COUNT(*) / COUNT(DISTINCT dd.date_key), 0)  AS requests_per_day,
       ROUND(AVG(f.surge_multiplier), 2)                 AS avg_surge,
       ROUND(SUM(f.net_fare) / COUNT(DISTINCT dd.date_key), 0) AS revenue_per_day_inr
FROM fact_trip f JOIN dim_date dd ON dd.date_key = f.date_key
GROUP BY day_type ORDER BY revenue_per_day_inr DESC;

-- =====================================================================
-- C. CUSTOMER ANALYTICS
-- =====================================================================

-- Q12. RFM SEGMENTATION (Recency, Frequency, Monetary) scored 1-5 with NTILE.
WITH base AS (
    SELECT c.customer_id,
           DATEDIFF(@as_of, MAX(dd.full_date)) AS recency_days,
           COUNT(*)            AS frequency,
           SUM(f.net_fare)     AS monetary
    FROM fact_trip f
    JOIN dim_customer c     ON c.customer_sk = f.customer_sk
    JOIN dim_date dd        ON dd.date_key = f.date_key
    JOIN dim_trip_status st ON st.status_sk = f.status_sk
    WHERE st.is_completed = 1
    GROUP BY c.customer_id
), scored AS (
    SELECT customer_id, recency_days, frequency, monetary,
           NTILE(5) OVER (ORDER BY recency_days DESC) AS r,
           NTILE(5) OVER (ORDER BY frequency)         AS f,
           NTILE(5) OVER (ORDER BY monetary)          AS m
    FROM base
)
SELECT CASE WHEN r >= 4 AND f >= 4 AND m >= 4 THEN '1 Champions'
            WHEN r >= 3 AND f >= 3              THEN '2 Loyal'
            WHEN r >= 4 AND f <= 2              THEN '3 New / promising'
            WHEN r <= 2 AND f >= 3              THEN '4 At risk'
            ELSE '5 Hibernating' END            AS segment,
       COUNT(*)                                 AS customers,
       ROUND(AVG(recency_days), 1)              AS avg_recency_days,
       ROUND(AVG(frequency), 1)                 AS avg_trips,
       ROUND(SUM(monetary), 0)                  AS revenue_inr,
       ROUND(100 * SUM(monetary) / SUM(SUM(monetary)) OVER (), 1) AS revenue_share_pct
FROM scored GROUP BY segment ORDER BY segment;

-- Q13. COHORT RETENTION: customers grouped by the month of their FIRST ride;
--      what % of each cohort was still riding 1, 2, 3 months later?
WITH first_ride AS (
    SELECT c.customer_id, MIN(dd.full_date) AS first_date
    FROM fact_trip f JOIN dim_customer c ON c.customer_sk = f.customer_sk
                     JOIN dim_date dd ON dd.date_key = f.date_key
    GROUP BY c.customer_id
), activity AS (
    SELECT DISTINCT c.customer_id,
           PERIOD_DIFF(DATE_FORMAT(dd.full_date, '%Y%m'), DATE_FORMAT(fr.first_date, '%Y%m')) AS month_no,
           DATE_FORMAT(fr.first_date, '%Y-%m') AS cohort
    FROM fact_trip f JOIN dim_customer c ON c.customer_sk = f.customer_sk
                     JOIN dim_date dd ON dd.date_key = f.date_key
                     JOIN first_ride fr ON fr.customer_id = c.customer_id
)
-- A month is only reported once it is complete (data runs to @as_of), otherwise NULL.
SELECT cohort,
       SUM(month_no = 0) AS cohort_size,
       IF(PERIOD_ADD(REPLACE(cohort, '-', ''), 1) >= DATE_FORMAT(@as_of, '%Y%m'), NULL,
          ROUND(100 * SUM(month_no = 1) / SUM(month_no = 0), 1)) AS m1_retained_pct,
       IF(PERIOD_ADD(REPLACE(cohort, '-', ''), 2) >= DATE_FORMAT(@as_of, '%Y%m'), NULL,
          ROUND(100 * SUM(month_no = 2) / SUM(month_no = 0), 1)) AS m2_retained_pct,
       IF(PERIOD_ADD(REPLACE(cohort, '-', ''), 3) >= DATE_FORMAT(@as_of, '%Y%m'), NULL,
          ROUND(100 * SUM(month_no = 3) / SUM(month_no = 0), 1)) AS m3_retained_pct
FROM activity
WHERE cohort <= '2026-10'
GROUP BY cohort ORDER BY cohort;

-- Q14. PARETO: what share of revenue comes from the top 20% of customers?
WITH spend AS (
    SELECT c.customer_id, SUM(f.net_fare) AS revenue
    FROM fact_trip f JOIN dim_customer c ON c.customer_sk = f.customer_sk
    GROUP BY c.customer_id
), ranked AS (
    SELECT revenue, CUME_DIST() OVER (ORDER BY revenue DESC) AS top_fraction FROM spend
)
SELECT CASE WHEN top_fraction <= 0.2 THEN 'Top 20% of customers' ELSE 'Other 80%' END AS customer_group,
       COUNT(*) AS customers,
       ROUND(SUM(revenue), 0) AS revenue_inr,
       ROUND(100 * SUM(revenue) / SUM(SUM(revenue)) OVER (), 1) AS revenue_share_pct
FROM ranked GROUP BY customer_group;

-- Q15. CHURN RISK: high-value customers who have not ridden for 21+ days.
SELECT customer_id, full_name, current_tier, home_city, completed_trips, lifetime_spend,
       last_trip_date, DATEDIFF(@as_of, last_trip_date) AS days_inactive
FROM vw_customer_360
WHERE completed_trips >= 15 AND DATEDIFF(@as_of, last_trip_date) >= 21
ORDER BY lifetime_spend DESC LIMIT 10;

-- =====================================================================
-- D. OPERATIONS ANALYTICS
-- =====================================================================

-- Q16. SURGE CONTRIBUTION: how much of the revenue is surge, per city and day part.
SELECT l.city, tm.day_part,
       SUM(f.net_fare) AS revenue_inr,
       SUM(f.surge_amount) AS surge_component_inr,
       ROUND(100 * SUM(f.surge_amount) / NULLIF(SUM(f.gross_fare), 0), 1) AS surge_share_pct
FROM fact_trip f
JOIN dim_location l ON l.location_sk = f.pickup_location_sk
JOIN dim_time tm    ON tm.time_key = f.time_key
GROUP BY l.city, tm.day_part
HAVING surge_share_pct > 10
ORDER BY surge_share_pct DESC;

-- Q17. TOP 3 ROUTES per city (pickup -> drop) with ROW_NUMBER().
SELECT city, route, trips, avg_km, avg_fare_inr FROM (
    SELECT pl.city, CONCAT(pl.zone_name, ' -> ', dl.zone_name) AS route,
           COUNT(*) AS trips, ROUND(AVG(f.distance_km), 1) AS avg_km,
           ROUND(AVG(f.net_fare), 0) AS avg_fare_inr,
           ROW_NUMBER() OVER (PARTITION BY pl.city ORDER BY COUNT(*) DESC) AS rn
    FROM fact_trip f
    JOIN dim_location pl ON pl.location_sk = f.pickup_location_sk
    JOIN dim_location dl ON dl.location_sk = f.drop_location_sk
    JOIN dim_trip_status st ON st.status_sk = f.status_sk
    WHERE st.is_completed = 1
    GROUP BY pl.city, pl.zone_name, dl.zone_name
) r WHERE rn <= 3 ORDER BY city, rn;

-- Q18. WAIT TIME vs CANCELLATION: do longer waits cause more cancellations?
SELECT CASE WHEN f.wait_min <= 3 THEN '0-3 min'
            WHEN f.wait_min <= 6 THEN '4-6 min'
            WHEN f.wait_min <= 10 THEN '7-10 min'
            ELSE '11+ min' END AS wait_band,
       COUNT(*) AS requests,
       ROUND(100 * SUM(st.cancelled_by = 'Customer') / COUNT(*), 1) AS customer_cancel_pct,
       ROUND(100 * SUM(st.is_cancelled) / COUNT(*), 1) AS any_cancel_pct
FROM fact_trip f JOIN dim_trip_status st ON st.status_sk = f.status_sk
GROUP BY wait_band ORDER BY MIN(f.wait_min);

-- Q19. FARE ANOMALIES: completed trips whose fare-per-km is > 3 standard deviations
--      from the mean of their vehicle type (z-score with window AVG / STDDEV).
SELECT * FROM (
    SELECT f.trip_id, d.vehicle_type, f.distance_km, f.net_fare,
           ROUND(f.net_fare / f.distance_km, 2) AS fare_per_km,
           ROUND((f.net_fare / f.distance_km - AVG(f.net_fare / f.distance_km) OVER w)
                 / STDDEV_POP(f.net_fare / f.distance_km) OVER w, 2) AS z_score
    FROM fact_trip f
    JOIN dim_driver d       ON d.driver_sk = f.driver_sk
    JOIN dim_trip_status st ON st.status_sk = f.status_sk
    WHERE st.is_completed = 1 AND f.distance_km >= 4      -- below 4 km the minimum fare distorts fare/km
    WINDOW w AS (PARTITION BY d.vehicle_type)
) z WHERE ABS(z_score) > 3 ORDER BY ABS(z_score) DESC LIMIT 10;

-- Q20. SCD-2 INSIGHT: revenue by the tier the customer had AT TRIP TIME vs their tier TODAY.
--      Only possible because dim_customer keeps history.
SELECT hist.membership_tier AS tier_at_trip_time,
       cur.membership_tier  AS tier_today,
       COUNT(*)             AS trips,
       SUM(f.net_fare)      AS revenue_inr,
       ROUND(AVG(f.discount), 2) AS avg_discount_inr
FROM fact_trip f
JOIN dim_customer hist ON hist.customer_sk = f.customer_sk
JOIN dim_customer cur  ON cur.customer_id = hist.customer_id AND cur.is_current = 1
WHERE hist.customer_id IN (SELECT customer_id FROM dim_customer GROUP BY customer_id HAVING COUNT(*) > 1)
GROUP BY hist.membership_tier, cur.membership_tier;
