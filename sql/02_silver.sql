-- ===========================================================================
-- SILVER LAYER
-- Conformed, cleaned, enriched facts. This is where the measurement happens:
--   * what lead time does the supplier ACTUALLY deliver (vs what is planned)
--   * what does demand ACTUALLY look like (level + variability, then vs now)
--   * which exceptions ACTUALLY keep coming back (gap-and-islands streaks)
-- No judgements yet — silver measures, gold concludes.
-- ===========================================================================

-- ---------------------------------------------------------------------------
-- 2.1  Receipt-level lead time, with per-part moving average and recency rank
-- ---------------------------------------------------------------------------
CREATE OR REPLACE TABLE silver_receipt_lead_time AS
SELECT
    r.receipt_id,
    r.po_id,
    r.part_id,
    r.plant_id,
    r.supplier_id,
    p.order_date,
    p.promised_date,
    r.receipt_date,
    r.qty_received,
    p.qty_ordered,

    DATE_DIFF('day', p.order_date, r.receipt_date)      AS actual_lead_time_days,
    DATE_DIFF('day', p.promised_date, r.receipt_date)   AS schedule_variance_days,
    CASE WHEN r.receipt_date <= p.promised_date THEN 1 ELSE 0 END AS on_time_flag,

    -- newest receipt = 1, so "last N deliveries" is a simple filter downstream
    ROW_NUMBER() OVER (
        PARTITION BY r.part_id, r.plant_id
        ORDER BY r.receipt_date DESC
    )                                                   AS recency_rank,

    -- 6-delivery trailing mean: shows drift building before it is obvious
    AVG(DATE_DIFF('day', p.order_date, r.receipt_date)) OVER (
        PARTITION BY r.part_id, r.plant_id
        ORDER BY r.receipt_date
        ROWS BETWEEN 5 PRECEDING AND CURRENT ROW
    )                                                   AS lead_time_ma6,

    -- previous delivery's lead time, for delivery-to-delivery instability
    LAG(DATE_DIFF('day', p.order_date, r.receipt_date)) OVER (
        PARTITION BY r.part_id, r.plant_id
        ORDER BY r.receipt_date
    )                                                   AS prev_lead_time_days
FROM bronze_po_receipts r
JOIN bronze_purchase_orders p ON p.po_id = r.po_id;

-- ---------------------------------------------------------------------------
-- 2.2  Lead-time performance aggregated to the planning grain
-- ---------------------------------------------------------------------------
CREATE OR REPLACE TABLE silver_lead_time_stats AS
SELECT
    part_id,
    plant_id,
    ANY_VALUE(supplier_id)                              AS supplier_id,
    COUNT(*)                                            AS receipts_n,

    AVG(actual_lead_time_days)                          AS lt_actual_mean,
    STDDEV_SAMP(actual_lead_time_days)                  AS lt_actual_sd,
    MIN(actual_lead_time_days)                          AS lt_actual_min,
    MAX(actual_lead_time_days)                          AS lt_actual_max,
    QUANTILE_CONT(actual_lead_time_days, 0.90)          AS lt_actual_p90,

    -- recent (last 12 deliveries) vs the full history: is it drifting?
    AVG(CASE WHEN recency_rank <= 12 THEN actual_lead_time_days END)
                                                        AS lt_recent_mean,
    AVG(CASE WHEN recency_rank >  12 THEN actual_lead_time_days END)
                                                        AS lt_prior_mean,

    AVG(on_time_flag) * 100.0                           AS otd_pct,
    AVG(ABS(actual_lead_time_days - prev_lead_time_days))
                                                        AS lt_instability_days,
    MAX(receipt_date)                                   AS last_receipt_date
FROM silver_receipt_lead_time
GROUP BY part_id, plant_id;

-- ---------------------------------------------------------------------------
-- 2.3  Demand level and variability, including "then vs now"
--      The safety-stock review date splits the series: variability at the
--      time the parameter was set, versus variability today.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE TABLE silver_demand_stats AS
WITH d AS (
    SELECT
        dh.part_id,
        dh.plant_id,
        dh.week_start_date,
        dh.qty_issued,
        pm.safety_stock_review_date,
        ROW_NUMBER() OVER (
            PARTITION BY dh.part_id, dh.plant_id
            ORDER BY dh.week_start_date DESC
        ) AS week_rank_desc,
        ROW_NUMBER() OVER (
            PARTITION BY dh.part_id, dh.plant_id
            ORDER BY dh.week_start_date ASC
        ) AS week_rank_asc
    FROM bronze_demand_history dh
    JOIN bronze_part_master pm
      ON pm.part_id = dh.part_id AND pm.plant_id = dh.plant_id
)
SELECT
    part_id,
    plant_id,
    COUNT(*)                                            AS weeks_of_history,

    AVG(qty_issued)                                     AS avg_weekly_demand,
    STDDEV_SAMP(qty_issued)                             AS sd_weekly_demand,
    AVG(qty_issued) * 4.33                              AS avg_monthly_demand,
    SUM(qty_issued)                                     AS total_demand_qty,
    STDDEV_SAMP(qty_issued) / NULLIF(AVG(qty_issued), 0) AS cv_all,

    -- last 26 weeks = "now"
    AVG(CASE WHEN week_rank_desc <= 26 THEN qty_issued END)
                                                        AS avg_weekly_recent,
    STDDEV_SAMP(CASE WHEN week_rank_desc <= 26 THEN qty_issued END)
                                                        AS sd_weekly_recent,
    STDDEV_SAMP(CASE WHEN week_rank_desc <= 26 THEN qty_issued END)
        / NULLIF(AVG(CASE WHEN week_rank_desc <= 26 THEN qty_issued END), 0)
                                                        AS cv_recent,

    -- everything up to the day the safety stock was last reviewed = "then"
    AVG(CASE WHEN week_start_date <= safety_stock_review_date THEN qty_issued END)
                                                        AS avg_weekly_at_review,
    STDDEV_SAMP(CASE WHEN week_start_date <= safety_stock_review_date THEN qty_issued END)
                                                        AS sd_weekly_at_review,
    STDDEV_SAMP(CASE WHEN week_start_date <= safety_stock_review_date THEN qty_issued END)
        / NULLIF(AVG(CASE WHEN week_start_date <= safety_stock_review_date THEN qty_issued END), 0)
                                                        AS cv_at_review,

    -- Fallback baseline: the first 26 weeks we hold. Needed when the review
    -- date predates our history window, in which case "variability at the
    -- time of review" is unknowable and the oldest data we have is the best
    -- available proxy.
    STDDEV_SAMP(CASE WHEN week_rank_asc <= 26 THEN qty_issued END)
        / NULLIF(AVG(CASE WHEN week_rank_asc <= 26 THEN qty_issued END), 0)
                                                        AS cv_early
FROM d
GROUP BY part_id, plant_id;

-- ---------------------------------------------------------------------------
-- 2.4  Exception recurrence  (gap-and-islands)
--      A planner clearing the same message week after week is the real
--      signal. Distinct weeks fired + longest consecutive streak, inside a
--      rolling 52-week window.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE TABLE silver_exception_recurrence AS
WITH bounds AS (
    SELECT MAX(mrp_run_date) AS max_run_date
    FROM bronze_mrp_exception_messages
),
weekly AS (
    SELECT
        m.part_id,
        m.plant_id,
        m.exception_type,
        m.mrp_run_date,
        COUNT(*)                   AS messages_in_week,
        AVG(m.days_deviation)      AS avg_days_deviation
    FROM bronze_mrp_exception_messages m
    CROSS JOIN bounds b
    WHERE m.mrp_run_date > b.max_run_date - INTERVAL '364 days'
    GROUP BY m.part_id, m.plant_id, m.exception_type, m.mrp_run_date
),
seq AS (
    SELECT
        *,
        DATE_DIFF(
            'week',
            LAG(mrp_run_date) OVER (
                PARTITION BY part_id, plant_id, exception_type
                ORDER BY mrp_run_date
            ),
            mrp_run_date
        ) AS weeks_since_prev
    FROM weekly
),
islands AS (
    SELECT
        *,
        SUM(CASE WHEN weeks_since_prev = 1 THEN 0 ELSE 1 END) OVER (
            PARTITION BY part_id, plant_id, exception_type
            ORDER BY mrp_run_date
            ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
        ) AS island_id
    FROM seq
),
streaks AS (
    SELECT
        part_id, plant_id, exception_type, island_id,
        COUNT(*) AS streak_weeks
    FROM islands
    GROUP BY part_id, plant_id, exception_type, island_id
),
-- collapse islands to one row per series BEFORE joining, otherwise the
-- weekly rows fan out by the number of islands and every message count
-- is multiplied.
streak_max AS (
    SELECT
        part_id, plant_id, exception_type,
        MAX(streak_weeks) AS max_consecutive_weeks,
        COUNT(*)          AS episode_count
    FROM streaks
    GROUP BY part_id, plant_id, exception_type
),
agg AS (
    SELECT
        part_id,
        plant_id,
        exception_type,
        COUNT(DISTINCT mrp_run_date)    AS weeks_fired,
        SUM(messages_in_week)           AS total_messages,
        AVG(avg_days_deviation)         AS avg_days_deviation,
        MIN(mrp_run_date)               AS first_seen,
        MAX(mrp_run_date)               AS last_seen
    FROM weekly
    GROUP BY part_id, plant_id, exception_type
)
SELECT
    a.part_id,
    a.plant_id,
    a.exception_type,
    a.weeks_fired,
    a.total_messages,
    a.avg_days_deviation,
    s.max_consecutive_weeks,
    s.episode_count,
    a.first_seen,
    a.last_seen,
    -- the recurrence verdict: a message a planner keeps re-clearing
    CASE
        WHEN a.weeks_fired >= 12 OR s.max_consecutive_weeks >= 4
        THEN TRUE ELSE FALSE
    END                                 AS is_recurring
FROM agg a
JOIN streak_max s
  ON s.part_id = a.part_id
 AND s.plant_id = a.plant_id
 AND s.exception_type = a.exception_type;

-- ---------------------------------------------------------------------------
-- 2.5  One row per planning record: master data + measured reality
--      This is the table the root-cause rules read.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE TABLE silver_planning_record AS
SELECT
    pm.part_id,
    pm.plant_id,
    pm.commodity,
    pm.abc_class,
    pm.planner_id,
    pm.unit_cost_inr,
    pm.primary_supplier_id                              AS supplier_id,
    s.supplier_name,
    s.country                                           AS supplier_country,
    s.region                                            AS supplier_region,
    s.reliability_tier,
    pl.plant_name,

    -- master data as currently maintained
    pm.planned_lead_time_days,
    pm.moq,
    pm.lot_size,
    pm.safety_stock_qty,
    pm.safety_stock_review_date,
    pm.pack_size,
    pm.storage_location,
    pm.delivery_frequency,

    -- measured reality
    lt.receipts_n,
    lt.lt_actual_mean,
    lt.lt_actual_sd,
    lt.lt_actual_p90,
    lt.lt_recent_mean,
    lt.lt_prior_mean,
    lt.otd_pct,
    lt.lt_instability_days,

    ds.avg_weekly_demand,
    ds.sd_weekly_demand,
    ds.avg_monthly_demand,
    ds.cv_all,
    ds.avg_weekly_recent,
    ds.sd_weekly_recent,
    ds.cv_recent,
    ds.cv_at_review,
    ds.cv_early,
    -- the baseline the stale-safety-stock rule compares against
    COALESCE(ds.cv_at_review, ds.cv_early)              AS cv_baseline,
    CASE WHEN ds.cv_at_review IS NULL THEN 'EARLY_HISTORY_PROXY'
         ELSE 'AT_REVIEW_DATE' END                      AS cv_baseline_source,

    -- derived gaps the rules key on
    lt.lt_actual_mean - pm.planned_lead_time_days       AS lt_gap_days,
    ABS(lt.lt_actual_mean - pm.planned_lead_time_days)
        / NULLIF(pm.planned_lead_time_days, 0)          AS lt_drift_pct,
    pm.moq / NULLIF(ds.avg_monthly_demand, 0)           AS moq_months_of_demand,
    pm.lot_size / NULLIF(ds.avg_monthly_demand, 0)      AS lot_months_of_demand,
    DATE_DIFF('day', pm.safety_stock_review_date, rc.as_of_date)
                                                        AS ss_review_age_days,
    ABS(ds.cv_recent - COALESCE(ds.cv_at_review, ds.cv_early))
        / NULLIF(COALESCE(ds.cv_at_review, ds.cv_early), 0)
                                                        AS cv_shift_pct,

    -- ---------------------------------------------------------------------
    -- Significance of the lead-time gap.
    -- One-sample t-test of the observed lead times against the planned
    -- value, which is a constant in the ERP rather than a second sample.
    --   se = s / sqrt(n)
    --   t  = (xbar - planned) / se
    -- A 6-day gap means something very different on a steady supplier with
    -- 40 deliveries than on an erratic one with 4.
    -- ---------------------------------------------------------------------
    lt.receipts_n - 1                                   AS lt_df,
    lt.lt_actual_sd / NULLIF(SQRT(lt.receipts_n), 0)     AS lt_standard_error,
    (lt.lt_actual_mean - pm.planned_lead_time_days)
        / NULLIF(lt.lt_actual_sd / NULLIF(SQRT(lt.receipts_n), 0), 0)
                                                        AS lt_t_stat,
    tc.t_crit_005,

    -- 95% confidence interval on the TRUE mean lead time
    lt.lt_actual_mean
        - tc.t_crit_005 * (lt.lt_actual_sd / NULLIF(SQRT(lt.receipts_n), 0))
                                                        AS lt_ci_low,
    lt.lt_actual_mean
        + tc.t_crit_005 * (lt.lt_actual_sd / NULLIF(SQRT(lt.receipts_n), 0))
                                                        AS lt_ci_high,

    -- p-value band. Exact p needs an inverse t CDF, which SQL lacks, so we
    -- report the tightest band the statistic clears.
    CASE
        WHEN lt.receipts_n < 3 OR lt.lt_actual_sd IS NULL
             OR lt.lt_actual_sd = 0                    THEN 'insufficient'
        WHEN ABS((lt.lt_actual_mean - pm.planned_lead_time_days)
                 / NULLIF(lt.lt_actual_sd / SQRT(lt.receipts_n), 0))
             >= tc.t_crit_001                          THEN 'p<0.01'
        WHEN ABS((lt.lt_actual_mean - pm.planned_lead_time_days)
                 / NULLIF(lt.lt_actual_sd / SQRT(lt.receipts_n), 0))
             >= tc.t_crit_005                          THEN 'p<0.05'
        WHEN ABS((lt.lt_actual_mean - pm.planned_lead_time_days)
                 / NULLIF(lt.lt_actual_sd / SQRT(lt.receipts_n), 0))
             >= tc.t_crit_010                          THEN 'p<0.10'
        ELSE 'ns'
    END                                                 AS lt_significance,

    -- does the planned lead time fall OUTSIDE the confidence interval?
    -- the same test, stated the way a planner can read it
    CASE
        WHEN lt.receipts_n < 3 OR lt.lt_actual_sd IS NULL THEN NULL
        WHEN pm.planned_lead_time_days <
               lt.lt_actual_mean - tc.t_crit_005
                   * (lt.lt_actual_sd / NULLIF(SQRT(lt.receipts_n), 0))
          OR pm.planned_lead_time_days >
               lt.lt_actual_mean + tc.t_crit_005
                   * (lt.lt_actual_sd / NULLIF(SQRT(lt.receipts_n), 0))
        THEN TRUE ELSE FALSE
    END                                                 AS planned_outside_ci,

    rc.as_of_date
FROM bronze_part_master pm
JOIN bronze_dim_supplier s ON s.supplier_id = pm.primary_supplier_id
JOIN bronze_dim_plant   pl ON pl.plant_id   = pm.plant_id
LEFT JOIN silver_lead_time_stats lt
       ON lt.part_id = pm.part_id AND lt.plant_id = pm.plant_id
LEFT JOIN silver_demand_stats ds
       ON ds.part_id = pm.part_id AND ds.plant_id = pm.plant_id
-- critical t for this record's degrees of freedom
LEFT JOIN ref_t_critical tc
       ON tc.df = LEAST(GREATEST(lt.receipts_n - 1, 1), 500)
CROSS JOIN ref_run_control rc;
