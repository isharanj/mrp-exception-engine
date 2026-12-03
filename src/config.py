"""
Central configuration for the MRP Exception Root-Cause Engine.

Everything that controls the shape of the synthetic dataset, the detection
thresholds and the cost model lives here, so the engine can be re-tuned
without touching logic.
"""
from __future__ import annotations

from datetime import date, timedelta

# ---------------------------------------------------------------------------
# Reproducibility
# ---------------------------------------------------------------------------
SEED = 42

# ---------------------------------------------------------------------------
# Dataset shape
# ---------------------------------------------------------------------------
N_PARTS = 500
N_SUPPLIERS = 60
WEEKS = 104                      # 2 years of weekly history
AS_OF_DATE = date(2026, 11, 30)  # "today" for the planning horizon
START_DATE = AS_OF_DATE - timedelta(weeks=WEEKS)

# Probability a part is planned at a 2nd / 3rd plant as well
MULTI_PLANT_P = [0.62, 0.28, 0.10]   # 1 plant, 2 plants, 3 plants

PLANTS = [
    # plant_id, plant_name, country, region
    ("PLT-PUN", "Pune Engine Plant",       "India", "APAC"),
    ("PLT-PHA", "Phaltan Megasite",        "India", "APAC"),
    ("PLT-JAM", "Jamshedpur Components",   "India", "APAC"),
]

# commodity, unit_cost_low, unit_cost_high, base weekly demand low/high, demand CV low/high
COMMODITIES = [
    ("Piston",        3500, 9000,   40, 260, 0.12, 0.38),
    ("Fuel Injector", 8000, 22000,  25, 180, 0.15, 0.45),
    ("Turbocharger", 18000, 45000,  10,  70, 0.18, 0.50),
    ("Gasket",         150,   900,  80, 600, 0.10, 0.30),
    ("Bearing",        600,  2500,  60, 420, 0.10, 0.32),
    ("Oil Seal",        80,   600, 100, 700, 0.09, 0.28),
    ("Valve",          400,  1800,  90, 520, 0.11, 0.33),
    ("Crankshaft",   15000, 38000,   8,  55, 0.20, 0.52),
    ("Filter",         300,  1200,  70, 480, 0.12, 0.34),
    ("Sensor",        2000,  7000,  20, 150, 0.16, 0.46),
]

# Supplier footprint: country -> (count, region, lead_time_low, lead_time_high)
SUPPLIER_FOOTPRINT = {
    "India":          (29, "Domestic",  7, 24),
    "Germany":        (6,  "Europe",   38, 66),
    "Italy":          (3,  "Europe",   40, 70),
    "United Kingdom": (3,  "Europe",   36, 62),
    "France":         (2,  "Europe",   38, 64),
    "Poland":         (2,  "Europe",   34, 58),
    "Czechia":        (2,  "Europe",   34, 58),
    "China":          (5,  "APAC",     30, 56),
    "United States":  (4,  "Americas", 34, 62),
    "Mexico":         (2,  "Americas", 36, 64),
    "Brazil":         (1,  "Americas", 40, 68),
    "Turkey":         (1,  "EMEA",     28, 50),
}

EXCEPTION_TYPES = [
    "EXPEDITE",
    "DE_EXPEDITE",
    "CANCEL",
    "RESCHEDULE_IN",
    "RESCHEDULE_OUT",
]

# ---------------------------------------------------------------------------
# Planted defects  (the ground truth the engine must rediscover)
# ---------------------------------------------------------------------------
PLANTED = {
    "STALE_LEAD_TIME":   40,   # planned LT no longer matches what the supplier actually does
    "OVERSIZED_MOQ":     25,   # MOQ far above real consumption
    "STALE_SAFETY_STOCK": 30,  # SS never re-reviewed after demand variability shifted
    "WRONG_LOT_SIZE":     20,  # lot / rounding value forces oversized orders
    "PFEP_INCOMPLETE":    95,  # missing pack size / storage location / delivery frequency
}

# A handful of healthy parts are given mild natural drift so that precision
# is a real measurement and not an artefact of a clean/dirty binary split.
N_NATURAL_DRIFT = 45

# ---------------------------------------------------------------------------
# Detection thresholds  (these are the "rules" of the root-cause engine)
# ---------------------------------------------------------------------------
# --- lead-time drift ------------------------------------------------------
# Two gates, deliberately separate concerns:
#
#   1. SIGNIFICANCE. Is the gap between actual and planned lead time
#      distinguishable from sampling noise, given this supplier's own
#      variability and how many deliveries we have? One-sample t-test of the
#      observed lead times against the planned value (a constant in the ERP).
#      This replaces a flat minimum-receipt count: 8 steady deliveries and 8
#      erratic ones carry very different amounts of evidence.
#
#   2. MATERIALITY. Is the gap big enough to be worth re-planning? A 2-day
#      drift on a 60-day lead time can be highly significant with enough
#      deliveries and still not worth a planner's afternoon. Significance
#      without an effect size is how you generate noise.
#
# A detection needs BOTH. Drift that is significant but below the action
# threshold goes to a watchlist instead of the action list.
LEAD_TIME_DRIFT_PCT      = 0.20   # materiality: action threshold, relative
LEAD_TIME_DRIFT_DAYS     = 2.0    # materiality: action threshold, absolute
LEAD_TIME_MONITOR_PCT    = 0.10   # materiality: watchlist threshold
LEAD_TIME_ALPHA          = 0.05   # significance level, two-tailed
LEAD_TIME_MIN_RECEIPTS   = 3      # bare floor: need n>=3 for a sample SD
MOQ_MONTHS_OF_DEMAND     = 3.0    # MOQ > 3x average monthly demand
LOT_SIZE_MONTHS_DEMAND   = 1.5    # lot size > 1.5x average monthly demand
SS_REVIEW_STALE_DAYS     = 365    # safety stock not reviewed in over a year
SS_CV_SHIFT_PCT          = 0.25   # demand CV moved by more than 25% since review
RECURRENCE_WINDOW_WEEKS  = 52     # look-back for "is this coming back?"
RECURRENCE_MIN_WEEKS     = 12     # fired in >= 12 distinct weeks of that window
RECURRENCE_MIN_STREAK    = 4      # or >= 4 consecutive weeks

# ---------------------------------------------------------------------------
# Service level / safety stock
# ---------------------------------------------------------------------------
TARGET_SERVICE_LEVEL = 0.95       # default for the recommendation engine
WHATIF_SERVICE_LEVELS = [0.80, 0.85, 0.90, 0.95, 0.975, 0.99]

# ---------------------------------------------------------------------------
# Cost model (INR)
# ---------------------------------------------------------------------------
INVENTORY_CARRYING_RATE = 0.22    # annual holding cost as % of unit cost
EXPEDITE_FREIGHT_COST = {         # cost of one expedite event, by supplier region
    "Domestic": 8_000,
    "APAC":     26_000,
    "EMEA":     32_000,
    "Europe":   45_000,
    "Americas": 48_000,
}
SHORTAGE_PENALTY_MULTIPLIER = 2.5  # line-stop cost as a multiple of part value

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
import os

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DATA_DIR = os.path.join(ROOT, "data")
BRONZE_DIR = os.path.join(DATA_DIR, "bronze")
GOLD_DIR = os.path.join(DATA_DIR, "gold")
SQL_DIR = os.path.join(ROOT, "sql")
DUCKDB_PATH = os.path.join(DATA_DIR, "mrp.duckdb")
DOCS_DIR = os.path.join(ROOT, "docs")
