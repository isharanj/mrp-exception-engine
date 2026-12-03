-- ===========================================================================
-- GOLD LAYER
-- The conclusions: root cause per recurring exception, the corrected
-- parameter, the money attached to it, PFEP health, and the trade-off curve.
-- These tables are the Power BI star schema.
-- ===========================================================================

-- ---------------------------------------------------------------------------
-- 3.0  Recurrence pivoted to one row per planning record
-- ---------------------------------------------------------------------------
CREATE OR REPLACE TABLE silver_recurrence_pivot AS
SELECT
    part_id,
    plant_id,
    MAX(CASE WHEN exception_type = 'EXPEDITE'       AND is_recurring THEN 1 ELSE 0 END) AS rec_expedite,
    MAX(CASE WHEN exception_type = 'DE_EXPEDITE'    AND is_recurring THEN 1 ELSE 0 END) AS rec_de_expedite,
    MAX(CASE WHEN exception_type = 'CANCEL'         AND is_recurring THEN 1 ELSE 0 END) AS rec_cancel,
    MAX(CASE WHEN exception_type = 'RESCHEDULE_IN'  AND is_recurring THEN 1 ELSE 0 END) AS rec_resched_in,
    MAX(CASE WHEN exception_type = 'RESCHEDULE_OUT' AND is_recurring THEN 1 ELSE 0 END) AS rec_resched_out,
    SUM(CASE WHEN is_recurring THEN 1 ELSE 0 END)                                       AS recurring_type_count,
    SUM(total_messages)                                                                 AS messages_52w,
    SUM(CASE WHEN exception_type = 'EXPEDITE' THEN total_messages ELSE 0 END)            AS expedite_messages_52w,
    MAX(weeks_fired)                                                                    AS max_weeks_fired
FROM silver_exception_recurrence
GROUP BY part_id, plant_id;

-- ---------------------------------------------------------------------------
-- 3.1  Parameter recommendations
--      What each planning parameter SHOULD be, given measured reality.
--      safety stock = z * sigma_demand * sqrt(lead time in weeks)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE TABLE gold_parameter_recommendation AS
WITH z AS (
    SELECT zz.z_value
    FROM ref_service_level_z zz
    CROSS JOIN ref_run_control rc
    WHERE zz.service_level = rc.target_service_level
)
SELECT
    p.part_id,
    p.plant_id,
    p.commodity,
    p.abc_class,
    p.planner_id,
    p.plant_name,
    p.supplier_id,
    p.supplier_name,
    p.supplier_country,
    p.supplier_region,
    p.unit_cost_inr,
    p.avg_weekly_demand,
    p.avg_monthly_demand,
    p.sd_weekly_recent,

    -- ---- current -----------------------------------------------------
    p.planned_lead_time_days                                    AS lead_time_current,
    p.moq                                                       AS moq_current,
    p.lot_size                                                  AS lot_size_current,
    p.safety_stock_qty                                          AS safety_stock_current,

    -- ---- recommended -------------------------------------------------
    CAST(CEIL(COALESCE(p.lt_actual_mean, p.planned_lead_time_days)) AS INTEGER)
                                                                AS lead_time_recommended,
    GREATEST(1, CAST(ROUND(COALESCE(p.avg_monthly_demand, 0) * 1.0) AS INTEGER))
                                                                AS moq_recommended,
    GREATEST(1, CAST(ROUND(COALESCE(p.avg_monthly_demand, 0) * 0.5) AS INTEGER))
                                                                AS lot_size_recommended,
    GREATEST(0, CAST(ROUND(
        (SELECT z_value FROM z)
        * COALESCE(p.sd_weekly_recent, 0)
        * SQRT(GREATEST(CEIL(COALESCE(p.lt_actual_mean, p.planned_lead_time_days)) / 7.0, 0.2))
    ) AS INTEGER))                                              AS safety_stock_recommended,

    -- ---- order quantity implied by the two parameter pairs -----------
    GREATEST(p.moq, p.lot_size)                                 AS order_qty_current,
    GREATEST(
        GREATEST(1, CAST(ROUND(COALESCE(p.avg_monthly_demand, 0) * 1.0) AS INTEGER)),
        GREATEST(1, CAST(ROUND(COALESCE(p.avg_monthly_demand, 0) * 0.5) AS INTEGER))
    )                                                           AS order_qty_recommended
FROM silver_planning_record p;

-- ---------------------------------------------------------------------------
-- 3.2  ROOT CAUSE ENGINE
--      One row per (planning record, detected master-data defect).
--      Each rule states: the evidence, the threshold it broke, the current
--      setting and the corrected setting.
--      confidence = HIGH when the data defect is CORROBORATED by a recurring
--      exception of the matching signature; MEDIUM when only the data says so.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE TABLE gold_root_cause AS
WITH base AS (
    SELECT
        p.*,
        COALESCE(rp.rec_expedite, 0)     AS rec_expedite,
        COALESCE(rp.rec_de_expedite, 0)  AS rec_de_expedite,
        COALESCE(rp.rec_cancel, 0)       AS rec_cancel,
        COALESCE(rp.rec_resched_in, 0)   AS rec_resched_in,
        COALESCE(rp.rec_resched_out, 0)  AS rec_resched_out,
        COALESCE(rp.messages_52w, 0)     AS messages_52w,
        rc.lead_time_drift_threshold,
        rc.lead_time_drift_days_threshold,
        rc.lead_time_monitor_threshold,
        rc.lead_time_min_receipts,
        rc.moq_months_threshold,
        rc.lot_size_months_threshold,
        rc.ss_review_stale_days,
        rc.ss_cv_shift_threshold
    FROM silver_planning_record p
    LEFT JOIN silver_recurrence_pivot rp
           ON rp.part_id = p.part_id AND rp.plant_id = p.plant_id
    CROSS JOIN ref_run_control rc
)

-- RULE 1 ---- planned lead time no longer matches supplier reality ----------
SELECT
    part_id, plant_id, plant_name, commodity, abc_class, planner_id,
    supplier_id, supplier_name, supplier_country, supplier_region,
    'STALE_LEAD_TIME'                                       AS root_cause_code,
    CASE WHEN lt_gap_days > 0
         THEN 'Planned lead time is shorter than the supplier actually delivers'
         ELSE 'Planned lead time is longer than the supplier actually delivers'
    END                                                     AS root_cause_desc,
    CASE
        WHEN (lt_gap_days > 0 AND (rec_expedite = 1 OR rec_resched_in = 1))
          OR (lt_gap_days < 0 AND (rec_de_expedite = 1 OR rec_resched_out = 1))
        THEN 'HIGH' ELSE 'MEDIUM'
    END                                                     AS confidence,
    'lead_time_drift_pct'                                   AS evidence_metric,
    ROUND(lt_drift_pct * 100, 1)                            AS evidence_value,
    'actual mean ' || ROUND(lt_actual_mean, 1) || 'd (95% CI '
        || ROUND(lt_ci_low, 1) || '-' || ROUND(lt_ci_high, 1) || ') over '
        || receipts_n || ' receipts vs planned '
        || planned_lead_time_days || 'd; drift '
        || ROUND(lt_drift_pct * 100, 1) || '%, t='
        || ROUND(lt_t_stat, 2) || ' ' || lt_significance
                                                            AS evidence_detail,
    CAST(planned_lead_time_days AS VARCHAR)                 AS current_setting,
    CAST(CAST(CEIL(lt_actual_mean) AS INTEGER) AS VARCHAR)  AS recommended_setting,
    'planned_lead_time_days'                                AS parameter_name,
    messages_52w
FROM base
-- GATE 1  evidence: enough deliveries to compute a sample SD at all
WHERE receipts_n >= lead_time_min_receipts
-- GATE 2  significance: the gap is distinguishable from sampling noise.
--         Replaces a flat minimum-receipt count, which treated a steady
--         supplier and an erratic one as carrying equal evidence.
  AND planned_outside_ci
  AND lt_significance IN ('p<0.05', 'p<0.01')
-- GATE 3  materiality: the gap is big enough to be worth re-planning.
--         Significance alone is not a reason to act; with 40 deliveries a
--         2-day drift on a 60-day lead time is significant and irrelevant.
--         Both a relative AND an absolute bar, because percentage drift is
--         unstable on short lead times: 1.6 days on a 7-day lead time is
--         23% and still not worth anyone's afternoon.
  AND lt_drift_pct > lead_time_drift_threshold
  AND ABS(lt_gap_days) >= lead_time_drift_days_threshold

UNION ALL

-- RULE 2 ---- MOQ far above real consumption -------------------------------
SELECT
    part_id, plant_id, plant_name, commodity, abc_class, planner_id,
    supplier_id, supplier_name, supplier_country, supplier_region,
    'OVERSIZED_MOQ',
    'Minimum order quantity covers far more demand than the part consumes',
    CASE WHEN rec_cancel = 1 OR rec_de_expedite = 1 OR rec_resched_out = 1
         THEN 'HIGH' ELSE 'MEDIUM' END,
    'moq_months_of_demand',
    ROUND(moq_months_of_demand, 2),
    'MOQ ' || moq || ' = ' || ROUND(moq_months_of_demand, 1)
        || ' months of demand (avg monthly ' || ROUND(avg_monthly_demand, 0) || ')',
    CAST(moq AS VARCHAR),
    CAST(GREATEST(1, CAST(ROUND(avg_monthly_demand) AS INTEGER)) AS VARCHAR),
    'moq',
    messages_52w
FROM base
WHERE avg_monthly_demand > 0
  AND moq_months_of_demand > moq_months_threshold

UNION ALL

-- RULE 3 ---- safety stock set under a different demand regime -------------
SELECT
    part_id, plant_id, plant_name, commodity, abc_class, planner_id,
    supplier_id, supplier_name, supplier_country, supplier_region,
    'STALE_SAFETY_STOCK',
    'Safety stock was last reviewed before demand variability changed',
    CASE WHEN rec_expedite = 1 OR rec_resched_in = 1
         THEN 'HIGH' ELSE 'MEDIUM' END,
    'cv_shift_pct',
    ROUND(cv_shift_pct * 100, 1),
    'reviewed ' || ss_review_age_days || ' days ago; demand CV moved from '
        || ROUND(cv_baseline, 3) || ' to ' || ROUND(cv_recent, 3)
        || ' (baseline: ' || cv_baseline_source || ')',
    CAST(safety_stock_qty AS VARCHAR),
    CAST(GREATEST(0, CAST(ROUND(
        1.6449 * COALESCE(sd_weekly_recent, 0)
        * SQRT(GREATEST(CEIL(COALESCE(lt_actual_mean, planned_lead_time_days)) / 7.0, 0.2))
    ) AS INTEGER)) AS VARCHAR),
    'safety_stock_qty',
    messages_52w
FROM base
WHERE ss_review_age_days > ss_review_stale_days
  AND cv_baseline IS NOT NULL
  AND cv_recent IS NOT NULL
  AND cv_shift_pct > ss_cv_shift_threshold

UNION ALL

-- RULE 4 ---- lot size / rounding value forces oversized orders ------------
SELECT
    part_id, plant_id, plant_name, commodity, abc_class, planner_id,
    supplier_id, supplier_name, supplier_country, supplier_region,
    'WRONG_LOT_SIZE',
    'Lot size / rounding value forces orders larger than demand needs',
    CASE WHEN rec_resched_out = 1 OR rec_de_expedite = 1
         THEN 'HIGH' ELSE 'MEDIUM' END,
    'lot_months_of_demand',
    ROUND(lot_months_of_demand, 2),
    'lot size ' || lot_size || ' = ' || ROUND(lot_months_of_demand, 1)
        || ' months of demand',
    CAST(lot_size AS VARCHAR),
    CAST(GREATEST(1, CAST(ROUND(avg_monthly_demand * 0.5) AS INTEGER)) AS VARCHAR),
    'lot_size',
    messages_52w
FROM base
WHERE avg_monthly_demand > 0
  AND lot_months_of_demand > lot_size_months_threshold

UNION ALL

-- RULE 5 ---- PFEP record incomplete (pure data-quality rule) --------------
SELECT
    part_id, plant_id, plant_name, commodity, abc_class, planner_id,
    supplier_id, supplier_name, supplier_country, supplier_region,
    'PFEP_INCOMPLETE',
    'PFEP record is missing attributes needed to plan material flow',
    'HIGH',
    'missing_attribute_count',
    CAST(
        (CASE WHEN pack_size IS NULL THEN 1 ELSE 0 END)
      + (CASE WHEN storage_location IS NULL THEN 1 ELSE 0 END)
      + (CASE WHEN delivery_frequency IS NULL THEN 1 ELSE 0 END) AS DOUBLE),
    CONCAT_WS(', ',
        CASE WHEN pack_size IS NULL          THEN 'pack_size' END,
        CASE WHEN storage_location IS NULL   THEN 'storage_location' END,
        CASE WHEN delivery_frequency IS NULL THEN 'delivery_frequency' END
    ) || ' missing',
    'incomplete',
    'populate from PFEP standard',
    'pfep_attributes',
    messages_52w
FROM base
WHERE pack_size IS NULL
   OR storage_location IS NULL
   OR delivery_frequency IS NULL;

-- ---------------------------------------------------------------------------
-- 3.2b  LEAD-TIME WATCHLIST  (the Control phase, and an honesty mechanism)
--
--       Two kinds of drift that deliberately do NOT reach the action list:
--
--       MONITOR  - significant and real, but below the 20% materiality bar.
--                  Not worth re-planning today; worth watching, because this
--                  is what an action-list item looks like three months
--                  before it becomes one.
--
--       INSUFFICIENT_EVIDENCE
--                - the measured gap is large but the confidence interval is
--                  too wide to act on, almost always a part with very few
--                  deliveries. The honest answer is "we don't know yet, go
--                  get more data", not a parameter change.
--
--       Keeping these out of gold_root_cause is what stops the action list
--       filling up with items a planner cannot defend.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE TABLE gold_lead_time_watchlist AS
SELECT
    p.part_id,
    p.plant_id,
    p.plant_name,
    p.commodity,
    p.abc_class,
    p.planner_id,
    p.supplier_id,
    p.supplier_name,
    p.supplier_country,
    p.supplier_region,
    p.reliability_tier,

    p.planned_lead_time_days,
    ROUND(p.lt_actual_mean, 1)                      AS lt_actual_mean,
    ROUND(p.lt_actual_sd, 1)                        AS lt_actual_sd,
    p.receipts_n,
    ROUND(p.lt_drift_pct * 100, 1)                  AS lt_drift_pct,
    ROUND(p.lt_t_stat, 2)                           AS lt_t_stat,
    p.lt_significance,
    ROUND(p.lt_ci_low, 1)                           AS lt_ci_low,
    ROUND(p.lt_ci_high, 1)                          AS lt_ci_high,
    ROUND(p.lt_standard_error, 2)                   AS lt_standard_error,

    CASE
        WHEN p.lt_drift_pct > rc.lead_time_drift_threshold
             AND (p.lt_significance NOT IN ('p<0.05', 'p<0.01')
                  OR NOT p.planned_outside_ci)
        THEN 'INSUFFICIENT_EVIDENCE'
        ELSE 'MONITOR'
    END                                             AS watch_reason,

    CASE
        WHEN p.lt_drift_pct > rc.lead_time_drift_threshold
             AND (p.lt_significance NOT IN ('p<0.05', 'p<0.01')
                  OR NOT p.planned_outside_ci)
        THEN 'measured drift ' || ROUND(p.lt_drift_pct * 100, 1)
             || '% but only ' || p.receipts_n
             || ' receipts; 95% CI ' || ROUND(p.lt_ci_low, 1) || '-'
             || ROUND(p.lt_ci_high, 1) || 'd still contains planned '
             || p.planned_lead_time_days || 'd'
        ELSE 'drift ' || ROUND(p.lt_drift_pct * 100, 1) || '% is '
             || p.lt_significance || ' but under the 20% action threshold'
    END                                             AS watch_detail,

    -- how many more deliveries would be needed to resolve an
    -- insufficient-evidence case at the current observed effect size
    CASE
        WHEN ABS(p.lt_actual_mean - p.planned_lead_time_days) > 0
        THEN CEIL(
                POWER(
                    1.96 * p.lt_actual_sd
                    / ABS(p.lt_actual_mean - p.planned_lead_time_days), 2
                )
             )
        ELSE NULL
    END                                             AS receipts_needed_est
FROM silver_planning_record p
CROSS JOIN ref_run_control rc
WHERE p.receipts_n >= 2
  AND p.lt_drift_pct IS NOT NULL
  AND (
        -- significant but immaterial
        (p.lt_drift_pct > rc.lead_time_monitor_threshold
         AND p.lt_drift_pct <= rc.lead_time_drift_threshold
         AND p.lt_significance IN ('p<0.05', 'p<0.01')
         AND p.planned_outside_ci)
     OR -- material but not significant
        (p.lt_drift_pct > rc.lead_time_drift_threshold
         AND (p.lt_significance NOT IN ('p<0.05', 'p<0.01')
              OR NOT p.planned_outside_ci))
      );

-- ---------------------------------------------------------------------------
-- 3.3  Cost impact per detected root cause
--      excess inventory tied up + expedite freight + shortage exposure
-- ---------------------------------------------------------------------------
CREATE OR REPLACE TABLE gold_cost_impact AS
WITH
-- A record can have two causes that both explain expedites (drifted lead
-- time AND stale safety stock). The freight was spent once, so split it
-- across the causes that claim it instead of counting it twice.
expedite_claims AS (
    SELECT part_id, plant_id, COUNT(*) AS expedite_claim_count
    FROM gold_root_cause
    WHERE root_cause_code IN ('STALE_LEAD_TIME', 'STALE_SAFETY_STOCK')
    GROUP BY part_id, plant_id
),
j AS (
    SELECT
        rc.part_id, rc.plant_id, rc.root_cause_code, rc.confidence,
        rc.parameter_name, rc.plant_name, rc.commodity, rc.abc_class,
        rc.planner_id, rc.supplier_id, rc.supplier_name,
        rc.supplier_country, rc.supplier_region,
        r.unit_cost_inr,
        r.order_qty_current, r.order_qty_recommended,
        r.safety_stock_current, r.safety_stock_recommended,
        r.lead_time_current, r.lead_time_recommended,
        r.moq_current, r.moq_recommended,
        r.lot_size_current, r.lot_size_recommended,
        COALESCE(rp.expedite_messages_52w, 0) AS expedite_events,
        COALESCE(xc.expedite_claim_count, 1)  AS expedite_claim_count,
        ec.expedite_cost_inr,
        ctl.inventory_carrying_rate,
        ctl.shortage_penalty_multiplier
    FROM gold_root_cause rc
    JOIN gold_parameter_recommendation r
      ON r.part_id = rc.part_id AND r.plant_id = rc.plant_id
    LEFT JOIN silver_recurrence_pivot rp
      ON rp.part_id = rc.part_id AND rp.plant_id = rc.plant_id
    LEFT JOIN expedite_claims xc
      ON xc.part_id = rc.part_id AND xc.plant_id = rc.plant_id
    LEFT JOIN ref_expedite_cost ec
      ON ec.region = rc.supplier_region
    CROSS JOIN ref_run_control ctl
)
SELECT
    *,
    -- excess cycle stock: half the oversized order quantity sits as inventory
    CASE WHEN root_cause_code IN ('OVERSIZED_MOQ', 'WRONG_LOT_SIZE')
         THEN GREATEST(0, (order_qty_current - order_qty_recommended) / 2.0)
              * unit_cost_inr
         ELSE 0 END                                     AS excess_cycle_stock_inr,

    -- excess (or deficient) safety stock
    CASE WHEN root_cause_code = 'STALE_SAFETY_STOCK'
         THEN GREATEST(0, safety_stock_current - safety_stock_recommended)
              * unit_cost_inr
         ELSE 0 END                                     AS excess_safety_stock_inr,

    -- expedite freight actually burned over the last 52 weeks
    CASE WHEN root_cause_code IN ('STALE_LEAD_TIME', 'STALE_SAFETY_STOCK')
         THEN expedite_events * COALESCE(expedite_cost_inr, 8000)
              / expedite_claim_count
         ELSE 0 END                                     AS expedite_freight_inr,

    -- shortage exposure where the parameter leaves us under-covered
    CASE WHEN root_cause_code = 'STALE_SAFETY_STOCK'
         THEN GREATEST(0, safety_stock_recommended - safety_stock_current)
              * unit_cost_inr * shortage_penalty_multiplier
         WHEN root_cause_code = 'STALE_LEAD_TIME'
              AND lead_time_recommended > lead_time_current
         THEN (lead_time_recommended - lead_time_current) / 7.0
              * order_qty_recommended * unit_cost_inr * 0.15
         ELSE 0 END                                     AS shortage_exposure_inr
FROM j;

-- total impact, used for ranking
CREATE OR REPLACE TABLE gold_cost_impact_ranked AS
SELECT
    *,
    excess_cycle_stock_inr + excess_safety_stock_inr
        + expedite_freight_inr + shortage_exposure_inr   AS total_impact_inr,
    (excess_cycle_stock_inr + excess_safety_stock_inr)
        * inventory_carrying_rate                        AS annual_carrying_cost_inr,
    ROW_NUMBER() OVER (
        ORDER BY excess_cycle_stock_inr + excess_safety_stock_inr
                 + expedite_freight_inr + shortage_exposure_inr DESC
    )                                                    AS impact_rank
FROM gold_cost_impact;

-- ---------------------------------------------------------------------------
-- 3.4  PFEP health score per planning record (0-100)
--      Completeness AND accuracy, which is the point the JD makes about
--      master data management.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE TABLE gold_pfep_health AS
SELECT
    p.part_id,
    p.plant_id,
    p.plant_name,
    p.commodity,
    p.abc_class,
    p.planner_id,
    p.supplier_id,
    p.supplier_name,
    p.supplier_region,

    -- completeness (60 points)
    CASE WHEN p.pack_size          IS NOT NULL THEN 15 ELSE 0 END
  + CASE WHEN p.storage_location   IS NOT NULL THEN 15 ELSE 0 END
  + CASE WHEN p.delivery_frequency IS NOT NULL THEN 15 ELSE 0 END
  + CASE WHEN p.planned_lead_time_days > 0     THEN 15 ELSE 0 END
                                                        AS completeness_score,

    -- accuracy (40 points)
    CASE WHEN COALESCE(p.lt_drift_pct, 1) <= 0.20 THEN 15 ELSE 0 END
  + CASE WHEN COALESCE(p.moq_months_of_demand, 99) <= 3.0 THEN 10 ELSE 0 END
  + CASE WHEN COALESCE(p.lot_months_of_demand, 99) <= 1.5 THEN 5 ELSE 0 END
  + CASE WHEN p.ss_review_age_days <= 365 THEN 10 ELSE 0 END
                                                        AS accuracy_score,

    (CASE WHEN p.pack_size          IS NOT NULL THEN 15 ELSE 0 END
   + CASE WHEN p.storage_location   IS NOT NULL THEN 15 ELSE 0 END
   + CASE WHEN p.delivery_frequency IS NOT NULL THEN 15 ELSE 0 END
   + CASE WHEN p.planned_lead_time_days > 0     THEN 15 ELSE 0 END
   + CASE WHEN COALESCE(p.lt_drift_pct, 1) <= 0.20 THEN 15 ELSE 0 END
   + CASE WHEN COALESCE(p.moq_months_of_demand, 99) <= 3.0 THEN 10 ELSE 0 END
   + CASE WHEN COALESCE(p.lot_months_of_demand, 99) <= 1.5 THEN 5 ELSE 0 END
   + CASE WHEN p.ss_review_age_days <= 365 THEN 10 ELSE 0 END)
                                                        AS pfep_health_score,

    CASE
        WHEN (CASE WHEN p.pack_size IS NOT NULL THEN 15 ELSE 0 END
            + CASE WHEN p.storage_location IS NOT NULL THEN 15 ELSE 0 END
            + CASE WHEN p.delivery_frequency IS NOT NULL THEN 15 ELSE 0 END
            + CASE WHEN p.planned_lead_time_days > 0 THEN 15 ELSE 0 END
            + CASE WHEN COALESCE(p.lt_drift_pct, 1) <= 0.20 THEN 15 ELSE 0 END
            + CASE WHEN COALESCE(p.moq_months_of_demand, 99) <= 3.0 THEN 10 ELSE 0 END
            + CASE WHEN COALESCE(p.lot_months_of_demand, 99) <= 1.5 THEN 5 ELSE 0 END
            + CASE WHEN p.ss_review_age_days <= 365 THEN 10 ELSE 0 END) >= 90
        THEN 'Healthy'
        WHEN (CASE WHEN p.pack_size IS NOT NULL THEN 15 ELSE 0 END
            + CASE WHEN p.storage_location IS NOT NULL THEN 15 ELSE 0 END
            + CASE WHEN p.delivery_frequency IS NOT NULL THEN 15 ELSE 0 END
            + CASE WHEN p.planned_lead_time_days > 0 THEN 15 ELSE 0 END
            + CASE WHEN COALESCE(p.lt_drift_pct, 1) <= 0.20 THEN 15 ELSE 0 END
            + CASE WHEN COALESCE(p.moq_months_of_demand, 99) <= 3.0 THEN 10 ELSE 0 END
            + CASE WHEN COALESCE(p.lot_months_of_demand, 99) <= 1.5 THEN 5 ELSE 0 END
            + CASE WHEN p.ss_review_age_days <= 365 THEN 10 ELSE 0 END) >= 70
        THEN 'At risk'
        ELSE 'Poor'
    END                                                 AS pfep_health_band,

    p.pack_size, p.storage_location, p.delivery_frequency,
    p.planned_lead_time_days, p.moq, p.lot_size, p.safety_stock_qty,
    p.ss_review_age_days,
    ROUND(COALESCE(p.lt_drift_pct, 0) * 100, 1)         AS lt_drift_pct,
    ROUND(COALESCE(p.moq_months_of_demand, 0), 2)       AS moq_months_of_demand,
    COALESCE(rp.messages_52w, 0)                        AS messages_52w,
    COALESCE(rp.recurring_type_count, 0)                AS recurring_type_count
FROM silver_planning_record p
LEFT JOIN silver_recurrence_pivot rp
       ON rp.part_id = p.part_id AND rp.plant_id = p.plant_id;

-- ---------------------------------------------------------------------------
-- 3.5  Action list — the top parameter fixes ranked by money
-- ---------------------------------------------------------------------------
CREATE OR REPLACE TABLE gold_action_list AS
SELECT
    impact_rank,
    part_id,
    plant_id,
    plant_name,
    commodity,
    abc_class,
    planner_id,
    supplier_name,
    supplier_country,
    supplier_region,
    root_cause_code,
    parameter_name,
    confidence,
    CASE parameter_name
        WHEN 'planned_lead_time_days' THEN CAST(lead_time_current AS VARCHAR)
        WHEN 'moq'                    THEN CAST(moq_current AS VARCHAR)
        WHEN 'lot_size'               THEN CAST(lot_size_current AS VARCHAR)
        WHEN 'safety_stock_qty'       THEN CAST(safety_stock_current AS VARCHAR)
        ELSE 'incomplete'
    END                                                 AS current_setting,
    CASE parameter_name
        WHEN 'planned_lead_time_days' THEN CAST(lead_time_recommended AS VARCHAR)
        WHEN 'moq'                    THEN CAST(moq_recommended AS VARCHAR)
        WHEN 'lot_size'               THEN CAST(lot_size_recommended AS VARCHAR)
        WHEN 'safety_stock_qty'       THEN CAST(safety_stock_recommended AS VARCHAR)
        ELSE 'populate PFEP'
    END                                                 AS recommended_setting,
    ROUND(excess_cycle_stock_inr)                       AS excess_cycle_stock_inr,
    ROUND(excess_safety_stock_inr)                      AS excess_safety_stock_inr,
    ROUND(expedite_freight_inr)                         AS expedite_freight_inr,
    ROUND(shortage_exposure_inr)                        AS shortage_exposure_inr,
    ROUND(total_impact_inr)                             AS total_impact_inr,
    ROUND(annual_carrying_cost_inr)                     AS annual_carrying_cost_inr
FROM gold_cost_impact_ranked
ORDER BY impact_rank;

-- ---------------------------------------------------------------------------
-- 3.6  Exception heatmap fact: part x exception type x week
-- ---------------------------------------------------------------------------
CREATE OR REPLACE TABLE gold_exception_heatmap AS
SELECT
    m.part_id,
    m.plant_id,
    pl.plant_name,
    m.exception_type,
    m.mrp_run_date                                      AS week_start_date,
    DATE_TRUNC('month', m.mrp_run_date)                 AS month_start_date,
    EXTRACT(year FROM m.mrp_run_date)                   AS year_num,
    EXTRACT(week FROM m.mrp_run_date)                   AS week_num,
    COUNT(*)                                            AS message_count,
    AVG(m.days_deviation)                               AS avg_days_deviation,
    SUM(m.exception_qty)                                AS exception_qty,
    MAX(COALESCE(er.is_recurring, FALSE))               AS is_recurring,
    MAX(COALESCE(er.weeks_fired, 0))                    AS weeks_fired_52w,
    ANY_VALUE(m.planner_id)                             AS planner_id
FROM bronze_mrp_exception_messages m
JOIN bronze_dim_plant pl ON pl.plant_id = m.plant_id
LEFT JOIN silver_exception_recurrence er
       ON er.part_id = m.part_id
      AND er.plant_id = m.plant_id
      AND er.exception_type = m.exception_type
GROUP BY m.part_id, m.plant_id, pl.plant_name, m.exception_type, m.mrp_run_date;

-- ---------------------------------------------------------------------------
-- 3.7  What-if: inventory value required at each target service level
--      safety stock = z * sigma_weekly * sqrt(lead time in weeks)
--      This is the inventory-vs-service trade-off curve.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE TABLE gold_whatif_service_level AS
SELECT
    r.part_id,
    r.plant_id,
    r.plant_name,
    r.commodity,
    r.abc_class,
    r.supplier_region,
    z.service_level,
    z.z_value,
    r.unit_cost_inr,
    r.lead_time_recommended,
    r.sd_weekly_recent,
    CAST(ROUND(
        z.z_value * COALESCE(r.sd_weekly_recent, 0)
        * SQRT(GREATEST(r.lead_time_recommended / 7.0, 0.2))
    ) AS INTEGER)                                       AS safety_stock_qty_at_sl,
    ROUND(
        z.z_value * COALESCE(r.sd_weekly_recent, 0)
        * SQRT(GREATEST(r.lead_time_recommended / 7.0, 0.2))
        * r.unit_cost_inr
    )                                                   AS safety_stock_value_at_sl,
    -- same curve, but on the CURRENT (drifted) lead time, to show what the
    -- bad master data costs you at any service level
    ROUND(
        z.z_value * COALESCE(r.sd_weekly_recent, 0)
        * SQRT(GREATEST(r.lead_time_current / 7.0, 0.2))
        * r.unit_cost_inr
    )                                                   AS safety_stock_value_current_lt
FROM gold_parameter_recommendation r
CROSS JOIN ref_service_level_z z;

-- ---------------------------------------------------------------------------
-- 3.8  DMAIC "Measure" KPIs — the control panel
-- ---------------------------------------------------------------------------
CREATE OR REPLACE TABLE gold_kpi_summary AS
WITH planning AS (
    SELECT COUNT(*) AS planning_records FROM silver_planning_record
),
parts AS (
    SELECT COUNT(DISTINCT part_id) AS distinct_parts FROM silver_planning_record
),
rec AS (
    SELECT
        COUNT(DISTINCT part_id || '|' || plant_id) AS records_with_recurring
    FROM silver_exception_recurrence
    WHERE is_recurring
),
msg AS (
    SELECT COUNT(*) AS messages_52w FROM silver_exception_recurrence
),
money AS (
    SELECT
        SUM(excess_cycle_stock_inr + excess_safety_stock_inr) AS excess_inventory_inr,
        SUM(expedite_freight_inr)                             AS expedite_freight_inr,
        SUM(shortage_exposure_inr)                            AS shortage_exposure_inr,
        SUM(total_impact_inr)                                 AS total_impact_inr
    FROM gold_cost_impact_ranked
),
health AS (
    SELECT AVG(pfep_health_score) AS avg_pfep_health FROM gold_pfep_health
),
causes AS (
    SELECT COUNT(*) AS detections,
           SUM(CASE WHEN confidence = 'HIGH' THEN 1 ELSE 0 END) AS high_conf_detections
    FROM gold_root_cause
)
SELECT
    p.planning_records,
    pt.distinct_parts,
    r.records_with_recurring,
    ROUND(r.records_with_recurring * 100.0 / p.planning_records, 1)
                                                AS recurring_exceptions_per_100_records,
    c.detections,
    c.high_conf_detections,
    ROUND(h.avg_pfep_health, 1)                 AS avg_pfep_health_score,
    ROUND(m.excess_inventory_inr)               AS excess_inventory_inr,
    ROUND(m.expedite_freight_inr)               AS expedite_freight_inr,
    ROUND(m.shortage_exposure_inr)              AS shortage_exposure_inr,
    ROUND(m.total_impact_inr)                   AS total_impact_inr,
    ROUND(m.total_impact_inr / 10000000.0, 2)   AS total_impact_inr_cr
FROM planning p
CROSS JOIN parts pt
CROSS JOIN rec r
CROSS JOIN msg mg
CROSS JOIN money m
CROSS JOIN health h
CROSS JOIN causes c;
