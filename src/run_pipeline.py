"""
Orchestrator: bronze -> silver -> gold, then export the Power BI star schema.

Run:  python src/run_pipeline.py
"""
from __future__ import annotations

import os
import sys

import duckdb

import config as C

SCRIPTS = ["01_bronze.sql", "02_silver.sql", "03_gold.sql"]

# tables exported for Power BI (the star schema)
GOLD_EXPORTS = [
    # facts
    "gold_root_cause",
    "gold_cost_impact_ranked",
    "gold_action_list",
    "gold_lead_time_watchlist",
    "gold_exception_heatmap",
    "gold_whatif_service_level",
    "gold_pfep_health",
    "gold_parameter_recommendation",
    "gold_kpi_summary",
    # supporting / dimension
    "silver_exception_recurrence",
    "silver_planning_record",
    "silver_lead_time_stats",
    "silver_demand_stats",
    "bronze_dim_plant",
    "bronze_dim_supplier",
    "bronze_supplier_scorecard",
]


def _read_sql(name: str) -> str:
    path = os.path.join(C.SQL_DIR, name)
    with open(path, "r", encoding="utf-8") as f:
        sql = f.read()
    return (
        sql.replace("{BRONZE}", C.BRONZE_DIR.replace("\\", "/"))
        .replace("{AS_OF}", C.AS_OF_DATE.isoformat())
    )


def main() -> None:
    os.makedirs(C.GOLD_DIR, exist_ok=True)

    if not os.path.exists(os.path.join(C.BRONZE_DIR, "part_master.csv")):
        sys.exit("Bronze CSVs missing. Run `python src/generate_data.py` first.")

    if os.path.exists(C.DUCKDB_PATH):
        os.remove(C.DUCKDB_PATH)

    con = duckdb.connect(C.DUCKDB_PATH)

    for script in SCRIPTS:
        print(f"-- executing {script}")
        con.execute(_read_sql(script))

    print("\n-- row counts")
    for t in GOLD_EXPORTS:
        n = con.execute(f"SELECT COUNT(*) FROM {t}").fetchone()[0]
        print(f"   {t:35s} {n:>8,}")

    print("\n-- exporting gold layer to CSV for Power BI")
    for t in GOLD_EXPORTS:
        out = os.path.join(C.GOLD_DIR, f"{t}.csv").replace("\\", "/")
        con.execute(f"COPY {t} TO '{out}' (HEADER, DELIMITER ',')")
    print(f"   {len(GOLD_EXPORTS)} files -> {C.GOLD_DIR}")

    # ---- headline KPIs -------------------------------------------------
    print("\n==================== KPI SUMMARY ====================")
    kpi = con.execute("SELECT * FROM gold_kpi_summary").df().iloc[0]
    for k, v in kpi.items():
        print(f"   {k:42s} {v:>16,}" if isinstance(v, (int, float))
              else f"   {k:42s} {v}")

    print("\n==================== DETECTIONS BY ROOT CAUSE ====================")
    print(
        con.execute(
            """
            SELECT root_cause_code,
                   COUNT(*) AS detections,
                   SUM(CASE WHEN confidence='HIGH' THEN 1 ELSE 0 END) AS high_conf
            FROM gold_root_cause
            GROUP BY 1 ORDER BY 2 DESC
            """
        ).df().to_string(index=False)
    )

    print("\n==================== TOP 10 ACTIONS BY IMPACT ====================")
    print(
        con.execute(
            """
            SELECT impact_rank, part_id, plant_id, root_cause_code,
                   parameter_name, current_setting, recommended_setting,
                   total_impact_inr
            FROM gold_action_list
            ORDER BY impact_rank LIMIT 10
            """
        ).df().to_string(index=False)
    )

    con.close()
    print(f"\nDuckDB database: {C.DUCKDB_PATH}")


if __name__ == "__main__":
    main()
