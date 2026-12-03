"""
Synthetic ERP dataset generator with DELIBERATELY PLANTED master-data defects.

The point of this file is the ground truth. We build a plausible 2-year ERP
extract (part master, suppliers, POs, receipts, demand history, weekly MRP
exception messages, supplier scorecards) and then corrupt a known subset of
planning parameters in known ways.

The root-cause engine never sees the defect flags. It has to rediscover them
from transactions alone, and `evaluate.py` scores it on precision and recall.

Causal chain that makes the problem learnable (and realistic):

    planned LT understated   -> chronic EXPEDITE + RESCHEDULE_IN
    planned LT overstated    -> chronic DE_EXPEDITE + RESCHEDULE_OUT
    MOQ oversized            -> chronic CANCEL + DE_EXPEDITE (excess coverage)
    safety stock stale/low   -> chronic EXPEDITE (demand variability outran SS)
    lot size oversized       -> chronic RESCHEDULE_OUT (order lands too early)

Run:  python src/generate_data.py
"""
from __future__ import annotations

import os
from datetime import timedelta

import numpy as np
import pandas as pd
from faker import Faker

import config as C


# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
def _week_starts() -> list:
    """Monday-anchored week start dates covering the history window."""
    start = C.START_DATE - timedelta(days=C.START_DATE.weekday())
    return [start + timedelta(weeks=i) for i in range(C.WEEKS)]


def _cv(series: np.ndarray) -> float:
    m = float(np.mean(series))
    if m <= 0:
        return 0.0
    return float(np.std(series, ddof=1) / m)


# ---------------------------------------------------------------------------
# 1. dimensions
# ---------------------------------------------------------------------------
def make_plants() -> pd.DataFrame:
    return pd.DataFrame(
        C.PLANTS, columns=["plant_id", "plant_name", "country", "region"]
    )


def make_suppliers(rng: np.random.Generator, fake: Faker) -> pd.DataFrame:
    rows = []
    n = 0
    for country, (count, region, lt_lo, lt_hi) in C.SUPPLIER_FOOTPRINT.items():
        for _ in range(count):
            n += 1
            # "true" capability of this supplier, in calendar days
            true_lt = float(rng.uniform(lt_lo, lt_hi))
            rows.append(
                {
                    "supplier_id": f"SUP-{n:04d}",
                    "supplier_name": fake.company().replace(",", ""),
                    "country": country,
                    "region": region,
                    "incoterm": rng.choice(
                        ["FCA", "FOB", "DAP", "EXW", "CIF"],
                        p=[0.28, 0.22, 0.25, 0.15, 0.10],
                    ),
                    "true_lead_time_days": round(true_lt, 1),
                    # How consistent they are, as a fraction of their own LT.
                    # The wide upper bound is deliberate: erratic suppliers
                    # mean a sample of 8-12 receipts can mis-estimate the true
                    # lead time, which is the honest source of false positives
                    # in the drift rule.
                    "lead_time_sigma_days": round(
                        true_lt * float(rng.uniform(0.06, 0.34)), 2
                    ),
                    "reliability_tier": rng.choice(
                        ["A", "B", "C"], p=[0.35, 0.45, 0.20]
                    ),
                }
            )
    return pd.DataFrame(rows)


def make_parts(rng: np.random.Generator, suppliers: pd.DataFrame) -> pd.DataFrame:
    rows = []
    for i in range(1, C.N_PARTS + 1):
        commodity, c_lo, c_hi, d_lo, d_hi, cv_lo, cv_hi = C.COMMODITIES[
            rng.integers(0, len(C.COMMODITIES))
        ]
        sup = suppliers.iloc[rng.integers(0, len(suppliers))]
        rows.append(
            {
                "part_id": f"P-{10000 + i}",
                "part_desc": f"{commodity} Assy Type-{rng.integers(1, 40)}",
                "commodity": commodity,
                "unit_cost_inr": round(float(rng.uniform(c_lo, c_hi)), 2),
                "primary_supplier_id": sup["supplier_id"],
                # true demand profile, before any plant split
                "_base_weekly_demand": float(rng.uniform(d_lo, d_hi)),
                "_demand_cv": float(rng.uniform(cv_lo, cv_hi)),
            }
        )
    return pd.DataFrame(rows)


def make_part_plant(rng: np.random.Generator, parts: pd.DataFrame) -> pd.DataFrame:
    """Explode parts to the part x plant grain — the real MRP planning grain."""
    plant_ids = [p[0] for p in C.PLANTS]
    rows = []
    for _, p in parts.iterrows():
        k = int(rng.choice([1, 2, 3], p=C.MULTI_PLANT_P))
        chosen = rng.choice(plant_ids, size=k, replace=False)
        for plant_id in chosen:
            share = float(rng.uniform(0.55, 1.0)) if k > 1 else 1.0
            rows.append(
                {
                    "part_id": p["part_id"],
                    "plant_id": plant_id,
                    "commodity": p["commodity"],
                    "unit_cost_inr": p["unit_cost_inr"],
                    "primary_supplier_id": p["primary_supplier_id"],
                    "_base_weekly_demand": p["_base_weekly_demand"] * share,
                    "_demand_cv": p["_demand_cv"],
                }
            )
    return pd.DataFrame(rows).reset_index(drop=True)


# ---------------------------------------------------------------------------
# 2. assign the planted defects
# ---------------------------------------------------------------------------
def assign_defects(rng: np.random.Generator, pp: pd.DataFrame):
    """
    Pick which (part, plant) planning records get which defect.

    Defects are drawn without replacement from a shuffled pool so they are
    mostly disjoint, then a small overlap set is added back on purpose —
    real master data is rarely wrong in exactly one way.
    """
    n = len(pp)
    pool = rng.permutation(n).tolist()
    flags = {k: np.zeros(n, dtype=bool) for k in C.PLANTED}
    cursor = 0
    for defect, count in C.PLANTED.items():
        idx = pool[cursor : cursor + count]
        cursor += count
        flags[defect][idx] = True

    # deliberate overlap: 12 records carry a second defect
    overlap_idx = rng.choice(pool[:cursor], size=12, replace=False)
    for i, rec in enumerate(overlap_idx):
        extra = list(C.PLANTED.keys())[i % len(C.PLANTED)]
        flags[extra][rec] = True

    # healthy records with mild natural drift -> source of honest false positives
    natural = pool[cursor : cursor + C.N_NATURAL_DRIFT]
    natural_drift = np.zeros(n, dtype=bool)
    natural_drift[natural] = True

    for k, v in flags.items():
        pp[f"_defect_{k}"] = v
    pp["_natural_drift"] = natural_drift

    # direction of the lead-time error: understated (shortages) vs overstated
    pp["_lt_understated"] = False
    lt_rows = pp.index[pp["_defect_STALE_LEAD_TIME"]].to_numpy()
    understated = rng.choice(lt_rows, size=int(len(lt_rows) * 0.65), replace=False)
    pp.loc[understated, "_lt_understated"] = True

    return pp


# ---------------------------------------------------------------------------
# 3. demand history (with a variability regime change for stale-SS records)
# ---------------------------------------------------------------------------
REGIME_CHANGE_WEEK = 60


def make_demand(rng: np.random.Generator, pp: pd.DataFrame) -> pd.DataFrame:
    weeks = _week_starts()
    wk_idx = np.arange(C.WEEKS)
    # mild shared seasonality so the series don't look like pure noise
    season = 1.0 + 0.12 * np.sin(2 * np.pi * wk_idx / 52.0)

    frames = []
    for _, r in pp.iterrows():
        base = r["_base_weekly_demand"]
        cv = r["_demand_cv"]
        sigma = np.full(C.WEEKS, base * cv)

        if r["_defect_STALE_SAFETY_STOCK"]:
            # variability roughly doubles partway through, mean barely moves.
            # The safety stock was set BEFORE this and never revisited.
            sigma[REGIME_CHANGE_WEEK:] *= float(rng.uniform(2.0, 2.8))
        elif r["_natural_drift"]:
            sigma[REGIME_CHANGE_WEEK:] *= float(rng.uniform(1.05, 1.25))

        trend = np.linspace(1.0, float(rng.uniform(0.9, 1.15)), C.WEEKS)
        qty = rng.normal(base * season * trend, sigma)
        qty = np.clip(np.round(qty), 0, None)

        frames.append(
            pd.DataFrame(
                {
                    "part_id": r["part_id"],
                    "plant_id": r["plant_id"],
                    "week_start_date": weeks,
                    "qty_issued": qty.astype(int),
                }
            )
        )
    return pd.concat(frames, ignore_index=True)


# ---------------------------------------------------------------------------
# 4. set the planning parameters (correct for healthy, corrupted for defective)
# ---------------------------------------------------------------------------
def build_part_master(
    rng: np.random.Generator,
    pp: pd.DataFrame,
    demand: pd.DataFrame,
    suppliers: pd.DataFrame,
) -> pd.DataFrame:
    from scipy.stats import norm

    z = float(norm.ppf(C.TARGET_SERVICE_LEVEL))
    sup_lookup = suppliers.set_index("supplier_id")

    # demand stats, split at the regime change so we can set a "stale" SS
    weeks = _week_starts()
    cut = weeks[REGIME_CHANGE_WEEK]
    pre = demand[demand["week_start_date"] < cut]
    post = demand[demand["week_start_date"] >= cut]

    g_all = demand.groupby(["part_id", "plant_id"])["qty_issued"]
    g_pre = pre.groupby(["part_id", "plant_id"])["qty_issued"]
    g_post = post.groupby(["part_id", "plant_id"])["qty_issued"]

    stats = pd.DataFrame(
        {
            "avg_weekly": g_all.mean(),
            "sd_weekly_pre": g_pre.std(ddof=1),
            "avg_weekly_pre": g_pre.mean(),
            "sd_weekly_post": g_post.std(ddof=1),
            "avg_weekly_post": g_post.mean(),
        }
    ).reset_index()

    pm = pp.merge(stats, on=["part_id", "plant_id"], how="left")
    rows = []

    for _, r in pm.iterrows():
        sup = sup_lookup.loc[r["primary_supplier_id"]]
        true_lt = float(sup["true_lead_time_days"])
        avg_monthly = float(r["avg_weekly"]) * 4.33

        # ---- lead time -------------------------------------------------
        if r["_defect_STALE_LEAD_TIME"]:
            if r["_lt_understated"]:
                factor = float(rng.uniform(0.55, 0.74))   # drift 26%..45% low
            else:
                factor = float(rng.uniform(1.30, 1.70))   # drift 30%..70% high
        elif r["_natural_drift"]:
            factor = float(rng.choice([1.0, -1.0])) * float(
                rng.uniform(0.08, 0.17)
            ) + 1.0
        else:
            factor = 1.0 + float(rng.uniform(-0.05, 0.05))
        planned_lt = max(1, int(round(true_lt * factor)))

        # ---- MOQ -------------------------------------------------------
        if r["_defect_OVERSIZED_MOQ"]:
            moq_months = float(rng.uniform(4.0, 7.5))
        else:
            moq_months = float(rng.uniform(0.4, 1.6))
        moq = max(1, int(round(avg_monthly * moq_months)))

        # ---- lot size / rounding value ---------------------------------
        if r["_defect_WRONG_LOT_SIZE"]:
            lot_months = float(rng.uniform(2.5, 5.5))
        else:
            lot_months = float(rng.uniform(0.2, 1.0))
        lot_size = max(1, int(round(avg_monthly * lot_months)))

        # ---- safety stock ----------------------------------------------
        lt_weeks = planned_lt / 7.0
        if r["_defect_STALE_SAFETY_STOCK"]:
            # computed from the OLD (pre-regime-change) variability
            sd = float(r["sd_weekly_pre"])
            # Keep the review date inside the demand history window, otherwise
            # there is no "before" period to measure the old variability from
            # and the engine has nothing to compare against.
            review = C.AS_OF_DATE - timedelta(
                days=int(rng.integers(C.SS_REVIEW_STALE_DAYS + 40, 620))
            )
        else:
            sd = float(r["sd_weekly_post"])
            review = C.AS_OF_DATE - timedelta(days=int(rng.integers(20, 300)))
        safety_stock = max(0, int(round(z * sd * np.sqrt(max(lt_weeks, 0.2)))))

        # ---- PFEP attributes -------------------------------------------
        pack_size = int(rng.choice([10, 20, 24, 48, 50, 100, 200]))
        storage_location = f"{r['plant_id'][-3:]}-{rng.integers(1, 9)}{rng.choice(list('ABCD'))}-{rng.integers(10, 99)}"
        delivery_frequency = str(
            rng.choice(["DAILY", "2X_WEEK", "WEEKLY", "FORTNIGHTLY", "MONTHLY"])
        )
        if r["_defect_PFEP_INCOMPLETE"]:
            # blank out 1-3 of the PFEP fields
            victims = rng.choice(
                ["pack", "loc", "freq"], size=int(rng.integers(1, 4)), replace=False
            )
            if "pack" in victims:
                pack_size = None
            if "loc" in victims:
                storage_location = None
            if "freq" in victims:
                delivery_frequency = None

        annual_value = float(r["avg_weekly"]) * 52 * float(r["unit_cost_inr"])

        rows.append(
            {
                "part_id": r["part_id"],
                "plant_id": r["plant_id"],
                "commodity": r["commodity"],
                "unit_cost_inr": r["unit_cost_inr"],
                "primary_supplier_id": r["primary_supplier_id"],
                "planned_lead_time_days": planned_lt,
                "moq": moq,
                "lot_size": lot_size,
                "safety_stock_qty": safety_stock,
                "safety_stock_review_date": review,
                "pack_size": pack_size,
                "storage_location": storage_location,
                "delivery_frequency": delivery_frequency,
                "_annual_value": annual_value,
                # private columns the engine must not read
                "_true_lead_time_days": true_lt,
                # how far planned was deliberately moved off true, so the
                # evaluation can quantify unlabelled drift on healthy records
                "_lt_planned_factor": factor,
                "_lead_time_sigma_days": float(sup["lead_time_sigma_days"]),
                "_avg_weekly": float(r["avg_weekly"]),
                "_sd_weekly_post": float(r["sd_weekly_post"]),
                "_lt_understated": bool(r["_lt_understated"]),
                **{f"_defect_{k}": bool(r[f"_defect_{k}"]) for k in C.PLANTED},
                "_natural_drift": bool(r["_natural_drift"]),
            }
        )

    pm = pd.DataFrame(rows)

    # ABC classification on annual consumption value (Pareto)
    pm = pm.sort_values("_annual_value", ascending=False).reset_index(drop=True)
    cum = pm["_annual_value"].cumsum() / pm["_annual_value"].sum()
    pm["abc_class"] = np.where(cum <= 0.80, "A", np.where(cum <= 0.95, "B", "C"))
    planners = [f"PLN-{i:02d}" for i in range(1, 13)]
    pm["planner_id"] = [planners[i % len(planners)] for i in range(len(pm))]
    return pm


# ---------------------------------------------------------------------------
# 5. purchase orders + receipts  (the evidence for actual lead time)
# ---------------------------------------------------------------------------
def make_pos(rng: np.random.Generator, pm: pd.DataFrame) -> tuple:
    po_rows, rc_rows = [], []
    po_n, rc_n = 0, 0

    for _, r in pm.iterrows():
        avg_weekly = max(r["_avg_weekly"], 0.5)
        order_qty = max(int(r["moq"]), int(r["lot_size"]), 1)
        # weeks of coverage one order buys -> ordering cadence
        cadence_weeks = max(1.0, order_qty / avg_weekly)
        n_orders = int(max(3, min(90, C.WEEKS / cadence_weeks)))

        true_lt = r["_true_lead_time_days"]
        sigma = max(r["_lead_time_sigma_days"], 0.5)

        for k in range(n_orders):
            po_n += 1
            offset_days = int(k * (C.WEEKS * 7) / n_orders)
            order_date = C.START_DATE + timedelta(days=offset_days)
            promised_date = order_date + timedelta(
                days=int(r["planned_lead_time_days"])
            )

            po_rows.append(
                {
                    "po_id": f"PO-{po_n:07d}",
                    "part_id": r["part_id"],
                    "plant_id": r["plant_id"],
                    "supplier_id": r["primary_supplier_id"],
                    "order_date": order_date,
                    "promised_date": promised_date,
                    "qty_ordered": order_qty,
                }
            )

            # the supplier performs to its TRUE capability, not the planned LT
            actual_lt = max(1, int(round(rng.normal(true_lt, sigma))))
            receipt_date = order_date + timedelta(days=actual_lt)
            if receipt_date > C.AS_OF_DATE:
                continue

            rc_n += 1
            # occasional short shipment
            qty_recv = order_qty
            if rng.random() < 0.06:
                qty_recv = int(order_qty * float(rng.uniform(0.80, 0.98)))

            rc_rows.append(
                {
                    "receipt_id": f"RC-{rc_n:07d}",
                    "po_id": f"PO-{po_n:07d}",
                    "part_id": r["part_id"],
                    "plant_id": r["plant_id"],
                    "supplier_id": r["primary_supplier_id"],
                    "receipt_date": receipt_date,
                    "qty_received": qty_recv,
                }
            )

    return pd.DataFrame(po_rows), pd.DataFrame(rc_rows)


# ---------------------------------------------------------------------------
# 6. weekly MRP exception messages (the symptom the planner actually sees)
# ---------------------------------------------------------------------------
BASE_RATES = {
    "EXPEDITE": 0.022,
    "DE_EXPEDITE": 0.018,
    "CANCEL": 0.009,
    "RESCHEDULE_IN": 0.024,
    "RESCHEDULE_OUT": 0.024,
}


def _rates_for(r) -> dict:
    """Weekly firing probability per exception type for one planning record."""
    p = dict(BASE_RATES)

    if r["_defect_STALE_LEAD_TIME"]:
        if r["_lt_understated"]:
            p["EXPEDITE"] = 0.52
            p["RESCHEDULE_IN"] = 0.44
        else:
            p["DE_EXPEDITE"] = 0.47
            p["RESCHEDULE_OUT"] = 0.41

    if r["_defect_OVERSIZED_MOQ"]:
        p["CANCEL"] = max(p["CANCEL"], 0.38)
        p["DE_EXPEDITE"] = max(p["DE_EXPEDITE"], 0.42)
        p["RESCHEDULE_OUT"] = max(p["RESCHEDULE_OUT"], 0.33)

    if r["_defect_STALE_SAFETY_STOCK"]:
        p["EXPEDITE"] = max(p["EXPEDITE"], 0.45)
        p["RESCHEDULE_IN"] = max(p["RESCHEDULE_IN"], 0.36)

    if r["_defect_WRONG_LOT_SIZE"]:
        p["RESCHEDULE_OUT"] = max(p["RESCHEDULE_OUT"], 0.40)
        p["DE_EXPEDITE"] = max(p["DE_EXPEDITE"], 0.30)

    if r["_natural_drift"]:
        for k in p:
            p[k] *= 1.6

    return p


def make_exceptions(rng: np.random.Generator, pm: pd.DataFrame) -> pd.DataFrame:
    weeks = _week_starts()
    rows = []
    msg_n = 0

    for _, r in pm.iterrows():
        rates = _rates_for(r)
        # exceptions driven by stale safety stock only appear after the
        # demand regime actually changed
        ss_defect = r["_defect_STALE_SAFETY_STOCK"]
        lt_gap = r["_true_lead_time_days"] - r["planned_lead_time_days"]

        for wi, wk in enumerate(weeks):
            for etype, p in rates.items():
                eff = p
                if ss_defect and etype in ("EXPEDITE", "RESCHEDULE_IN"):
                    if wi < REGIME_CHANGE_WEEK:
                        eff = BASE_RATES[etype]
                if rng.random() >= eff:
                    continue

                msg_n += 1
                # days_deviation: how far MRP wants to move the order
                if etype in ("EXPEDITE", "RESCHEDULE_IN"):
                    base = max(2.0, abs(lt_gap)) if lt_gap > 0 else 4.0
                    dev = -abs(int(round(rng.normal(base, base * 0.4))))
                elif etype in ("DE_EXPEDITE", "RESCHEDULE_OUT"):
                    base = max(2.0, abs(lt_gap)) if lt_gap < 0 else 4.0
                    dev = abs(int(round(rng.normal(base, base * 0.4))))
                else:
                    dev = 0

                rows.append(
                    {
                        "message_id": f"MSG-{msg_n:08d}",
                        "mrp_run_date": wk,
                        "part_id": r["part_id"],
                        "plant_id": r["plant_id"],
                        "exception_type": etype,
                        "exception_qty": int(
                            max(1, round(r["_avg_weekly"] * rng.uniform(0.5, 2.5)))
                        ),
                        "days_deviation": int(dev),
                        "planner_id": r["planner_id"],
                    }
                )

    return pd.DataFrame(rows)


# ---------------------------------------------------------------------------
# 7. second source: supplier scorecards (CSV / Excel in the real world)
# ---------------------------------------------------------------------------
def make_t_critical() -> pd.DataFrame:
    """
    Two-tailed critical t values by degrees of freedom.

    SQL has no inverse t-distribution, exactly as it has no inverse normal,
    so the critical values are precomputed here and shipped as reference data.
    The engine then only has to compare |t| against a column, which keeps the
    test portable to Oracle and Databricks unchanged.
    """
    from scipy.stats import t as tdist

    dfs = list(range(1, 501))
    return pd.DataFrame(
        {
            "df": dfs,
            "t_crit_010": [round(float(tdist.ppf(1 - 0.10 / 2, d)), 6) for d in dfs],
            "t_crit_005": [round(float(tdist.ppf(1 - 0.05 / 2, d)), 6) for d in dfs],
            "t_crit_001": [round(float(tdist.ppf(1 - 0.01 / 2, d)), 6) for d in dfs],
        }
    )


def make_scorecards(
    rng: np.random.Generator, suppliers: pd.DataFrame, receipts: pd.DataFrame,
    pos: pd.DataFrame
) -> pd.DataFrame:
    j = receipts.merge(
        pos[["po_id", "order_date", "promised_date"]], on="po_id", how="left"
    )
    j["lead_time_days"] = (
        pd.to_datetime(j["receipt_date"]) - pd.to_datetime(j["order_date"])
    ).dt.days
    j["on_time"] = pd.to_datetime(j["receipt_date"]) <= pd.to_datetime(
        j["promised_date"]
    )
    j["quarter"] = pd.to_datetime(j["receipt_date"]).dt.to_period("Q").astype(str)

    g = j.groupby(["supplier_id", "quarter"]).agg(
        receipts_count=("receipt_id", "count"),
        otd_pct=("on_time", "mean"),
        avg_lead_time_days=("lead_time_days", "mean"),
    ).reset_index()

    g["otd_pct"] = (g["otd_pct"] * 100).round(1)
    g["avg_lead_time_days"] = g["avg_lead_time_days"].round(1)
    g["quality_ppm"] = [
        int(max(0, rng.normal(1200, 900))) for _ in range(len(g))
    ]
    return g


# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
def main() -> None:
    rng = np.random.default_rng(C.SEED)
    fake = Faker("en_US")
    Faker.seed(C.SEED)

    os.makedirs(C.BRONZE_DIR, exist_ok=True)
    os.makedirs(C.GOLD_DIR, exist_ok=True)

    print("1/8  plants + suppliers ...")
    plants = make_plants()
    suppliers = make_suppliers(rng, fake)

    print("2/8  parts -> part x plant planning records ...")
    parts = make_parts(rng, suppliers)
    pp = make_part_plant(rng, parts)
    print(f"      {len(parts)} parts, {len(pp)} part x plant records")

    print("3/8  planting defects ...")
    pp = assign_defects(rng, pp)

    print("4/8  demand history ...")
    demand = make_demand(rng, pp)

    print("5/8  planning parameters (corrupted where planted) ...")
    pm = build_part_master(rng, pp, demand, suppliers)

    print("6/8  purchase orders + receipts ...")
    pos, receipts = make_pos(rng, pm)
    print(f"      {len(pos)} POs, {len(receipts)} receipts")

    print("7/8  MRP exception messages ...")
    exceptions = make_exceptions(rng, pm)
    print(f"      {len(exceptions)} exception messages")

    print("8/8  supplier scorecards ...")
    scorecards = make_scorecards(rng, suppliers, receipts, pos)

    # ---- ground truth -------------------------------------------------
    gt_rows = []
    for _, r in pm.iterrows():
        for defect in C.PLANTED:
            if r[f"_defect_{defect}"]:
                gt_rows.append(
                    {
                        "part_id": r["part_id"],
                        "plant_id": r["plant_id"],
                        "defect_type": defect,
                        "planted_detail": (
                            "understated" if defect == "STALE_LEAD_TIME"
                            and r["_lt_understated"] else
                            "overstated" if defect == "STALE_LEAD_TIME" else ""
                        ),
                    }
                )
    ground_truth = pd.DataFrame(gt_rows)

    # ---- write bronze (private "_" columns stripped) -------------------
    public_pm = pm[[c for c in pm.columns if not c.startswith("_")]]

    out = {
        "dim_plant": plants,
        "dim_supplier": suppliers[
            [c for c in suppliers.columns if not c.startswith("_")]
        ].drop(columns=["true_lead_time_days", "lead_time_sigma_days"]),
        "part_master": public_pm,
        "purchase_orders": pos,
        "po_receipts": receipts,
        "demand_history": demand,
        "mrp_exception_messages": exceptions,
        "supplier_scorecard": scorecards,
        "ref_t_critical": make_t_critical(),
    }
    for name, df in out.items():
        path = os.path.join(C.BRONZE_DIR, f"{name}.csv")
        df.to_csv(path, index=False)
        print(f"      wrote {name:26s} {len(df):>8,} rows")

    gt_path = os.path.join(C.DATA_DIR, "ground_truth.csv")
    ground_truth.to_csv(gt_path, index=False)
    print(f"      wrote ground_truth            {len(ground_truth):>8,} rows")

    # Records carrying mild, UNLABELLED lead-time drift. These are not planted
    # defects and must not be detected, but they do have real drift, so when
    # the engine flags one it is a labelling limitation rather than a logic
    # error. evaluate.py uses this to classify false positives honestly.
    nd = pm.loc[
        pm["_natural_drift"],
        ["part_id", "plant_id", "planned_lead_time_days",
         "_true_lead_time_days", "_lt_planned_factor"],
    ].copy()
    nd["unlabelled_drift_pct"] = (nd["_lt_planned_factor"] - 1.0).abs().round(4)
    nd = nd.rename(columns={"_true_lead_time_days": "true_lead_time_days"})
    nd = nd.drop(columns=["_lt_planned_factor"])
    nd.to_csv(os.path.join(C.DATA_DIR, "unlabelled_drift.csv"), index=False)
    print(f"      wrote unlabelled_drift        {len(nd):>8,} rows")

    print("\nPlanted defect summary (what the engine must rediscover):")
    print(ground_truth["defect_type"].value_counts().to_string())


if __name__ == "__main__":
    main()
