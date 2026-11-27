-- =====================================================================
-- 01_oltp_schema.sql
-- Source (operational / OLTP) database of a ride-hailing company that
-- operates in five cities of Telangana and Andhra Pradesh.
-- Normalised (3NF) schema that the mobile app writes to. The data
-- warehouse (ride_dw) is loaded FROM this database by stored procedures.
-- =====================================================================
SET SQL_SAFE_UPDATES = 0;   -- MySQL Workbench enables safe-update mode by default
DROP DATABASE IF EXISTS ride_dw;      -- the warehouse reads from this db, so rebuild both
DROP DATABASE IF EXISTS ride_oltp;
CREATE DATABASE ride_oltp CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
USE ride_oltp;

-- ---------------------------------------------------------------- reference data
CREATE TABLE city_zone (
    zone_id     INT PRIMARY KEY,
    zone_name   VARCHAR(50)  NOT NULL UNIQUE,
    area_type   ENUM('IT Hub','Residential','Commercial','Transit') NOT NULL,
    city        VARCHAR(30)  NOT NULL,
    state       ENUM('Telangana','Andhra Pradesh') NOT NULL,
    updated_at  TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP
);

CREATE TABLE fare_plan (
    vehicle_type ENUM('Bike','Auto','Hatchback','Sedan','SUV') PRIMARY KEY,
    base_fare    DECIMAL(8,2) NOT NULL,
    per_km       DECIMAL(6,2) NOT NULL,
    per_min      DECIMAL(6,2) NOT NULL,
    min_fare     DECIMAL(8,2) NOT NULL
);

-- ---------------------------------------------------------------- people
CREATE TABLE customer (
    customer_id     INT PRIMARY KEY,
    full_name       VARCHAR(80)  NOT NULL,
    gender          ENUM('M','F','O') NOT NULL,
    phone           CHAR(10)     NOT NULL UNIQUE,
    email           VARCHAR(120) NOT NULL UNIQUE,
    signup_date     DATE         NOT NULL,
    membership_tier ENUM('Basic','Plus','Elite') NOT NULL DEFAULT 'Basic',
    home_zone_id    INT          NOT NULL,
    updated_at      TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    CONSTRAINT fk_customer_zone FOREIGN KEY (home_zone_id) REFERENCES city_zone(zone_id),
    INDEX ix_customer_updated (updated_at)
);

CREATE TABLE driver (
    driver_id   INT PRIMARY KEY,
    full_name   VARCHAR(80) NOT NULL,
    gender      ENUM('M','F','O') NOT NULL,
    phone       CHAR(10)    NOT NULL UNIQUE,
    license_no  VARCHAR(20) NOT NULL UNIQUE,
    join_date   DATE        NOT NULL,
    status      ENUM('Active','Inactive','Suspended') NOT NULL DEFAULT 'Active',
    updated_at  TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    INDEX ix_driver_updated (updated_at)
);

-- A driver can change vehicles over time; exactly one is active.
CREATE TABLE vehicle (
    vehicle_id   INT PRIMARY KEY,
    driver_id    INT NOT NULL,
    reg_no       VARCHAR(16) NOT NULL UNIQUE,
    vehicle_type ENUM('Bike','Auto','Hatchback','Sedan','SUV') NOT NULL,
    model        VARCHAR(40) NOT NULL,
    fuel_type    ENUM('Petrol','Diesel','CNG','EV') NOT NULL,
    seats        TINYINT NOT NULL,
    is_active    TINYINT(1) NOT NULL DEFAULT 1,
    updated_at   TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    CONSTRAINT fk_vehicle_driver FOREIGN KEY (driver_id) REFERENCES driver(driver_id),
    CONSTRAINT fk_vehicle_type   FOREIGN KEY (vehicle_type) REFERENCES fare_plan(vehicle_type),
    INDEX ix_vehicle_updated (updated_at)
);

-- ---------------------------------------------------------------- transactions
-- NOTE: the legacy app does not validate distance / timestamps, so bad rows
-- can exist here. The ETL's data-quality step catches them.
CREATE TABLE trip (
    trip_id          BIGINT PRIMARY KEY,
    customer_id      INT NOT NULL,
    driver_id        INT NOT NULL,
    vehicle_id       INT NOT NULL,
    pickup_zone_id   INT NOT NULL,
    drop_zone_id     INT NOT NULL,
    request_time     DATETIME NOT NULL,
    pickup_time      DATETIME NULL,
    drop_time        DATETIME NULL,
    distance_km      DECIMAL(6,1) NULL,
    duration_min     INT NULL,
    wait_min         INT NULL,
    surge_multiplier DECIMAL(3,1) NOT NULL DEFAULT 1.0,
    status           ENUM('Requested','Ongoing','Completed','Cancelled-Customer','Cancelled-Driver','No-Show') NOT NULL,
    cancel_reason    VARCHAR(60) NULL,
    fare_amount      DECIMAL(10,2) NULL,   -- after discount, before tip
    discount         DECIMAL(10,2) NOT NULL DEFAULT 0,
    tip              DECIMAL(8,2)  NOT NULL DEFAULT 0,
    updated_at       TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    CONSTRAINT fk_trip_customer FOREIGN KEY (customer_id)    REFERENCES customer(customer_id),
    CONSTRAINT fk_trip_driver   FOREIGN KEY (driver_id)      REFERENCES driver(driver_id),
    CONSTRAINT fk_trip_vehicle  FOREIGN KEY (vehicle_id)     REFERENCES vehicle(vehicle_id),
    CONSTRAINT fk_trip_pickup   FOREIGN KEY (pickup_zone_id) REFERENCES city_zone(zone_id),
    CONSTRAINT fk_trip_drop     FOREIGN KEY (drop_zone_id)   REFERENCES city_zone(zone_id),
    INDEX ix_trip_updated (updated_at),
    INDEX ix_trip_request (request_time)
);

CREATE TABLE payment (
    payment_id BIGINT PRIMARY KEY,
    trip_id    BIGINT NOT NULL UNIQUE,
    method     ENUM('UPI','Cash','Card','Wallet') NOT NULL,
    amount     DECIMAL(10,2) NOT NULL,
    paid_at    DATETIME NOT NULL,
    status     ENUM('Success','Failed','Refunded') NOT NULL DEFAULT 'Success',
    CONSTRAINT fk_payment_trip FOREIGN KEY (trip_id) REFERENCES trip(trip_id)
);

CREATE TABLE rating (
    trip_id         BIGINT PRIMARY KEY,
    driver_rating   TINYINT NULL,     -- app bug lets 0/6/7 through; ETL cleans it
    customer_rating TINYINT NULL,
    rated_at        DATETIME NOT NULL,
    CONSTRAINT fk_rating_trip FOREIGN KEY (trip_id) REFERENCES trip(trip_id)
);

-- ---------------------------------------------------------------- audit trail (triggers)
-- Business audit of sensitive changes: membership upgrades and vehicle swaps.
CREATE TABLE audit_log (
    audit_id    BIGINT AUTO_INCREMENT PRIMARY KEY,
    table_name  VARCHAR(30) NOT NULL,
    record_id   BIGINT      NOT NULL,
    column_name VARCHAR(30) NOT NULL,
    old_value   VARCHAR(100),
    new_value   VARCHAR(100),
    changed_at  TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    changed_by  VARCHAR(80) NOT NULL DEFAULT (CURRENT_USER())
);

DELIMITER $$

CREATE TRIGGER trg_customer_tier_audit
AFTER UPDATE ON customer FOR EACH ROW
BEGIN
    IF NOT (OLD.membership_tier <=> NEW.membership_tier) THEN
        INSERT INTO audit_log(table_name, record_id, column_name, old_value, new_value)
        VALUES ('customer', NEW.customer_id, 'membership_tier', OLD.membership_tier, NEW.membership_tier);
    END IF;
    IF NOT (OLD.home_zone_id <=> NEW.home_zone_id) THEN
        INSERT INTO audit_log(table_name, record_id, column_name, old_value, new_value)
        VALUES ('customer', NEW.customer_id, 'home_zone_id', OLD.home_zone_id, NEW.home_zone_id);
    END IF;
END$$

CREATE TRIGGER trg_vehicle_activate
AFTER INSERT ON vehicle FOR EACH ROW
BEGIN
    IF NEW.is_active = 1 AND @seed_load IS NULL THEN
        INSERT INTO audit_log(table_name, record_id, column_name, old_value, new_value)
        VALUES ('vehicle', NEW.driver_id, 'active_vehicle', NULL, CONCAT(NEW.reg_no, ' (', NEW.vehicle_type, ')'));
    END IF;
END$$

-- Business rule enforced at write time for NEW data: a trip cannot be
-- marked Completed without a drop time.
CREATE TRIGGER trg_trip_complete_check
BEFORE UPDATE ON trip FOR EACH ROW
BEGIN
    IF NEW.status = 'Completed' AND NEW.drop_time IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'A completed trip needs a drop_time';
    END IF;
END$$

DELIMITER ;
