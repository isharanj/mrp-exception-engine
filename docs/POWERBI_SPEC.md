# Power BI build spec

Everything below is buildable from the CSVs in `data/gold/`. Load them with
**Get Data → Text/CSV**, then follow the model, measures and pages in order.

---

## 1. Star schema

The grain of MRP planning is **part × plant**, not part. That composite grain
is the single most important modelling decision in this report — get it wrong
and every measure double-counts across plants.

Create one surrogate key and use it as the only relationship column.

### Power Query step (apply to every table listed below)

```
= Table.AddColumn(Source, "planning_key",
      each [part_id] & "|" & [plant_id], type text)
```

### Tables and roles

| Table | Source CSV | Role | Grain |
|---|---|---|---|
| `dim_planning_record` | `silver_planning_record.csv` | **primary dimension** | part × plant |
| `dim_plant` | `bronze_dim_plant.csv` | dimension | plant |
| `dim_supplier` | `bronze_dim_supplier.csv` | dimension | supplier |
| `dim_date` | *created in DAX, see below* | date dimension | day |
| `dim_exception_type` | *created in DAX, see below* | dimension | exception type |
| `fct_exceptions` | `gold_exception_heatmap.csv` | fact | part × plant × type × week |
| `fct_root_cause` | `gold_cost_impact_ranked.csv` | fact | part × plant × root cause |
| `fct_pfep_health` | `gold_pfep_health.csv` | fact | part × plant |
| `fct_whatif` | `gold_whatif_service_level.csv` | fact | part × plant × service level |
| `fct_recurrence` | `silver_exception_recurrence.csv` | fact | part × plant × type |
| `fct_model_accuracy` | `gold_model_accuracy.csv` | fact | defect type × operating point |
| `fct_lead_time` | `silver_lead_time_stats.csv` | fact | part × plant |
| `fct_watchlist` | `gold_lead_time_watchlist.csv` | fact | part × plant |
| `fct_supplier_scorecard` | `bronze_supplier_scorecard.csv` | fact | supplier × quarter |

### Relationships

| From | To | Cardinality | Direction |
|---|---|---|---|
| `dim_planning_record[planning_key]` | `fct_exceptions[planning_key]` | 1 → * | single |
| `dim_planning_record[planning_key]` | `fct_root_cause[planning_key]` | 1 → * | single |
| `dim_planning_record[planning_key]` | `fct_pfep_health[planning_key]` | 1 → 1 | single |
| `dim_planning_record[planning_key]` | `fct_whatif[planning_key]` | 1 → * | single |
| `dim_planning_record[planning_key]` | `fct_recurrence[planning_key]` | 1 → * | single |
| `dim_planning_record[planning_key]` | `fct_lead_time[planning_key]` | 1 → 1 | single |
| `dim_plant[plant_id]` | `dim_planning_record[plant_id]` | 1 → * | single |
| `dim_supplier[supplier_id]` | `dim_planning_record[supplier_id]` | 1 → * | single |
| `dim_supplier[supplier_id]` | `fct_supplier_scorecard[supplier_id]` | 1 → * | single |
| `dim_date[Date]` | `fct_exceptions[week_start_date]` | 1 → * | single |
| `dim_exception_type[exception_type]` | `fct_exceptions[exception_type]` | 1 → * | single |
| `dim_exception_type[exception_type]` | `fct_recurrence[exception_type]` | 1 → * | single |

> Hide every `planning_key`, `part_id` and `plant_id` column on the **fact**
> side. Leave them visible only on `dim_planning_record`. This is what stops
> users slicing by the wrong copy of a field.

### Calculated tables

```dax
dim_date =
VAR MinD = MIN ( fct_exceptions[week_start_date] )
VAR MaxD = MAX ( fct_exceptions[week_start_date] )
RETURN
ADDCOLUMNS (
    CALENDAR ( MinD, MaxD ),
    "Year",        YEAR ( [Date] ),
    "Month",       FORMAT ( [Date], "MMM yyyy" ),
    "MonthSort",   YEAR ( [Date] ) * 100 + MONTH ( [Date] ),
    "ISO Week",    WEEKNUM ( [Date], 21 ),
    "Year-Week",   YEAR ( [Date] ) & "-W" & FORMAT ( WEEKNUM ( [Date], 21 ), "00" ),
    "Quarter",     "Q" & QUARTER ( [Date] )
)
```

Mark it as a date table on `[Date]`.

```dax
dim_exception_type =
DATATABLE (
    "exception_type", STRING,
    "direction",      STRING,
    "sort_order",     INTEGER,
    {
        { "EXPEDITE",       "Pull in",  1 },
        { "RESCHEDULE_IN",  "Pull in",  2 },
        { "DE_EXPEDITE",    "Push out", 3 },
        { "RESCHEDULE_OUT", "Push out", 4 },
        { "CANCEL",         "Remove",   5 }
    }
)
```

Sort `exception_type` by `sort_order`.

---

## 2. What-if parameter

**Modeling → New parameter → Numeric range.**

| Setting | Value |
|---|---|
| Name | `Target Service Level` |
| Minimum | `0.80` |
| Maximum | `0.99` |
| Increment | `0.01` |
| Default | `0.95` |

This generates the table `Target Service Level` with column
`Target Service Level[Target Service Level]` and the measure
`Target Service Level Value`.

---

## 3. DAX measures

Create a measure table (**Enter data** → blank table named `_Measures`) and
put everything below in it.

### 3.1 Exception volume and recurrence

```dax
Exception Messages = SUM ( fct_exceptions[message_count] )

Parts With Exceptions =
DISTINCTCOUNT ( fct_exceptions[planning_key] )

Recurring Series =
CALCULATE (
    COUNTROWS ( fct_recurrence ),
    fct_recurrence[is_recurring] = TRUE
)

Recurring Planning Records =
CALCULATE (
    DISTINCTCOUNT ( fct_recurrence[planning_key] ),
    fct_recurrence[is_recurring] = TRUE
)

Planning Records = COUNTROWS ( dim_planning_record )

-- the DMAIC defect metric
Recurring Exceptions per 100 Records =
DIVIDE ( [Recurring Planning Records], [Planning Records] ) * 100

Avg Weeks Fired =
AVERAGE ( fct_recurrence[weeks_fired] )

Max Consecutive Weeks =
MAX ( fct_recurrence[max_consecutive_weeks] )

-- % of all messages that belong to a recurring series: the "churn" number.
-- This is the headline that justifies the whole project.
Recurring Message Share =
VAR Recurring =
    CALCULATE ( [Exception Messages], fct_exceptions[is_recurring] = TRUE )
RETURN
    DIVIDE ( Recurring, [Exception Messages] )
```

### 3.2 Money

```dax
Excess Cycle Stock    = SUM ( fct_root_cause[excess_cycle_stock_inr] )
Excess Safety Stock   = SUM ( fct_root_cause[excess_safety_stock_inr] )
Expedite Freight      = SUM ( fct_root_cause[expedite_freight_inr] )
Shortage Exposure     = SUM ( fct_root_cause[shortage_exposure_inr] )
Total Impact          = SUM ( fct_root_cause[total_impact_inr] )
Annual Carrying Cost  = SUM ( fct_root_cause[annual_carrying_cost_inr] )

Excess Inventory = [Excess Cycle Stock] + [Excess Safety Stock]

Total Impact Cr = DIVIDE ( [Total Impact], 10000000 )

Total Impact (label) =
VAR v = [Total Impact]
RETURN
    SWITCH (
        TRUE (),
        v >= 10000000, FORMAT ( v / 10000000, "₹#,0.00" ) & " Cr",
        v >= 100000,   FORMAT ( v / 100000,   "₹#,0.0" )  & " L",
        FORMAT ( v, "₹#,0" )
    )
```

### 3.3 Root-cause detection

```dax
Detections = COUNTROWS ( fct_root_cause )

High Confidence Detections =
CALCULATE ( [Detections], fct_root_cause[confidence] = "HIGH" )

High Confidence Share =
DIVIDE ( [High Confidence Detections], [Detections] )

Records With a Known Root Cause =
DISTINCTCOUNT ( fct_root_cause[planning_key] )

-- how much of the recurring-exception problem we can actually explain
Root Cause Coverage =
DIVIDE ( [Records With a Known Root Cause], [Recurring Planning Records] )
```

### 3.4 Model accuracy (the credibility page)

```dax
Precision =
AVERAGE ( fct_model_accuracy[precision] )

Recall =
AVERAGE ( fct_model_accuracy[recall] )

F1 =
AVERAGE ( fct_model_accuracy[f1] )

Planted Defects   = SUM ( fct_model_accuracy[planted] )
True Positives    = SUM ( fct_model_accuracy[true_pos] )
False Positives   = SUM ( fct_model_accuracy[false_pos] )
False Negatives   = SUM ( fct_model_accuracy[false_neg] )

Accuracy Headline =
"Identified " & [True Positives] & " of " & [Planted Defects]
    & " planted defects  (recall "
    & FORMAT ( [Recall], "0.0%" ) & ", precision "
    & FORMAT ( [Precision], "0.0%" ) & ")"
```

Add a slicer on `fct_model_accuracy[operating_point]` so you can toggle
**ALL** vs **HIGH_CONFIDENCE** live. Watching precision go to 100% when you
switch to HIGH_CONFIDENCE is the single best thing to demo in an interview —
it proves the recurrence corroboration step earns its place.

### 3.5 PFEP health

```dax
PFEP Health Score     = AVERAGE ( fct_pfep_health[pfep_health_score] )
PFEP Completeness     = AVERAGE ( fct_pfep_health[completeness_score] ) / 60
PFEP Accuracy         = AVERAGE ( fct_pfep_health[accuracy_score] ) / 40

Records Poor PFEP =
CALCULATE (
    COUNTROWS ( fct_pfep_health ),
    fct_pfep_health[pfep_health_band] = "Poor"
)

PFEP Health Colour =
SWITCH (
    TRUE (),
    [PFEP Health Score] >= 90, "#1F7A4D",
    [PFEP Health Score] >= 70, "#C98A00",
    "#B3261E"
)
```

### 3.6 Safety stock and the service-level trade-off

This is the JD's "balance trade-offs between KPIs", in DAX.

**safety stock = z × σ<sub>weekly demand</sub> × √(lead time in weeks)**

```dax
-- z-multiplier for whatever the slider is set to
Z Value = NORM.S.INV ( [Target Service Level Value] )

-- required safety stock VALUE at the selected service level,
-- using the CORRECTED lead time
Required Safety Stock Value =
SUMX (
    dim_planning_record,
    VAR Sigma = dim_planning_record[sd_weekly_recent]
    VAR LtWeeks =
        MAX ( DIVIDE ( dim_planning_record[lead_time_recommended], 7 ), 0.2 )
    RETURN
        [Z Value] * Sigma * SQRT ( LtWeeks ) * dim_planning_record[unit_cost_inr]
)

-- same thing on the CURRENT (drifted) lead time: what the bad master data
-- costs you at any service level
Safety Stock Value on Current LT =
SUMX (
    dim_planning_record,
    VAR Sigma = dim_planning_record[sd_weekly_recent]
    VAR LtWeeks =
        MAX ( DIVIDE ( dim_planning_record[lead_time_current], 7 ), 0.2 )
    RETURN
        [Z Value] * Sigma * SQRT ( LtWeeks ) * dim_planning_record[unit_cost_inr]
)

Master Data Penalty =
[Safety Stock Value on Current LT] - [Required Safety Stock Value]

-- what we hold today, regardless of what we should hold
Safety Stock Value Today =
SUMX (
    dim_planning_record,
    dim_planning_record[safety_stock_qty] * dim_planning_record[unit_cost_inr]
)

Safety Stock Release =
[Safety Stock Value Today] - [Required Safety Stock Value]

Release (label) =
VAR v = [Safety Stock Release]
RETURN
    IF (
        v >= 0,
        "Release " & FORMAT ( v / 10000000, "₹#,0.00" ) & " Cr",
        "Invest "  & FORMAT ( ABS ( v ) / 10000000, "₹#,0.00" ) & " Cr"
    )
```

> `NORM.S.INV` is native DAX — no helper table needed. The precomputed
> `ref_service_level_z` table in SQL exists only because SQL has no inverse
> normal function; in Power BI you can compute z continuously, which is why
> the slider moves smoothly instead of snapping to six fixed points.

For a static trade-off **curve** (service level on the axis), use
`fct_whatif` instead, which already holds all six levels:

```dax
Safety Stock Value at SL = SUM ( fct_whatif[safety_stock_value_at_sl] )
```

### 3.7 Control-phase drift monitoring

```dax
-- is lead-time drift coming back after a fix?
Lead Time Drift %  = AVERAGE ( fct_lead_time[lt_actual_mean] )

Drift Re-emerging =
VAR Recent = AVERAGE ( fct_lead_time[lt_recent_mean] )
VAR Prior  = AVERAGE ( fct_lead_time[lt_prior_mean] )
RETURN
    DIVIDE ( Recent - Prior, Prior )

Drift Alert =
IF ( ABS ( [Drift Re-emerging] ) > 0.15, "⚠ REVIEW", "OK" )

Supplier OTD % = AVERAGE ( fct_supplier_scorecard[otd_pct] )
```

---

## 4. Report pages

### Page 1 — Exception heatmap

| Element | Visual | Configuration |
|---|---|---|
| Title | Text box | "Recurring MRP exceptions — part × type × week" |
| KPI row | 4 × Card | `Exception Messages`, `Recurring Message Share`, `Recurring Exceptions per 100 Records`, `Total Impact (label)` |
| Main | **Matrix** | Rows `dim_planning_record[part_id]`, Columns `dim_date[Year-Week]`, Values `Exception Messages` |
| | | Conditional formatting → Background colour → Rules on `Exception Messages`: 0 = white, 1–2 = `#FFF3C4`, 3–5 = `#F5A623`, 6+ = `#B3261E` |
| Secondary | Clustered column chart | Axis `dim_exception_type[exception_type]`, Values `Exception Messages`, legend `dim_exception_type[direction]` |
| Highlight | Table | `part_id`, `plant_name`, `Avg Weeks Fired`, `Max Consecutive Weeks`, filtered to `fct_recurrence[is_recurring] = TRUE`, sorted by `Avg Weeks Fired` desc |
| Slicers | `dim_plant[plant_name]`, `dim_exception_type[exception_type]`, `dim_date[Date]` (between), `dim_planning_record[abc_class]` |

> Sort the matrix rows by `Avg Weeks Fired` descending so the parts a planner
> keeps re-clearing sit at the top. A heatmap sorted by part number tells you
> nothing.

### Page 2 — Root-cause breakdown

| Element | Visual | Configuration |
|---|---|---|
| KPI row | 3 × Card | `Detections`, `High Confidence Share`, `Root Cause Coverage` |
| Left | **Decomposition tree** | Analyse `Total Impact`; Explain by `root_cause_code` → `supplier_region` → `plant_name` → `supplier_name` |
| Right top | Stacked bar | Axis `fct_root_cause[root_cause_code]`, Values `Total Impact`, Legend `fct_root_cause[confidence]` |
| Right bottom | Matrix | Rows `fct_root_cause[root_cause_code]`, Columns `dim_plant[plant_name]`, Values `Detections` |
| Detail | Table | `part_id`, `root_cause_code`, `evidence_metric`, `evidence_value`, `evidence_detail`, `current_setting`, `recommended_setting`, `confidence` — from `gold_root_cause.csv` |
| Slicers | `confidence`, `supplier_region`, `commodity`, `planner_id` |

The `evidence_detail` column is the whole point of this page: every row reads
like *"actual mean 57.3d over 24 receipts vs planned 33d"*. Never show a
root-cause claim without the evidence string next to it.

### Page 3 — PFEP health score

| Element | Visual | Configuration |
|---|---|---|
| KPI row | 3 × Card | `PFEP Health Score`, `PFEP Completeness` (%), `Records Poor PFEP` |
| Gauge | Gauge | Value `PFEP Health Score`, Min 0, Max 100, Target 90 |
| Distribution | Column chart | Axis `fct_pfep_health[pfep_health_band]`, Values `COUNTROWS`, colour by band |
| By plant/supplier | Matrix | Rows `supplier_name`, Columns `plant_name`, Values `PFEP Health Score`, background conditional formatting on the 0–100 scale |
| Attribute gaps | Stacked bar | Build a Power Query unpivot of `pack_size`/`storage_location`/`delivery_frequency` null flags, so you can show *which* attribute is missing most often |
| Detail | Table | `part_id`, `plant_name`, `completeness_score`, `accuracy_score`, `pfep_health_score`, `pfep_health_band`, `lt_drift_pct`, `moq_months_of_demand` |

### Page 4 — What-if simulator

| Element | Visual | Configuration |
|---|---|---|
| Slider | **Slicer** on `Target Service Level[Target Service Level]`, style = Single value | |
| KPI row | 4 × Card | `Target Service Level Value` (format %), `Required Safety Stock Value`, `Safety Stock Value Today`, `Release (label)` |
| Curve | Line chart | Axis `fct_whatif[service_level]`, Values `Safety Stock Value at SL` — the inventory-vs-service curve |
| Comparison | Line chart (2 series) | Axis `fct_whatif[service_level]`, Values `SUM(safety_stock_value_at_sl)` and `SUM(safety_stock_value_current_lt)` — the gap between the lines **is** the cost of the stale lead times |
| Breakdown | Bar | Axis `dim_planning_record[commodity]`, Values `Required Safety Stock Value` |
| Note | Text box | "Safety stock = z × σ × √LT. z from NORM.S.INV(service level); σ = SD of weekly demand, last 26 weeks; LT = corrected lead time." |

Reference numbers from the current dataset, so you can sanity-check your build:

| Target service level | Safety stock value |
|---|---|
| 80% | ₹20.98 Cr |
| 85% | ₹25.84 Cr |
| 90% | ₹31.95 Cr |
| 95% | ₹41.01 Cr |
| 97.5% | ₹48.86 Cr |
| 99% | ₹57.99 Cr |

The convexity is the story: moving 95% → 90% releases about **₹9 Cr**, while
97.5% → 99% costs another **₹9 Cr** for 1.5 points of service.

### Page 5 — Action list

| Element | Visual | Configuration |
|---|---|---|
| Table | Table, from `gold_action_list.csv` | `impact_rank`, `part_id`, `plant_name`, `root_cause_code`, `parameter_name`, `current_setting`, `recommended_setting`, `confidence`, `total_impact_inr` |
| Filter | Top N | Filter pane → `impact_rank` is less than or equal to `20` |
| Formatting | Data bars on `total_impact_inr`; icon set on `confidence` | |
| Running total | Line + column | Axis `impact_rank`, column `total_impact_inr`, line = cumulative share — a Pareto chart showing how few fixes capture most of the money |

```dax
Cumulative Impact =
VAR CurrentRank = MAX ( fct_root_cause[impact_rank] )
RETURN
    CALCULATE (
        [Total Impact],
        ALLSELECTED ( fct_root_cause ),
        fct_root_cause[impact_rank] <= CurrentRank
    )

Cumulative Impact % =
DIVIDE (
    [Cumulative Impact],
    CALCULATE ( [Total Impact], ALLSELECTED ( fct_root_cause ) )
)
```

### Page 6 — Control (DMAIC)

| Element | Visual | Configuration |
|---|---|---|
| KPI row | 3 × Card | `Recurring Exceptions per 100 Records`, `PFEP Health Score`, `Drift Alert` |
| Trend | Line chart | Axis `dim_date[Month]`, Values `Exception Messages`, split by `dim_exception_type[direction]` |
| Drift watch | Table | `supplier_name`, `lt_recent_mean`, `lt_prior_mean`, `Drift Re-emerging` (% format), `Drift Alert` — conditional icon on the alert |
| **Watchlist** | Table, from `gold_lead_time_watchlist.csv` | `part_id`, `plant_name`, `supplier_name`, `lt_drift_pct`, `lt_ci_low`–`lt_ci_high`, `lt_significance`, `watch_reason`, `watch_detail`, `receipts_needed_est`. Slice by `watch_reason` |
| Watchlist KPIs | 2 × Card | `COUNTROWS` filtered to `watch_reason = "MONITOR"` and to `"INSUFFICIENT_EVIDENCE"` |
| Supplier OTD | Line chart | Axis `fct_supplier_scorecard[quarter]`, Values `Supplier OTD %`, legend `dim_supplier[region]` |
| Accuracy | Table + slicer | `fct_model_accuracy` with the `operating_point` slicer; show `precision`, `recall`, `f1` by `defect_type` |

---

## 5. Formatting notes

- **One decimal on percentages, two on ₹ Cr.** Mixed precision across cards
  looks careless.
- Use a single accent colour for "needs action" and grey for everything else.
  Five-colour categorical palettes on a root-cause chart make the eye hunt.
- Put the `evidence_detail` string in a tooltip on every chart that shows a
  root cause, so hovering a bar explains *why* the engine made the claim.
- Set **Edit interactions** so the slicers filter the matrix but the KPI row
  for model accuracy stays fixed — accuracy is a property of the engine, not
  of the current filter.
