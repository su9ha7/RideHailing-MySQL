-- =====================================================================
-- 03_dw_schema.sql
-- Ride-hailing in Telangana & Andhra Pradesh: Hyderabad, Warangal,
-- Visakhapatnam, Vijayawada, Tirupati.
-- Data warehouse (ride_dw): star schema + staging + ETL control tables.
--
--   Dimensions : dim_date, dim_time, dim_customer (SCD-2), dim_driver (SCD-2),
--                dim_location, dim_payment_method, dim_trip_status
--   Facts      : fact_trip (grain = one trip request, partitioned by quarter)
--                agg_zone_daily (pre-aggregated summary fact)
--   Staging    : stg_trip, stg_customer, stg_driver
--   Control    : etl_batch, etl_watermark, etl_reject
--
-- Every dimension has an "Unknown" member with key -1 so a fact row is
-- never lost because a lookup failed.
-- =====================================================================
DROP DATABASE IF EXISTS ride_dw;
CREATE DATABASE ride_dw CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
USE ride_dw;

-- ================================================================ REFERENCE
-- Telangana / Andhra Pradesh holidays (2026) used by dim_date.
CREATE TABLE ref_holiday (
    holiday_date  DATE PRIMARY KEY,
    holiday_name  VARCHAR(40) NOT NULL,
    applies_to    ENUM('Both','Telangana','Andhra Pradesh') NOT NULL DEFAULT 'Both'
);
INSERT INTO ref_holiday VALUES
 ('2026-01-14','Sankranti','Both'), ('2026-01-26','Republic Day','Both'), ('2026-03-03','Holi','Both'),
 ('2026-08-15','Independence Day','Both'), ('2026-09-14','Vinayaka Chavithi','Both'),
 ('2026-10-02','Gandhi Jayanti','Both'), ('2026-10-11','Bathukamma (first day)','Telangana'),
 ('2026-10-20','Vijayadasami (Dasara)','Both'), ('2026-11-08','Deepavali','Both'),
 ('2026-12-25','Christmas','Both');

-- ================================================================ DIMENSIONS
CREATE TABLE dim_date (
    date_key       INT PRIMARY KEY,               -- yyyymmdd (smart key)
    full_date      DATE NOT NULL UNIQUE,
    day_of_month   TINYINT NOT NULL,
    day_name       VARCHAR(9) NOT NULL,
    day_of_week    TINYINT NOT NULL,              -- 1 = Monday
    week_of_year   TINYINT NOT NULL,
    month_num      TINYINT NOT NULL,
    month_name     VARCHAR(9) NOT NULL,
    quarter_num    TINYINT NOT NULL,
    year_num       SMALLINT NOT NULL,
    yr_month       CHAR(7) NOT NULL,              -- '2026-10'
    is_weekend     TINYINT(1) NOT NULL,
    is_holiday     TINYINT(1) NOT NULL DEFAULT 0,
    holiday_name   VARCHAR(40) NULL,
    INDEX ix_date_ym (year_num, month_num)
);

CREATE TABLE dim_time (
    time_key     SMALLINT PRIMARY KEY,            -- hhmm, e.g. 1835
    hour_24      TINYINT NOT NULL,
    minute_num   TINYINT NOT NULL,
    hour_label   CHAR(5) NOT NULL,                -- '18:00'
    am_pm        CHAR(2) NOT NULL,
    day_part     VARCHAR(15) NOT NULL,            -- Night / Morning Peak / ...
    is_peak      TINYINT(1) NOT NULL
);

CREATE TABLE dim_location (                       -- SCD Type 1 (overwrite)
    location_sk  INT AUTO_INCREMENT PRIMARY KEY,
    zone_id      INT NOT NULL UNIQUE,             -- natural key
    zone_name    VARCHAR(50) NOT NULL,
    area_type    VARCHAR(15) NOT NULL,
    city         VARCHAR(30) NOT NULL,            -- hierarchy: zone -> city -> state
    state        VARCHAR(20) NOT NULL,
    INDEX ix_loc_hier (state, city)
);

CREATE TABLE dim_customer (                       -- SCD Type 2 (history)
    customer_sk      INT AUTO_INCREMENT PRIMARY KEY,
    customer_id      INT NOT NULL,                -- natural key
    full_name        VARCHAR(80) NOT NULL,
    gender           CHAR(1) NOT NULL,
    signup_date      DATE NULL,
    signup_month     CHAR(7) NULL,                -- cohort
    membership_tier  VARCHAR(10) NOT NULL,        -- tracked (type 2)
    home_zone        VARCHAR(50) NOT NULL,        -- tracked (type 2)
    home_city        VARCHAR(30) NOT NULL,
    row_hash         CHAR(32) NOT NULL,           -- MD5 of tracked columns
    effective_from   DATETIME NOT NULL,
    effective_to     DATETIME NOT NULL DEFAULT '9999-12-31 00:00:00',
    is_current       TINYINT(1) NOT NULL DEFAULT 1,
    version_no       SMALLINT NOT NULL DEFAULT 1,
    INDEX ix_cust_nk (customer_id, is_current),
    INDEX ix_cust_range (customer_id, effective_from, effective_to)
);

CREATE TABLE dim_driver (                         -- SCD Type 2 (history)
    driver_sk        INT AUTO_INCREMENT PRIMARY KEY,
    driver_id        INT NOT NULL,
    full_name        VARCHAR(80) NOT NULL,
    gender           CHAR(1) NOT NULL,
    join_date        DATE NULL,
    driver_status    VARCHAR(10) NOT NULL,        -- tracked
    vehicle_type     VARCHAR(10) NOT NULL,        -- tracked
    vehicle_model    VARCHAR(40) NOT NULL,        -- tracked
    fuel_type        VARCHAR(8)  NOT NULL,        -- tracked
    vehicle_reg      VARCHAR(16) NOT NULL,        -- tracked
    base_city        VARCHAR(30) NOT NULL,        -- city of the driver's vehicle registration
    row_hash         CHAR(32) NOT NULL,
    effective_from   DATETIME NOT NULL,
    effective_to     DATETIME NOT NULL DEFAULT '9999-12-31 00:00:00',
    is_current       TINYINT(1) NOT NULL DEFAULT 1,
    version_no       SMALLINT NOT NULL DEFAULT 1,
    INDEX ix_drv_nk (driver_id, is_current),
    INDEX ix_drv_range (driver_id, effective_from, effective_to)
);

CREATE TABLE dim_payment_method (
    payment_sk       INT AUTO_INCREMENT PRIMARY KEY,
    payment_method   VARCHAR(15) NOT NULL UNIQUE,
    method_category  VARCHAR(10) NOT NULL         -- Digital / Cash / None
);

CREATE TABLE dim_trip_status (
    status_sk     INT AUTO_INCREMENT PRIMARY KEY,
    trip_status   VARCHAR(20) NOT NULL UNIQUE,
    is_completed  TINYINT(1) NOT NULL,
    is_cancelled  TINYINT(1) NOT NULL,
    cancelled_by  VARCHAR(10) NULL                -- Customer / Driver / NULL
);

-- Unknown members (-1). Inserted explicitly so AUTO_INCREMENT continues from 1.
INSERT INTO dim_date VALUES (-1,'1900-01-01',0,'Unknown',0,0,0,'Unknown',0,0,'Unknown',0,0,NULL);
INSERT INTO dim_time VALUES (-1,0,0,'--:--','--','Unknown',0);
INSERT INTO dim_location (location_sk,zone_id,zone_name,area_type,city,state) VALUES (-1,-1,'Unknown','Unknown','Unknown','Unknown');
INSERT INTO dim_customer (customer_sk,customer_id,full_name,gender,membership_tier,home_zone,home_city,row_hash,effective_from)
       VALUES (-1,-1,'Unknown','O','Unknown','Unknown','Unknown',MD5('unknown'),'1900-01-01');
INSERT INTO dim_driver (driver_sk,driver_id,full_name,gender,driver_status,vehicle_type,vehicle_model,fuel_type,vehicle_reg,base_city,row_hash,effective_from)
       VALUES (-1,-1,'Unknown','O','Unknown','Unknown','Unknown','Unknown','Unknown','Unknown',MD5('unknown'),'1900-01-01');
INSERT INTO dim_payment_method (payment_sk,payment_method,method_category) VALUES (-1,'Not Paid','None');
INSERT INTO dim_trip_status (status_sk,trip_status,is_completed,is_cancelled,cancelled_by) VALUES (-1,'Unknown',0,0,NULL);

-- ================================================================ FACT
-- Grain: one row per trip request (completed, cancelled or no-show).
-- Partitioned by quarter on date_key -> queries filtered on a date range
-- only touch the partitions they need (partition pruning).
-- MySQL does not allow foreign keys on partitioned tables, so referential
-- integrity is guaranteed by the ETL (surrogate-key lookups with the -1
-- fallback) and verified by the test suite (11_tests.sql).
CREATE TABLE fact_trip (
    trip_sk              BIGINT AUTO_INCREMENT,
    trip_id              BIGINT NOT NULL,          -- degenerate dimension
    date_key             INT NOT NULL,
    time_key             SMALLINT NOT NULL,
    customer_sk          INT NOT NULL,
    driver_sk            INT NOT NULL,
    pickup_location_sk   INT NOT NULL,
    drop_location_sk     INT NOT NULL,
    payment_sk           INT NOT NULL,
    status_sk            INT NOT NULL,
    -- measures
    trip_count           TINYINT NOT NULL DEFAULT 1,
    distance_km          DECIMAL(6,1) NULL,
    duration_min         INT NULL,
    wait_min             INT NULL,
    surge_multiplier     DECIMAL(3,1) NOT NULL,
    gross_fare           DECIMAL(10,2) NOT NULL DEFAULT 0,  -- before discount, incl. surge
    surge_amount         DECIMAL(10,2) NOT NULL DEFAULT 0,  -- part of gross fare caused by surge
    discount             DECIMAL(10,2) NOT NULL DEFAULT 0,
    net_fare             DECIMAL(10,2) NOT NULL DEFAULT 0,  -- what the rider paid (excl. tip)
    tip                  DECIMAL(8,2)  NOT NULL DEFAULT 0,
    platform_commission  DECIMAL(10,2) NOT NULL DEFAULT 0,  -- 20% of net fare
    driver_earning       DECIMAL(10,2) NOT NULL DEFAULT 0,  -- 80% of net fare + tip
    driver_rating        TINYINT NULL,
    customer_rating      TINYINT NULL,
    source_version       DATETIME NOT NULL,        -- source row version loaded (for idempotent re-reads)
    etl_batch_id         INT NOT NULL,
    loaded_at            TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (trip_sk, date_key),
    UNIQUE KEY uq_fact_trip (trip_id, date_key),
    INDEX ix_fact_date_status (date_key, status_sk),
    INDEX ix_fact_customer (customer_sk),
    INDEX ix_fact_driver (driver_sk),
    INDEX ix_fact_pickup (pickup_location_sk, date_key)
)
PARTITION BY RANGE (date_key) (
    PARTITION p_old    VALUES LESS THAN (20260101),
    PARTITION p2026q1  VALUES LESS THAN (20260401),
    PARTITION p2026q2  VALUES LESS THAN (20260701),
    PARTITION p2026q3  VALUES LESS THAN (20261001),
    PARTITION p2026q4  VALUES LESS THAN (20270101),
    PARTITION p_future VALUES LESS THAN MAXVALUE
);

-- Summary fact: one row per day x pickup zone (rebuilt for touched days).
CREATE TABLE agg_zone_daily (
    date_key            INT NOT NULL,
    location_sk         INT NOT NULL,
    requests            INT NOT NULL,
    completed_trips     INT NOT NULL,
    cancelled_trips     INT NOT NULL,
    cancellation_pct    DECIMAL(5,2) NOT NULL,
    net_revenue         DECIMAL(12,2) NOT NULL,
    surge_revenue       DECIMAL(12,2) NOT NULL,
    avg_surge           DECIMAL(4,2) NULL,
    avg_wait_min        DECIMAL(5,2) NULL,
    PRIMARY KEY (date_key, location_sk)
);

-- ================================================================ STAGING
CREATE TABLE stg_trip (
    trip_id BIGINT PRIMARY KEY, customer_id INT, driver_id INT, vehicle_id INT,
    pickup_zone_id INT, drop_zone_id INT, request_time DATETIME, pickup_time DATETIME,
    drop_time DATETIME, distance_km DECIMAL(6,1), duration_min INT, wait_min INT,
    surge_multiplier DECIMAL(3,1), status VARCHAR(20), fare_amount DECIMAL(10,2),
    discount DECIMAL(10,2), tip DECIMAL(8,2), payment_method VARCHAR(15),
    driver_rating TINYINT, customer_rating TINYINT, updated_at TIMESTAMP,
    source_version DATETIME,          -- GREATEST(trip.updated_at, rating.rated_at)
    dq_status ENUM('PENDING','VALID','REJECTED') NOT NULL DEFAULT 'PENDING',
    dq_rule    VARCHAR(40)  NULL,     -- hard rule that rejected the row
    dq_warning VARCHAR(100) NULL      -- soft rule that cleaned a value
);

CREATE TABLE stg_customer (
    customer_id INT PRIMARY KEY, full_name VARCHAR(80), gender CHAR(1), signup_date DATE,
    membership_tier VARCHAR(10), home_zone VARCHAR(50), home_city VARCHAR(30),
    updated_at TIMESTAMP, row_hash CHAR(32)
);

CREATE TABLE stg_driver (
    driver_id INT PRIMARY KEY, full_name VARCHAR(80), gender CHAR(1), join_date DATE,
    driver_status VARCHAR(10), vehicle_type VARCHAR(10), vehicle_model VARCHAR(40),
    fuel_type VARCHAR(8), vehicle_reg VARCHAR(16), base_city VARCHAR(30), updated_at TIMESTAMP, row_hash CHAR(32)
);

-- ================================================================ ETL CONTROL
CREATE TABLE etl_batch (
    batch_id        INT AUTO_INCREMENT PRIMARY KEY,
    started_at      DATETIME(3) NOT NULL,
    finished_at     DATETIME(3) NULL,
    status          ENUM('RUNNING','SUCCESS','FAILED') NOT NULL,
    trips_extracted INT DEFAULT 0,
    trips_rejected  INT DEFAULT 0,
    facts_inserted  INT DEFAULT 0,
    facts_updated   INT DEFAULT 0,
    cust_versions   INT DEFAULT 0,      -- new SCD-2 customer rows
    driver_versions INT DEFAULT 0,      -- new SCD-2 driver rows
    message         VARCHAR(500) NULL
);

-- High-water mark per source table: rows changed after (watermark - lookback) are
-- re-read. The look-back window catches rows that were committed late with an
-- earlier timestamp; rows already loaded at the same version are skipped.
CREATE TABLE etl_watermark (
    source_table      VARCHAR(30) PRIMARY KEY,
    watermark_ts      DATETIME NOT NULL,
    lookback_minutes  INT NOT NULL DEFAULT 120
);
INSERT INTO etl_watermark (source_table, watermark_ts) VALUES
 ('trip','1900-01-01'),('customer','1900-01-01'),('driver','1900-01-01'),('rating','1900-01-01');

CREATE TABLE etl_reject (
    reject_id     BIGINT AUTO_INCREMENT PRIMARY KEY,
    batch_id      INT NOT NULL,
    source_table  VARCHAR(30) NOT NULL,
    source_id     BIGINT NOT NULL,
    source_version DATETIME NOT NULL,
    rule_name     VARCHAR(40) NOT NULL,
    raw_record    JSON NOT NULL,
    rejected_at   TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    INDEX ix_reject_batch (batch_id),
    INDEX ix_reject_source (source_id, source_version)
);
