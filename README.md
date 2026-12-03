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
| Defects correctly identified | **217 of 217 — recall 100%** |
| Precision, all detections | **98.2%** (4 false positives) |
| Precision, corroborated detections only | **100.0%** (0 false positives) |
| Recurring exception rate | 16.0 per 100 planning records |
| Quantified annual impact | **₹33.9 Cr** |
| Inventory released at 95% service, after corrections | **₹9.0 Cr** vs 90% target |

The interesting number is not 100%. It is the gap between the two precision
figures, which is the thesis of the whole project:

**Master data that merely looks wrong produces false positives. Master data
that looks wrong *and* generates a recurring exception with the matching
signature is genuinely wrong.** Requiring that corroboration removed all four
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
| `STALE_LEAD_TIME` | mean actual lead time from goods receipts vs `planned_lead_time_days` | one-sample t-test at p < 0.05 **and** drift > 20% **and** gap ≥ 2 days | `CEIL(actual mean)` |
| `OVERSIZED_MOQ` | `moq ÷ average monthly demand` | > 3.0 months | 1 month of demand |
| `STALE_SAFETY_STOCK` | review date age **and** shift in demand CV since review | > 365 days **and** CV shift > 25% | z × σ × √LT |
| `WRONG_LOT_SIZE` | `lot_size ÷ average monthly demand` | > 1.5 months | 0.5 month of demand |
| `PFEP_INCOMPLETE` | null pack size / storage location / delivery frequency | any null | populate from PFEP standard |

Every detection carries a `confidence`:

- **HIGH** — the data defect is corroborated by a recurring exception series
  of the matching signature.
- **MEDIUM** — the data looks wrong, but no recurring exception confirms it.

### Why the lead-time rule has three gates

A flat "drift > 20%" threshold is the obvious first implementation and it is
wrong in two directions at once, so the rule separates the two questions a
planner actually has to answer.

**Is the gap real?** A one-sample t-test of the observed lead times against
the planned value, which is a constant in the ERP rather than a second
sample:

```
se = s / √n          t = (x̄ − planned) / se
```

A 6-day gap means something very different on a steady supplier with 40
deliveries than on an erratic one with 4. This replaced a flat
minimum-receipt count, which treated those two cases as carrying equal
evidence. Every detection now reports its t-statistic, p-band and a 95%
confidence interval on the true mean lead time, so a recommendation can be
argued with rather than just believed.

**Is the gap worth acting on?** Significance is not a reason to act. With 40
deliveries, a 2-day drift on a 60-day lead time is statistically solid and
operationally irrelevant. So materiality is a second, independent gate — and
it needs *both* a relative and an absolute bar, because percentage drift is
unstable on short lead times. A 1.6-day gap on a 7-day lead time is 23%, and
is nobody's priority.

Measured effect of adding the absolute 2-day floor: **two false positives
removed, zero true positives lost.**

Drift that is significant but immaterial does not vanish — it goes to
`gold_lead_time_watchlist`, which is what an action-list item looks like three
months before it becomes one. 53 records sit there, averaging 13.3% drift.
Drift that is material but *not* significant lands there too, tagged
`INSUFFICIENT_EVIDENCE`, with an estimate of how many more receipts would
settle it. The honest answer to "22.7% drift on 3 deliveries" is "we don't
know yet", not a parameter change.

### Measured accuracy

```
--- all detections ------------------------------------------------
       defect_type  planted  detected  true_pos  false_pos  false_neg  precision  recall    f1
   STALE_LEAD_TIME       43        47        43          4          0      0.915   1.000 0.956
     OVERSIZED_MOQ       27        27        27          0          0      1.000   1.000 1.000
STALE_SAFETY_STOCK       31        31        31          0          0      1.000   1.000 1.000
    WRONG_LOT_SIZE       21        21        21          0          0      1.000   1.000 1.000
   PFEP_INCOMPLETE       95        95        95          0          0      1.000   1.000 1.000
     ** OVERALL **      217       221       217          4          0      0.982   1.000 0.991

--- HIGH confidence only (corroborated by a recurring exception) ---
     ** OVERALL **      217       217       217          0          0      1.000   1.000 1.000
```

### The four false positives, classified

A record flagged for lead-time drift that genuinely *has* drift, but was not
one of the injected defects, is a limit of the labels rather than a fault in
the rule. The generator records that mild unlabelled drift separately, so the
distinction is made from data instead of asserted:

```
part_id  plant_id  n   measured_drift  injected_drift  sd    sig     classification
P-10249  PLT-JAM   39  20.4%           14.7%           6.1   p<0.01  real drift, not labelled
P-10489  PLT-PUN   21  29.8%           15.8%          19.1   p<0.01  real drift, not labelled
P-10380  PLT-PUN   25  24.9%           16.9%           4.6   p<0.01  real drift, not labelled
P-10049  PLT-PHA   19  21.7%            —             15.3   p<0.01  spurious — sampling outlier
```

Three of the four are records that carry real 14.7–16.9% drift, where sampling
pushed the estimate over the 20% line. Counting them as errors understates the
rule; excluding them, precision is **99.5%**. I report both, because quietly
excluding inconvenient cases is how validation stops meaning anything.

The fourth is a true outlier worth understanding. Its supplier's actual lead
time is ~68 days, confirmed across 14 sibling part-plant records on the same
supplier; this record's 19 receipts happened to average 51.7 days with a
standard deviation of 15.3 — roughly four standard errors out. The test is
behaving correctly on an unlucky sample. Pooling lead-time evidence across all
parts sharing a supplier, rather than judging each part-plant record alone,
would catch it; that is a hierarchical-shrinkage change and is on the list
below rather than in the code.

**No false negatives.** The significance test also recovered the one defect
the previous flat-threshold version missed — an 85% drift on three deliveries,
where the t-test confirmed the gap was real despite the tiny sample, because
that supplier is extremely consistent.

---

## Quantified impact

| Root cause | Records | Impact |
|---|---|---|
| `OVERSIZED_MOQ` | 27 | ₹14.12 Cr |
| `STALE_SAFETY_STOCK` | 31 | ₹9.39 Cr |
| `WRONG_LOT_SIZE` | 21 | ₹6.35 Cr |
| `STALE_LEAD_TIME` | 47 | ₹4.00 Cr |
| `PFEP_INCOMPLETE` | 95 | not costed — data-quality defect |
| **Total** | | **₹33.9 Cr** |

Composed of:

| Component | Value | Basis |
|---|---|---|
| Excess inventory tied up | ₹20.46 Cr | half the oversized order quantity, plus safety stock above requirement, at unit cost |
| Shortage exposure | ₹9.29 Cr | under-covered safety stock × unit cost × 2.5 line-stop multiplier |
| Expedite freight | ₹4.10 Cr | expedite events in the last 52 weeks × cost per event by supplier region (₹8k domestic to ₹48k Americas) |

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
history — and attributed to a master-data field. Result: **217 of 217 injected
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
> part-plant records, identifying 217 of 217 injected parameter defects at
> 100% precision once exception corroboration was required, quantifying
> ₹33.9 Cr of excess inventory, expedite freight and shortage exposure, and
> simulating ₹9 Cr of inventory release at a 95% service level.

---

## What I would do next

- **Pool lead-time evidence by supplier.** The one genuinely spurious false
  positive is a part-plant record judged on its own 19 receipts while 14
  sibling records on the same supplier told a different story. Hierarchical
  shrinkage toward the supplier-level mean would fix it.
- **Handle right-censoring.** 389 of 17,249 POs (2.3%) were ordered within one
  lead time of the cut-off and never received, so measured lead time is biased
  slightly low for long-lead-time parts. Excluding orders placed inside the
  final lead-time window would remove the bias.
- Add SPC control charts on supplier lead time so drift is flagged while it is
  trending rather than after it crosses a line.
- Extend the cost model to multi-plant rebalancing: excess at one plant
  covering a shortage at another, transfer cost against expedite cost.
- Close the loop by writing the recommended parameters back as an ERP mass-
  maintenance file, with an approval step — a recommendation nobody applies
  saves nothing.
