-- ===========================================================================
-- Oracle Free / XE  --  bronze landing schema
--
-- Creates the source-side tables so the ERP half of this project can run on
-- a real Oracle instance. Load the CSVs from data/bronze/ with SQL*Loader or
-- an external table, then point the silver/gold scripts at Oracle.
--
--   sqlplus system/<pw>@localhost:1521/FREEPDB1 @ddl_oracle.sql
-- ===========================================================================

CREATE USER mrp IDENTIFIED BY mrp_pw;
GRANT CONNECT, RESOURCE, UNLIMITED TABLESPACE TO mrp;
ALTER SESSION SET CURRENT_SCHEMA = mrp;

-- ---------------------------------------------------------------------------
-- dimensions
-- ---------------------------------------------------------------------------
CREATE TABLE dim_plant (
    plant_id    VARCHAR2(10)  NOT NULL,
    plant_name  VARCHAR2(60)  NOT NULL,
    country     VARCHAR2(40),
    region      VARCHAR2(20),
    CONSTRAINT pk_dim_plant PRIMARY KEY (plant_id)
);

CREATE TABLE dim_supplier (
    supplier_id       VARCHAR2(12) NOT NULL,
    supplier_name     VARCHAR2(120),
    country           VARCHAR2(40),
    region            VARCHAR2(20),
    incoterm          VARCHAR2(6),
    reliability_tier  CHAR(1),
    CONSTRAINT pk_dim_supplier PRIMARY KEY (supplier_id)
);

-- ---------------------------------------------------------------------------
-- master data  (grain: part x plant -- the MRP planning grain)
-- ---------------------------------------------------------------------------
CREATE TABLE part_master (
    part_id                  VARCHAR2(12)  NOT NULL,
    plant_id                 VARCHAR2(10)  NOT NULL,
    commodity                VARCHAR2(40),
    unit_cost_inr            NUMBER(14,2),
    primary_supplier_id      VARCHAR2(12),
    planned_lead_time_days   NUMBER(6),
    moq                      NUMBER(12),
    lot_size                 NUMBER(12),
    safety_stock_qty         NUMBER(12),
    safety_stock_review_date DATE,
    pack_size                NUMBER(8),
    storage_location         VARCHAR2(20),
    delivery_frequency       VARCHAR2(20),
    abc_class                CHAR(1),
    planner_id               VARCHAR2(10),
    CONSTRAINT pk_part_master PRIMARY KEY (part_id, plant_id),
    CONSTRAINT fk_pm_plant    FOREIGN KEY (plant_id)
        REFERENCES dim_plant (plant_id),
    CONSTRAINT fk_pm_supplier FOREIGN KEY (primary_supplier_id)
        REFERENCES dim_supplier (supplier_id)
);

-- ---------------------------------------------------------------------------
-- transactions
-- ---------------------------------------------------------------------------
CREATE TABLE purchase_orders (
    po_id         VARCHAR2(14) NOT NULL,
    part_id       VARCHAR2(12) NOT NULL,
    plant_id      VARCHAR2(10) NOT NULL,
    supplier_id   VARCHAR2(12),
    order_date    DATE         NOT NULL,
    promised_date DATE,
    qty_ordered   NUMBER(12),
    CONSTRAINT pk_po PRIMARY KEY (po_id)
);

CREATE TABLE po_receipts (
    receipt_id   VARCHAR2(14) NOT NULL,
    po_id        VARCHAR2(14) NOT NULL,
    part_id      VARCHAR2(12),
    plant_id     VARCHAR2(10),
    supplier_id  VARCHAR2(12),
    receipt_date DATE         NOT NULL,
    qty_received NUMBER(12),
    CONSTRAINT pk_receipt PRIMARY KEY (receipt_id),
    CONSTRAINT fk_rc_po FOREIGN KEY (po_id)
        REFERENCES purchase_orders (po_id)
);

CREATE TABLE demand_history (
    part_id         VARCHAR2(12) NOT NULL,
    plant_id        VARCHAR2(10) NOT NULL,
    week_start_date DATE         NOT NULL,
    qty_issued      NUMBER(12),
    CONSTRAINT pk_demand PRIMARY KEY (part_id, plant_id, week_start_date)
);

CREATE TABLE mrp_exception_messages (
    message_id      VARCHAR2(16) NOT NULL,
    mrp_run_date    DATE         NOT NULL,
    part_id         VARCHAR2(12) NOT NULL,
    plant_id        VARCHAR2(10) NOT NULL,
    exception_type  VARCHAR2(20) NOT NULL,
    exception_qty   NUMBER(12),
    days_deviation  NUMBER(6),
    planner_id      VARCHAR2(10),
    CONSTRAINT pk_mrp_msg PRIMARY KEY (message_id)
);

-- second source system: SQE scorecards, delivered as CSV/Excel
CREATE TABLE supplier_scorecard (
    supplier_id        VARCHAR2(12) NOT NULL,
    quarter            VARCHAR2(10) NOT NULL,
    receipts_count     NUMBER(8),
    otd_pct            NUMBER(5,1),
    avg_lead_time_days NUMBER(7,1),
    quality_ppm        NUMBER(8),
    CONSTRAINT pk_scorecard PRIMARY KEY (supplier_id, quarter)
);

-- ---------------------------------------------------------------------------
-- indexes that matter for the engine's access paths
-- ---------------------------------------------------------------------------
CREATE INDEX ix_msg_part_plant_week
    ON mrp_exception_messages (part_id, plant_id, mrp_run_date);
CREATE INDEX ix_msg_type
    ON mrp_exception_messages (exception_type, mrp_run_date);
CREATE INDEX ix_rc_part_plant_date
    ON po_receipts (part_id, plant_id, receipt_date);
CREATE INDEX ix_demand_part_plant_week
    ON demand_history (part_id, plant_id, week_start_date);
CREATE INDEX ix_po_order_date
    ON purchase_orders (order_date);

-- ---------------------------------------------------------------------------
-- Reference data (SQL has no inverse-normal function, so z is a lookup)
-- ---------------------------------------------------------------------------
CREATE TABLE ref_service_level_z (
    service_level NUMBER(5,3) NOT NULL,
    z_value       NUMBER(6,4) NOT NULL,
    CONSTRAINT pk_ref_z PRIMARY KEY (service_level)
);
INSERT INTO ref_service_level_z VALUES (0.800, 0.8416);
INSERT INTO ref_service_level_z VALUES (0.850, 1.0364);
INSERT INTO ref_service_level_z VALUES (0.900, 1.2816);
INSERT INTO ref_service_level_z VALUES (0.950, 1.6449);
INSERT INTO ref_service_level_z VALUES (0.975, 1.9600);
INSERT INTO ref_service_level_z VALUES (0.990, 2.3263);

CREATE TABLE ref_expedite_cost (
    region            VARCHAR2(20) NOT NULL,
    expedite_cost_inr NUMBER(12)   NOT NULL,
    CONSTRAINT pk_ref_exp PRIMARY KEY (region)
);
INSERT INTO ref_expedite_cost VALUES ('Domestic',  8000);
INSERT INTO ref_expedite_cost VALUES ('APAC',     26000);
INSERT INTO ref_expedite_cost VALUES ('EMEA',     32000);
INSERT INTO ref_expedite_cost VALUES ('Europe',   45000);
INSERT INTO ref_expedite_cost VALUES ('Americas', 48000);

COMMIT;

-- ---------------------------------------------------------------------------
-- Example external table for loading the generated CSVs
-- (requires a directory object pointing at data/bronze)
-- ---------------------------------------------------------------------------
-- CREATE OR REPLACE DIRECTORY bronze_dir AS '/opt/oracle/bronze';
-- GRANT READ ON DIRECTORY bronze_dir TO mrp;
--
-- CREATE TABLE ext_part_master (
--     part_id VARCHAR2(12), plant_id VARCHAR2(10), commodity VARCHAR2(40),
--     unit_cost_inr NUMBER(14,2), primary_supplier_id VARCHAR2(12),
--     planned_lead_time_days NUMBER(6), moq NUMBER(12), lot_size NUMBER(12),
--     safety_stock_qty NUMBER(12), safety_stock_review_date DATE,
--     pack_size NUMBER(8), storage_location VARCHAR2(20),
--     delivery_frequency VARCHAR2(20), abc_class CHAR(1),
--     planner_id VARCHAR2(10)
-- )
-- ORGANIZATION EXTERNAL (
--     TYPE ORACLE_LOADER
--     DEFAULT DIRECTORY bronze_dir
--     ACCESS PARAMETERS (
--         RECORDS DELIMITED BY NEWLINE
--         SKIP 1
--         FIELDS TERMINATED BY ',' OPTIONALLY ENCLOSED BY '"'
--         MISSING FIELD VALUES ARE NULL
--         (part_id, plant_id, commodity, unit_cost_inr, primary_supplier_id,
--          planned_lead_time_days, moq, lot_size, safety_stock_qty,
--          safety_stock_review_date DATE 'YYYY-MM-DD', pack_size,
--          storage_location, delivery_frequency, abc_class, planner_id)
--     )
--     LOCATION ('part_master.csv')
-- )
-- REJECT LIMIT UNLIMITED;
--
-- INSERT INTO part_master SELECT * FROM ext_part_master;
-- COMMIT;
