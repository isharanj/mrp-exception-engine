-- ===========================================================================
-- BRONZE LAYER
-- Raw landing of the two source systems, no transformation.
--   source 1 : "Oracle" ERP extract  (part master, POs, receipts, demand,
--               MRP exception messages)
--   source 2 : supplier scorecards delivered as CSV/Excel by SQE
-- Placeholders {BRONZE} and {AS_OF} are substituted by src/run_pipeline.py.
-- ===========================================================================

CREATE SCHEMA IF NOT EXISTS bronze;

CREATE OR REPLACE TABLE bronze_dim_plant AS
SELECT * FROM read_csv_auto('{BRONZE}/dim_plant.csv', header = true);

CREATE OR REPLACE TABLE bronze_dim_supplier AS
SELECT * FROM read_csv_auto('{BRONZE}/dim_supplier.csv', header = true);

CREATE OR REPLACE TABLE bronze_part_master AS
SELECT * FROM read_csv_auto('{BRONZE}/part_master.csv', header = true);

CREATE OR REPLACE TABLE bronze_purchase_orders AS
SELECT * FROM read_csv_auto('{BRONZE}/purchase_orders.csv', header = true);

CREATE OR REPLACE TABLE bronze_po_receipts AS
SELECT * FROM read_csv_auto('{BRONZE}/po_receipts.csv', header = true);

CREATE OR REPLACE TABLE bronze_demand_history AS
SELECT * FROM read_csv_auto('{BRONZE}/demand_history.csv', header = true);

CREATE OR REPLACE TABLE bronze_mrp_exception_messages AS
SELECT * FROM read_csv_auto('{BRONZE}/mrp_exception_messages.csv', header = true);

-- second source system
CREATE OR REPLACE TABLE bronze_supplier_scorecard AS
SELECT * FROM read_csv_auto('{BRONZE}/supplier_scorecard.csv', header = true);

-- ---------------------------------------------------------------------------
-- Reference data used by the engine
-- ---------------------------------------------------------------------------

-- Two-tailed critical t values by degrees of freedom, used by the lead-time
-- drift significance test. Precomputed in Python (scipy) because SQL has no
-- inverse t-distribution; the engine only compares |t| to a column, so the
-- test ports to Oracle and Databricks unchanged.
CREATE OR REPLACE TABLE ref_t_critical AS
SELECT * FROM read_csv_auto('{BRONZE}/ref_t_critical.csv', header = true);

-- z-multiplier per target service level (normal inverse CDF, precomputed
-- because DuckDB/Oracle SQL has no norm.ppf)
CREATE OR REPLACE TABLE ref_service_level_z (
    service_level DOUBLE,
    z_value       DOUBLE
);
INSERT INTO ref_service_level_z VALUES
    (0.800, 0.8416),
    (0.850, 1.0364),
    (0.900, 1.2816),
    (0.950, 1.6449),
    (0.975, 1.9600),
    (0.990, 2.3263);

-- cost of a single expedite event, by supplier region
CREATE OR REPLACE TABLE ref_expedite_cost (
    region            VARCHAR,
    expedite_cost_inr DOUBLE
);
INSERT INTO ref_expedite_cost VALUES
    ('Domestic',  8000),
    ('APAC',     26000),
    ('EMEA',     32000),
    ('Europe',   45000),
    ('Americas', 48000);

-- single row holding the planning "as of" date so every layer agrees
CREATE OR REPLACE TABLE ref_run_control AS
SELECT DATE '{AS_OF}'                   AS as_of_date,
       0.22                             AS inventory_carrying_rate,
       2.5                              AS shortage_penalty_multiplier,
       0.20                             AS lead_time_drift_threshold,
       2.0                              AS lead_time_drift_days_threshold,
       0.10                             AS lead_time_monitor_threshold,
       3                                AS lead_time_min_receipts,
       3.0                              AS moq_months_threshold,
       1.5                              AS lot_size_months_threshold,
       365                              AS ss_review_stale_days,
       0.25                             AS ss_cv_shift_threshold,
       52                               AS recurrence_window_weeks,
       12                               AS recurrence_min_weeks,
       4                                AS recurrence_min_streak,
       0.95                             AS target_service_level;
