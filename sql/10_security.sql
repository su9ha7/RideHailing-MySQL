-- =====================================================================
-- 10_security.sql
-- Role-based access control (least privilege) + PII masking.
--
--   role            can do                                          used by
--   etl_engineer    read OLTP, write DW, run the ETL procedures     nightly job / data engineers
--   bi_analyst      read the DW reporting views only                analysts, dashboards
--   support_agent   read customers in OLTP with phone/email masked  customer-support staff
--
-- Change the demo passwords before using this anywhere real.
-- =====================================================================

-- Masked view of customer PII for support staff (lives in the OLTP db)
CREATE OR REPLACE SQL SECURITY DEFINER VIEW ride_oltp.vw_customer_masked AS
SELECT c.customer_id, c.full_name,
       ride_dw.fn_mask_phone(c.phone)                                  AS phone_masked,
       CONCAT(LEFT(c.email, 2), '****', SUBSTRING(c.email, LOCATE('@', c.email))) AS email_masked,
       c.membership_tier, z.city, c.signup_date
FROM ride_oltp.customer c JOIN ride_oltp.city_zone z ON z.zone_id = c.home_zone_id;

DROP ROLE IF EXISTS etl_engineer, bi_analyst, support_agent;
CREATE ROLE etl_engineer, bi_analyst, support_agent;

-- ETL engineer: full control of the warehouse, read-only on the source
GRANT SELECT ON ride_oltp.* TO etl_engineer;
GRANT SELECT, INSERT, UPDATE, DELETE, CREATE TEMPORARY TABLES, EXECUTE ON ride_dw.* TO etl_engineer;

-- BI analyst: only the curated reporting views + dimensions, no staging / control / PII
GRANT SELECT ON ride_dw.vw_trip_detail       TO bi_analyst;
GRANT SELECT ON ride_dw.vw_driver_scorecard  TO bi_analyst;
GRANT SELECT ON ride_dw.vw_zone_daily        TO bi_analyst;
GRANT SELECT ON ride_dw.vw_customer_360      TO bi_analyst;
GRANT SELECT ON ride_dw.fact_trip            TO bi_analyst;
GRANT SELECT ON ride_dw.agg_zone_daily       TO bi_analyst;
GRANT SELECT ON ride_dw.dim_date             TO bi_analyst;
GRANT SELECT ON ride_dw.dim_time             TO bi_analyst;
GRANT SELECT ON ride_dw.dim_location         TO bi_analyst;
GRANT SELECT ON ride_dw.dim_customer         TO bi_analyst;
GRANT SELECT ON ride_dw.dim_driver           TO bi_analyst;
GRANT SELECT ON ride_dw.dim_payment_method   TO bi_analyst;
GRANT SELECT ON ride_dw.dim_trip_status      TO bi_analyst;
GRANT EXECUTE ON FUNCTION ride_dw.fn_experience_band TO bi_analyst;

-- Support agent: masked customer view only
GRANT SELECT ON ride_oltp.vw_customer_masked TO support_agent;

-- Demo users (one per role)
DROP USER IF EXISTS 'etl_user'@'localhost', 'analyst_user'@'localhost', 'support_user'@'localhost';
CREATE USER 'etl_user'@'localhost'     IDENTIFIED BY 'Etl#Demo2026'     DEFAULT ROLE etl_engineer;
CREATE USER 'analyst_user'@'localhost' IDENTIFIED BY 'Analyst#Demo2026' DEFAULT ROLE bi_analyst;
CREATE USER 'support_user'@'localhost' IDENTIFIED BY 'Support#Demo2026' DEFAULT ROLE support_agent
    PASSWORD EXPIRE INTERVAL 90 DAY FAILED_LOGIN_ATTEMPTS 5 PASSWORD_LOCK_TIME 1;

SHOW GRANTS FOR bi_analyst;
SHOW GRANTS FOR support_agent;

-- What support staff see:
SELECT * FROM ride_oltp.vw_customer_masked LIMIT 5;

-- Try it yourself:
--   mysql -u analyst_user -p'Analyst#Demo2026' -e "SELECT * FROM ride_dw.vw_zone_daily LIMIT 3"   -- works
--   mysql -u analyst_user -p'Analyst#Demo2026' -e "SELECT * FROM ride_dw.stg_trip"                -- ERROR 1142 denied
--   mysql -u support_user -p'Support#Demo2026' -e "SELECT phone FROM ride_oltp.customer"          -- ERROR 1142 denied
