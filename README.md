# Ride-Hailing Analytics Data Warehouse — Telangana & Andhra Pradesh

**MySQL Project** · PFS-ONE-004 – Sai Sudhish Nagireddy

A complete data warehouse built **only in MySQL 8** for a ride-hailing company operating in
Hyderabad, Warangal (Telangana), Visakhapatnam, Vijayawada and Tirupati (Andhra Pradesh).
It loads data from an operational (OLTP) database into a star schema using stored procedures,
keeps history with SCD Type 2, rejects bad data, and answers business questions with OLAP and
window-function queries.

## Features

| Area | What is implemented |
|---|---|
| Source system | Normalised OLTP database (`ride_oltp`): 8 tables, foreign keys, 3 triggers (audit + business rule) |
| Data | 400 customers, 80 drivers, 16,596 trips (Jul–Nov 2026) with realistic peaks, surge, festivals, churn and 40 deliberately dirty rows |
| Warehouse | Star schema (`ride_dw`): 7 dimensions + trip fact (partitioned by quarter) + daily summary fact |
| ETL (pure SQL) | 10 stored procedures in one transaction: incremental extract with watermarks + look-back window, data-quality rules, SCD Type 1 and Type 2, point-in-time surrogate-key lookups, fact upserts, aggregate refresh |
| Reliability | Atomic batches with rollback and error logging, run lock (`GET_LOCK`), idempotent re-runs, nightly `EVENT` scheduler |
| Analytics | 20 queries: roll-up, drill-down, slice, dice, pivot, cube, rankings, running totals, moving averages, MoM growth, RFM, cohort retention, Pareto, churn, anomaly detection |
| Performance | Partition pruning, composite indexes, summary table, `EXPLAIN` / `EXPLAIN ANALYZE` |
| Security | Roles (`etl_engineer`, `bi_analyst`, `support_agent`), least-privilege grants, masked PII view, password policy |
| Testing | 15 automated tests (`CALL sp_run_tests();`) — all pass |

## Where to look

| If you want to… | Open |
|---|---|
| Read the project (design, diagrams, results) | `docs/Project_Report.pdf` |
| See the architecture / star schema | `docs/architecture_diagram.png`, `docs/star_schema_diagram.png` |
| See every query's output without installing anything | `docs/sample_output.txt` |
| Run the whole project | `ALL_IN_ONE.sql` (below) |
| Read the code step by step | `sql/01_…` to `sql/12_…` |

## How to run

Requirements: **MySQL 8.0.19 or newer** (not MariaDB). Nothing else.

**MySQL Workbench (easiest):** File → Open SQL Script → `ALL_IN_ONE.sql` → click the lightning
bolt (Execute). Then refresh the Schemas panel: `ride_oltp` and `ride_dw` appear.

**Command line**, from this folder:

```bash
mysql -u root -p < ALL_IN_ONE.sql
```

The whole build + demo takes about 10 seconds and ends with the test suite: 15 PASS.
`ALL_IN_ONE.sql` is simply files 01–12 joined; `sql/00_run_all.sql` runs the same files with `SOURCE`.

## Files

| File | Purpose |
|---|---|
| `ALL_IN_ONE.sql` | Everything in one file (best for Workbench) |
| `LIVE_DEMO.sql` | Step-by-step live demo: change source data, run the ETL, see the result |
| `sql/00_run_all.sql` | Runs files 01–12 in order with `SOURCE` (command line) |
| `sql/01_oltp_schema.sql` | Source database, triggers |
| `sql/02_oltp_seed_data.sql` | Generated source data (INSERTs, no `LOAD DATA` needed) |
| `sql/03_dw_schema.sql` | Star schema, staging and ETL control tables |
| `sql/04_etl_procedures.sql` | Functions, ETL procedures, nightly event |
| `sql/05_views.sql` | Reporting views |
| `sql/06_initial_load.sql` | Full load (batch 1) |
| `sql/07_incremental_demo.sql` | Source changes + incremental load (SCD-2, DQ retry, late rating) |
| `sql/08_olap_analytics.sql` | 20 analytical queries |
| `sql/09_performance.sql` | EXPLAIN plans, partition pruning, summary table |
| `sql/10_security.sql` | Roles, users, masked view |
| `sql/11_tests.sql` | Test suite |
| `sql/12_failure_recovery_demo.sql` | Shows a failed batch rolls back completely |
| `data/*.csv` | Same source data as CSV |
| `tools/generate_data.py` | Python script that generated the data (fixed seed, reproducible) |

## Useful commands after the build

```sql
USE ride_dw;
CALL sp_run_etl();                       -- load whatever changed in ride_oltp
CALL sp_run_tests();                     -- 15 checks, PASS/FAIL
SELECT * FROM vw_etl_monitor;            -- batch history
SELECT * FROM vw_zone_daily LIMIT 20;    -- daily KPIs per zone
SELECT * FROM vw_driver_scorecard ORDER BY total_earning DESC LIMIT 10;
```

All data is synthetic; names, phone numbers and vehicle numbers are randomly generated.
