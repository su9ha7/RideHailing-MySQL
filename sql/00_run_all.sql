-- =====================================================================
-- 00_run_all.sql  -  builds and demonstrates the whole project in order.
--
-- Run from the project folder (the one that contains the sql/ folder):
--     mysql -u root -p < sql/00_run_all.sql
-- or inside the mysql client:
--     SOURCE sql/00_run_all.sql
-- MySQL Workbench cannot run SOURCE: open files 01 .. 12 one by one and
-- execute each (lightning-bolt button) in the same order instead.
-- Requires MySQL 8.0.19 or newer. Takes about 10 seconds.
-- =====================================================================
SOURCE sql/01_oltp_schema.sql
SOURCE sql/02_oltp_seed_data.sql
SOURCE sql/03_dw_schema.sql
SOURCE sql/04_etl_procedures.sql
SOURCE sql/05_views.sql
SOURCE sql/06_initial_load.sql
SOURCE sql/07_incremental_demo.sql
SOURCE sql/08_olap_analytics.sql
SOURCE sql/09_performance.sql
SOURCE sql/10_security.sql
SOURCE sql/11_tests.sql
SOURCE sql/12_failure_recovery_demo.sql
