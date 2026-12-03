"""
Scores the root-cause engine against the planted ground truth.

This is the file that turns "I built a dashboard" into "my engine found 39 of
the 43 parts with stale lead times, at 93% precision, and here is why it
missed the other four."

Reports, per defect class:
    precision = of the records we flagged, how many were really defective
    recall    = of the really defective records, how many did we find
    F1
at two operating points:
    ALL        - every detection the rules made
    HIGH only  - detections corroborated by a recurring exception signature

Then it diagnoses every miss (false negative) so the failure modes are
explainable rather than mysterious.

Run:  python src/evaluate.py
"""
from __future__ import annotations

import os

import duckdb
import pandas as pd

import config as C

DEFECTS = list(C.PLANTED.keys())


def _prf(tp: int, fp: int, fn: int) -> tuple:
    precision = tp / (tp + fp) if (tp + fp) else 0.0
    recall = tp / (tp + fn) if (tp + fn) else 0.0
    f1 = (
        2 * precision * recall / (precision + recall)
        if (precision + recall)
        else 0.0
    )
    return precision, recall, f1


def score(truth: pd.DataFrame, pred: pd.DataFrame) -> pd.DataFrame:
    rows = []
    for defect in DEFECTS:
        t = set(
            map(
                tuple,
                truth.loc[truth["defect_type"] == defect, ["part_id", "plant_id"]]
                .itertuples(index=False, name=None),
            )
        )
        p = set(
            map(
                tuple,
                pred.loc[pred["root_cause_code"] == defect, ["part_id", "plant_id"]]
                .itertuples(index=False, name=None),
            )
        )
        tp, fp, fn = len(t & p), len(p - t), len(t - p)
        precision, recall, f1 = _prf(tp, fp, fn)
        rows.append(
            {
                "defect_type": defect,
                "planted": len(t),
                "detected": len(p),
                "true_pos": tp,
                "false_pos": fp,
                "false_neg": fn,
                "precision": round(precision, 3),
                "recall": round(recall, 3),
                "f1": round(f1, 3),
            }
        )

    df = pd.DataFrame(rows)
    tot_tp = int(df["true_pos"].sum())
    tot_fp = int(df["false_pos"].sum())
    tot_fn = int(df["false_neg"].sum())
    precision, recall, f1 = _prf(tot_tp, tot_fp, tot_fn)
    df.loc[len(df)] = {
        "defect_type": "** OVERALL **",
        "planted": int(df["planted"].sum()),
        "detected": int(df["detected"].sum()),
        "true_pos": tot_tp,
        "false_pos": tot_fp,
        "false_neg": tot_fn,
        "precision": round(precision, 3),
        "recall": round(recall, 3),
        "f1": round(f1, 3),
    }
    return df


def diagnose_misses(con, truth: pd.DataFrame, pred: pd.DataFrame) -> pd.DataFrame:
    """For every planted defect we failed to detect, show why."""
    pred_keys = set(
        map(tuple, pred[["part_id", "plant_id", "root_cause_code"]]
            .itertuples(index=False, name=None))
    )
    misses = [
        r for r in truth[["part_id", "plant_id", "defect_type"]]
        .itertuples(index=False, name=None)
        if r not in pred_keys
    ]
    if not misses:
        return pd.DataFrame()

    m = pd.DataFrame(misses, columns=["part_id", "plant_id", "defect_type"])
    con.register("miss_tbl", m)
    return con.execute(
        """
        SELECT
            m.defect_type,
            m.part_id,
            m.plant_id,
            p.receipts_n,
            ROUND(p.lt_drift_pct * 100, 1)        AS lt_drift_pct,
            ROUND(p.moq_months_of_demand, 2)      AS moq_months,
            ROUND(p.lot_months_of_demand, 2)      AS lot_months,
            p.ss_review_age_days,
            ROUND(p.cv_shift_pct * 100, 1)        AS cv_shift_pct,
            COALESCE(CASE
                WHEN m.defect_type = 'STALE_LEAD_TIME'
                     AND (p.lt_significance NOT IN ('p<0.05','p<0.01')
                          OR NOT p.planned_outside_ci)
                     THEN 'not significant: ' || p.receipts_n
                          || ' receipts, 95% CI ' || ROUND(p.lt_ci_low,1)
                          || '-' || ROUND(p.lt_ci_high,1)
                          || 'd still contains planned '
                          || p.planned_lead_time_days || 'd'
                WHEN m.defect_type = 'STALE_LEAD_TIME'
                     THEN 'significant but immaterial: drift '
                          || ROUND(p.lt_drift_pct*100,1)
                          || '% is under the 20% action threshold'
                WHEN m.defect_type = 'STALE_SAFETY_STOCK'
                     AND p.ss_review_age_days <= 365
                     THEN 'review date not yet older than 365 days'
                WHEN m.defect_type = 'STALE_SAFETY_STOCK'
                     THEN 'CV shift ' || ROUND(p.cv_shift_pct*100,1)
                          || '% fell under the 25% threshold'
                WHEN m.defect_type = 'OVERSIZED_MOQ'
                     THEN 'MOQ = ' || ROUND(p.moq_months_of_demand,2)
                          || ' months, under the 3.0 threshold'
                WHEN m.defect_type = 'WRONG_LOT_SIZE'
                     THEN 'lot = ' || ROUND(p.lot_months_of_demand,2)
                          || ' months, under the 1.5 threshold'
                ELSE 'unclassified'
            END, 'evidence not computable from available history')
                                                  AS why_missed
        FROM miss_tbl m
        JOIN silver_planning_record p
          ON p.part_id = m.part_id AND p.plant_id = m.plant_id
        ORDER BY m.defect_type, m.part_id
        """
    ).df()


def main() -> None:
    gt_path = os.path.join(C.DATA_DIR, "ground_truth.csv")
    if not os.path.exists(C.DUCKDB_PATH):
        raise SystemExit("Run `python src/run_pipeline.py` first.")

    truth = pd.read_csv(gt_path)
    con = duckdb.connect(C.DUCKDB_PATH, read_only=True)
    pred_all = con.execute(
        "SELECT part_id, plant_id, root_cause_code, confidence FROM gold_root_cause"
    ).df()
    pred_high = pred_all[pred_all["confidence"] == "HIGH"]

    print("=" * 78)
    print("ROOT-CAUSE ENGINE ACCURACY  vs  PLANTED GROUND TRUTH")
    print("=" * 78)
    print(f"\nplanning records in scope : {con.execute('SELECT COUNT(*) FROM silver_planning_record').fetchone()[0]:,}")
    print(f"planted defects           : {len(truth):,}")
    print(f"detections (all)          : {len(pred_all):,}")
    print(f"detections (HIGH conf)    : {len(pred_high):,}")

    print("\n--- OPERATING POINT 1: all detections -----------------------------")
    all_scores = score(truth, pred_all)
    print(all_scores.to_string(index=False))

    print("\n--- OPERATING POINT 2: HIGH confidence only ------------------------")
    print("    (data defect corroborated by a recurring exception signature)")
    high_scores = score(truth, pred_high)
    print(high_scores.to_string(index=False))

    misses = diagnose_misses(con, truth, pred_all)
    if len(misses):
        print("\n--- WHY THE MISSES WERE MISSED ------------------------------------")
        print(misses.to_string(index=False))
    else:
        print("\nNo false negatives.")

    # false positives, so they can be inspected rather than hand-waved
    truth_keys = set(
        map(tuple, truth[["part_id", "plant_id", "defect_type"]]
            .itertuples(index=False, name=None))
    )
    fps = pred_all[
        ~pred_all.apply(
            lambda r: (r["part_id"], r["plant_id"], r["root_cause_code"])
            in truth_keys,
            axis=1,
        )
    ]
    if len(fps):
        print("\n--- FALSE POSITIVES, CLASSIFIED ------------------------------------")
        print("    Not every miss-label is a logic error. A record flagged for")
        print("    lead-time drift that genuinely HAS drift, but was not one of")
        print("    the injected defects, is a limit of the labels rather than a")
        print("    fault in the rule. unlabelled_drift.csv records those, so the")
        print("    distinction can be made from data instead of asserted.\n")

        nd_path = os.path.join(C.DATA_DIR, "unlabelled_drift.csv")
        if os.path.exists(nd_path):
            con.register("nd_tbl", pd.read_csv(nd_path))
        else:
            con.register(
                "nd_tbl",
                pd.DataFrame(
                    columns=["part_id", "plant_id", "unlabelled_drift_pct"]
                ),
            )

        con.register("fp_tbl", fps[["part_id", "plant_id", "root_cause_code"]])
        fp_detail = con.execute(
            """
            SELECT
                f.root_cause_code,
                f.part_id,
                f.plant_id,
                p.receipts_n,
                ROUND(p.lt_drift_pct * 100, 1)              AS measured_drift_pct,
                ROUND(nd.unlabelled_drift_pct * 100, 1)     AS real_drift_pct,
                ROUND(p.lt_actual_sd, 1)                    AS lt_sd,
                p.lt_significance,
                CASE
                    WHEN nd.part_id IS NOT NULL
                    THEN 'REAL DRIFT, NOT LABELLED (' ||
                         ROUND(nd.unlabelled_drift_pct * 100, 1) || '% injected)'
                    ELSE 'SPURIOUS - sampling noise'
                END                                         AS classification
            FROM fp_tbl f
            JOIN silver_planning_record p
              ON p.part_id = f.part_id AND p.plant_id = f.plant_id
            LEFT JOIN nd_tbl nd
              ON nd.part_id = f.part_id AND nd.plant_id = f.plant_id
            ORDER BY classification, p.receipts_n
            """
        ).df()
        print(fp_detail.to_string(index=False))

        n_real = int((fp_detail["classification"].str.startswith("REAL")).sum())
        n_spurious = len(fp_detail) - n_real
        print(
            f"\n    {n_real} of {len(fp_detail)} false positives are records with"
            f" genuine but unlabelled drift;\n    {n_spurious} are spurious."
        )
        fp_detail.to_csv(
            os.path.join(C.GOLD_DIR, "gold_model_false_positives.csv"), index=False
        )

    # ---- what the two gates each contributed ---------------------------
    print("\n--- LEAD-TIME GATES ------------------------------------------------")
    print(
        con.execute(
            """
            SELECT watch_reason,
                   COUNT(*)                        AS records,
                   ROUND(AVG(lt_drift_pct), 1)     AS avg_drift_pct,
                   ROUND(AVG(receipts_n), 1)       AS avg_receipts,
                   ROUND(AVG(receipts_needed_est)) AS avg_receipts_needed
            FROM gold_lead_time_watchlist
            GROUP BY watch_reason
            ORDER BY records DESC
            """
        ).df().to_string(index=False)
    )
    print(
        "\n    MONITOR               = real drift, under the 20% action bar"
        "\n    INSUFFICIENT_EVIDENCE = drift looks large, CI too wide to act on"
    )

    # ---- persist for the Power BI "Control" page -----------------------
    os.makedirs(C.GOLD_DIR, exist_ok=True)
    all_scores["operating_point"] = "ALL"
    high_scores["operating_point"] = "HIGH_CONFIDENCE"
    out = pd.concat([all_scores, high_scores], ignore_index=True)
    out_path = os.path.join(C.GOLD_DIR, "gold_model_accuracy.csv")
    out.to_csv(out_path, index=False)
    if len(misses):
        misses.to_csv(os.path.join(C.GOLD_DIR, "gold_model_misses.csv"), index=False)

    overall = all_scores[all_scores["defect_type"] == "** OVERALL **"].iloc[0]
    print("\n" + "=" * 78)
    print(
        f"HEADLINE: identified {int(overall['true_pos'])} of "
        f"{int(overall['planted'])} planted parameter defects  "
        f"(recall {overall['recall']:.0%}, precision {overall['precision']:.0%})"
    )
    print("=" * 78)
    con.close()


if __name__ == "__main__":
    main()
