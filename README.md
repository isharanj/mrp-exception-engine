# MRP Exception Root-Cause Engine

Planners clear hundreds of MRP exception messages a week — expedite,
de-expedite, cancel, reschedule-in, reschedule-out — and the same messages
come back. They come back because the message is a *symptom*. The cause is
usually the planning master data: a lead time nobody updated after the
supplier moved, an MOQ set for a volume the part no longer runs, a safety
stock calculated under a demand pattern that has since changed.

This project stops clearing symptoms. It groups exceptions by how often they
recur, traces each recurring series to the specific master-data field that
causes it, puts a rupee value on the problem, and recommends the corrected
setting with the inventory/service trade-off made explicit.

Then it **measures whether it was right** — because the dataset contains
deliberately planted defects, and the engine has to rediscover them.

> **The data is synthetic.** No employer data is used. 217 master-data defects
> were injected on purpose so that detection accuracy can be measured rather
> than asserted. The accuracy figures below are measured against those
> injected defects, which is a statement about the rules, not a claim about
> any real plant.

---

## Headline result

| Metric | Value |
|---|---|
| Planning records analysed (part × plant) | 723 |
| Planted master-data defects | 217 |
| Defects correctly identified | **216 of 217 — recall 99.5%** |
| Precision, all detections | **97.7%** (5 false positives) |
| Precision, corroborated detections only | **100.0%** (0 false positives) |
| Recurring exception rate | 16.0 per 100 planning records |
| Quantified annual impact | **₹33.7 Cr** |
| Inventory released at 95% service, after corrections | **₹9.0 Cr** vs 90% target |

The interesting number is not 99.5%. It is the gap between the two precision
figures, which is the thesis of the whole project:

**Master data that merely looks wrong produces false positives. Master data
that looks wrong *and* generates a recurring exception with the matching
signature is genuinely wrong.** Requiring that corroboration removed all five
false positives without costing a single true positive.

---

## The causal model

A bad parameter does not produce random exceptions. It produces a
*characteristic signature*, and that signature is what makes the root cause
attributable rather than guessed.

| Master-data defect | Exception signature it generates |
|---|---|
| Planned lead time shorter than reality | chronic `EXPEDITE` + `RESCHEDULE_IN` |
| Planned lead time longer than reality | chronic `DE_EXPEDITE` + `RESCHEDULE_OUT` |
| MOQ oversized vs consumption | chronic `CANCEL` + `DE_EXPEDITE` |
| Safety stock stale, variability has risen | chronic `EXPEDITE` |
| Lot size / rounding value oversized | chronic `RESCHEDULE_OUT` |

The engine works backwards from the signature to the field.

---

## Detection rules

Each rule states its evidence, its threshold, and the corrected value. No rule
fires on a feeling.

| Root cause | Evidence | Threshold | Correction |
|---|---|---|---|
| `STALE_LEAD_TIME` | mean actual lead time from goods receipts vs `planned_lead_time_days` | drift > 20%, min 8 receipts | `CEIL(actual mean)` |
| `OVERSIZED_MOQ` | `moq ÷ average monthly demand` | > 3.0 months | 1 month of demand |
| `STALE_SAFETY_STOCK` | review date age **and** shift in demand CV since review | > 365 days **and** CV shift > 25% | z × σ × √LT |
| `WRONG_LOT_SIZE` | `lot_size ÷ average monthly demand` | > 1.5 months | 0.5 month of demand |
| `PFEP_INCOMPLETE` | null pack size / storage location / delivery frequency | any null | populate from PFEP standard |

Every detection carries a `confidence`:

- **HIGH** — the data defect is corroborated by a recurring exception series
  of the matching signature.
- **MEDIUM** — the data looks wrong, but no recurring exception confirms it.

### Measured accuracy

```
--- all detections ------------------------------------------------
       defect_type  planted  detected  true_pos  false_pos  false_neg  precision  recall    f1
   STALE_LEAD_TIME       43        47        42          5          1      0.894   0.977 0.933
     OVERSIZED_MOQ       27        27        27          0          0      1.000   1.000 1.000
STALE_SAFETY_STOCK       31        31        31          0          0      1.000   1.000 1.000
    WRONG_LOT_SIZE       21        21        21          0          0      1.000   1.000 1.000
   PFEP_INCOMPLETE       95        95        95          0          0      1.000   1.000 1.000
     ** OVERALL **      217       221       216          5          1      0.977   0.995 0.986

--- HIGH confidence only (corroborated by a recurring exception) ---
     ** OVERALL **      217       216       216          0          1      1.000   0.995 0.998
```

**The one miss**, diagnosed automatically by `evaluate.py`:

```
STALE_LEAD_TIME  P-10328  PLT-PHA  receipts_n=3  lt_drift=85.3%
  -> blocked by min-receipts gate (3 receipts)
```

An 85% lead-time drift that the engine refused to report, because three
deliveries is not enough evidence to re-plan a part. That is the gate working
as designed, and it is a deliberate trade: I would rather miss one real defect
than hand a planner a recommendation built on three data points.

**The five false positives** are all `STALE_LEAD_TIME` on erratic suppliers —
lead-time standard deviations of 4.6 to 19.1 days, where a sample of 19–43
receipts still mis-estimates the mean enough to cross a 20% threshold. They
are a sampling-noise problem, not a logic problem, and requiring exception
corroboration eliminates all of them. In production I would raise the minimum
receipt count and add a significance test on the drift rather than a flat 20%.

---

## Quantified impact

| Root cause | Records | Impact |
|---|---|---|
| `OVERSIZED_MOQ` | 27 | ₹14.12 Cr |
| `STALE_SAFETY_STOCK` | 31 | ₹9.39 Cr |
| `WRONG_LOT_SIZE` | 21 | ₹6.35 Cr |
| `STALE_LEAD_TIME` | 47 | ₹3.85 Cr |
| `PFEP_INCOMPLETE` | 95 | not costed — data-quality defect |
| **Total** | | **₹33.7 Cr** |

Composed of:

| Component | Value | Basis |
|---|---|---|
| Excess inventory tied up | ₹20.46 Cr | half the oversized order quantity, plus safety stock above requirement, at unit cost |
| Shortage exposure | ₹9.25 Cr | under-covered safety stock × unit cost × 2.5 line-stop multiplier |
| Expedite freight | ₹3.98 Cr | expedite events in the last 52 weeks × cost per event by supplier region (₹8k domestic to ₹48k Americas) |

Expedite freight is attributed **once** per planning record and split across
the causes that explain it, so a part with both a drifted lead time and a
stale safety stock does not get billed for the same airfreight twice.

---

## The trade-off curve

Safety stock = **z × σ<sub>weekly demand</sub> × √(lead time in weeks)**,
evaluated across target service levels on the *corrected* lead times:

| Target service level | Safety stock value |
|---|---|
| 80% | ₹20.98 Cr |
| 85% | ₹25.84 Cr |
| 90% | ₹31.95 Cr |
| **95%** | **₹41.01 Cr** |
| 97.5% | ₹48.86 Cr |
| 99% | ₹57.99 Cr |

The curve is convex, and that convexity is the planning conversation: moving
95% → 90% releases about **₹9 Cr**; moving 97.5% → 99% costs another **₹9 Cr**
for one and a half points of service. The Power BI page shows this against a
second line computed on the *current* drifted lead times — the gap between the
lines is what the stale master data costs at every service level.

---

## DMAIC

**Define.** Planners spend their week re-clearing exception messages that
return. Defect definition: **a recurring exception series** — the same part,
plant and exception type firing in ≥ 12 distinct weeks of a rolling 52-week
window, or ≥ 4 consecutive weeks. Primary metric: **recurring exceptions per
100 planning records.**

**Measure.** Baseline across 723 planning records and 16,842 exception
messages over two years: **16.0 recurring exception series per 100 records**;
116 records carry at least one. Average PFEP health score 94.0 of 100, with 35
records scoring "Poor".

**Analyse.** Recurrence is computed with a gap-and-islands pattern over weekly
MRP runs. Each recurring series is then matched against measured reality —
actual lead time from goods receipts, demand level and variability from issue
history — and attributed to a master-data field. Result: **216 of 217 injected
defects identified**, 100% precision once corroboration is required. Pareto:
`OVERSIZED_MOQ` is 12% of detections but 42% of the money.

**Improve.** A ranked action list of parameter corrections, each with current
value, recommended value, the evidence string, and rupee impact. The top 20
fixes carry the majority of the ₹33.7 Cr. Recommendations are parameter
changes, not expedites — the fix is upstream of the message.

**Control.** A monitoring page that compares each supplier's last 12
deliveries against the prior history and raises a flag when lead-time drift
re-emerges past 15%, so a corrected parameter that silently goes stale again
is caught before it generates shortages. Detection precision and recall are
themselves tracked as tables, so the rules stay honest as thresholds are
tuned.

---

## Architecture

```
  Oracle Free (ERP extract)          CSV / Excel (SQE scorecards)
  part master, POs, receipts,        supplier OTD, quality PPM,
  demand history, MRP messages       actual lead times by quarter
          |                                     |
          +------------------+------------------+
                             |
                    BRONZE  raw landing, no transformation
                             |
                    SILVER  measurement layer
                            - actual vs planned lead time, moving averages
                            - demand level, variability, then-vs-now CV
                            - exception recurrence (gap-and-islands)
                             |
                     GOLD   conclusions
                            - root-cause rules with evidence + confidence
                            - cost model (inventory, freight, shortage)
                            - PFEP health score
                            - service-level trade-off curve
                            - ranked action list
                             |
                   POWER BI  star schema, DAX, what-if parameter
```

| Layer | Implementation | Maps to the JD |
|---|---|---|
| Source ERP | Oracle Free DDL in `sql/oracle/` | Oracle databases |
| Second source | CSV supplier scorecards | multiple data sources |
| Lakehouse | bronze / silver / gold, DuckDB locally, portable to Databricks | modern data platforms |
| Logic | SQL window functions, CTEs, gap-and-islands | intermediate SQL |
| Reporting | Power BI star schema, DAX, what-if | Power BI, DAX, data modeling |
| Method | DMAIC, precision/recall validation | Six Sigma |

Everything runs locally on **DuckDB**, which executes the same ANSI
window-function SQL that Oracle and Databricks do. `docs/MIGRATION.md` lists
the complete set of dialect differences — there are twelve, all of them
function renames. The engine is the SQL, and the SQL travels.

---

## The dataset

| Table | Rows | Notes |
|---|---|---|
| `part_master` | 723 | part × plant, the real MRP planning grain |
| `dim_supplier` | 60 | 12 countries; 19 European suppliers for the global-footprint angle |
| `dim_plant` | 3 | |
| `purchase_orders` | 17,249 | |
| `po_receipts` | 16,860 | the evidence for actual lead time |
| `demand_history` | 75,192 | 104 weeks × 723 records |
| `mrp_exception_messages` | 16,842 | weekly MRP runs, 5 exception types |
| `supplier_scorecard` | 522 | second source system |
| `ground_truth` | 217 | the planted defects, never read by the engine |

500 engine parts across ten commodities (pistons, injectors, turbochargers,
crankshafts, gaskets, bearings, seals, valves, filters, sensors) with unit
costs from ₹80 to ₹45,000, so the cost model has realistic spread rather than
uniform parts.

Demand includes shared seasonality, per-part trend, and — for the parts
carrying a planted stale-safety-stock defect — a genuine variability regime
change partway through the history, with the safety stock computed from the
*old* variability and never revisited. That is what makes the defect detectable
from data rather than from a flag.

---

## Running it

Requires Python 3.10+.

```powershell
pip install -r requirements.txt
```

```powershell
python src/generate_data.py
```

```powershell
python src/run_pipeline.py
```

```powershell
python src/evaluate.py
```

Or all three:

```powershell
python src/run_all.py
```

Outputs:

- `data/bronze/*.csv` — the simulated source extracts
- `data/mrp.duckdb` — the queryable lakehouse
- `data/gold/*.csv` — the Power BI star schema, ready to load
- `data/ground_truth.csv` — the planted defects, for scoring only

Then build the report by following `docs/POWERBI_SPEC.md`, which gives the
star schema, the relationships, every DAX measure, and the six report pages.

---

## Repository layout

```
src/config.py           dataset shape, detection thresholds, cost model
src/generate_data.py    synthetic ERP data + planted defects + ground truth
src/run_pipeline.py     bronze -> silver -> gold, exports the star schema
src/evaluate.py         precision / recall, miss diagnosis, FP inspection
src/run_all.py          all of the above in order

sql/01_bronze.sql       raw landing + reference data
sql/02_silver.sql       measurement: lead time, demand, recurrence
sql/03_gold.sql         root-cause rules, cost model, PFEP, what-if
sql/oracle/ddl_oracle.sql   Oracle Free schema for the ERP half

docs/POWERBI_SPEC.md    star schema, DAX, six report pages
docs/MIGRATION.md       Oracle and Databricks dialect notes
```

---

## Résumé line

> Built an MRP exception root-cause engine (Oracle → lakehouse → Power BI)
> that traced recurring planning exceptions to master-data defects across 723
> part-plant records, identifying 216 of 217 injected parameter defects at
> 100% precision once exception corroboration was required, quantifying
> ₹33.7 Cr of excess inventory, expedite freight and shortage exposure, and
> simulating ₹9 Cr of inventory release at a 95% service level.

---

## What I would do next

- Replace the flat 20% lead-time drift threshold with a two-sample
  significance test, which is what the five false positives argue for.
- Add SPC control charts on supplier lead time so drift is flagged while it is
  trending rather than after it crosses a line.
- Extend the cost model to multi-plant rebalancing: excess at one plant
  covering a shortage at another, transfer cost against expedite cost.
- Close the loop by writing the recommended parameters back as an ERP mass-
  maintenance file, with an approval step — a recommendation nobody applies
  saves nothing.
