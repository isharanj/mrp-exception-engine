# Running this on Oracle and Databricks

The engine is written in portable SQL on purpose. The logic — window
functions, CTEs, gap-and-islands, the threshold rules — does not change
between platforms. Only a handful of function names do.

Current state: everything runs locally on **DuckDB**, which executes the same
ANSI window-function SQL the warehouse platforms do. That is why the migration
below is a find-and-replace rather than a rebuild.

---

## Dialect differences

| What the engine does | DuckDB (current) | Oracle | Databricks SQL |
|---|---|---|---|
| Day difference | `DATE_DIFF('day', a, b)` | `b - a` (returns days) | `DATEDIFF(b, a)` |
| Week difference | `DATE_DIFF('week', a, b)` | `TRUNC((b - a) / 7)` | `DATEDIFF(b, a) / 7` |
| Date minus N days | `d - INTERVAL '364 days'` | `d - 364` | `DATE_SUB(d, 364)` |
| Truncate to month | `DATE_TRUNC('month', d)` | `TRUNC(d, 'MM')` | `DATE_TRUNC('MONTH', d)` |
| 90th percentile | `QUANTILE_CONT(x, 0.9)` | `PERCENTILE_CONT(0.9) WITHIN GROUP (ORDER BY x)` | `PERCENTILE(x, 0.9)` |
| Sample stddev | `STDDEV_SAMP(x)` | `STDDEV_SAMP(x)` | `STDDEV_SAMP(x)` |
| Arbitrary value in a group | `ANY_VALUE(x)` | `MAX(x)` | `ANY_VALUE(x)` |
| Concatenate, skipping nulls | `CONCAT_WS(', ', a, b)` | `RTRIM(a \|\| ', ' \|\| b, ', ')` | `CONCAT_WS(', ', a, b)` |
| Ceiling to integer | `CAST(CEIL(x) AS INTEGER)` | `CEIL(x)` | `CAST(CEIL(x) AS INT)` |
| Create or replace | `CREATE OR REPLACE TABLE` | `DROP` + `CREATE` (no OR REPLACE for tables) | `CREATE OR REPLACE TABLE` |
| Read a CSV directly | `read_csv_auto('f.csv')` | external table + `ORACLE_LOADER` | `read_files('/Volumes/.../f.csv')` |
| Inverse normal (z) | lookup table | lookup table | lookup table |

Nothing in the engine uses a proprietary function, a stored procedure, or a
platform-specific optimiser hint.

---

## Oracle Free

Oracle is the **source** half of the architecture: the ERP extract lands
there, which is where a real planner's data would live.

1. Install Oracle Free (formerly XE), or run the container:

   ```powershell
   docker run -d --name oracle-free -p 1521:1521 -e ORACLE_PASSWORD=mrp_pw container-registry.oracle.com/database/free:latest
   ```

2. Create the schema:

   ```powershell
   sqlplus system/mrp_pw@localhost:1521/FREEPDB1 @sql/oracle/ddl_oracle.sql
   ```

3. Load `data/bronze/*.csv` using the external-table block commented at the
   bottom of `ddl_oracle.sql`, or SQL*Loader.

4. Point the silver layer at Oracle instead of the local CSVs. The simplest
   bridge is to read Oracle from Python and hand the frames to DuckDB:

   ```python
   import oracledb, duckdb
   con_ora = oracledb.connect(user="mrp", password="mrp_pw",
                              dsn="localhost:1521/FREEPDB1")
   part_master = pd.read_sql("SELECT * FROM part_master", con_ora)
   duck = duckdb.connect("data/mrp.duckdb")
   duck.register("bronze_part_master", part_master)
   ```

   Everything downstream of `01_bronze.sql` then runs unchanged.

> **Why Oracle is worth adding:** it is the one line in the architecture that
> you cannot honestly claim from a local file. If the JD asks about Oracle,
> you want to have actually connected to it, written the DDL, and hit a
> SQL*Loader error or two.

---

## Databricks

Databricks is the **lakehouse** half: bronze → silver → gold as managed
tables, which is the "modern data platform" line in the JD.

**Important:** Databricks *Community Edition* was retired. The current free
tier is **Databricks Free Edition** (`databricks.com/learn/free-edition`).
Older tutorials point at signup links that no longer work.

1. Create a free workspace and a Unity Catalog volume.
2. Upload `data/bronze/*.csv` to the volume.
3. Create a SQL notebook and paste the three scripts in order, with these
   changes:
   - Replace `read_csv_auto('{BRONZE}/x.csv')` with
     `read_files('/Volumes/main/mrp/bronze/x.csv', format => 'csv', header => true)`
   - Replace `DATE_DIFF('day', a, b)` with `DATEDIFF(b, a)`
   - Replace `QUANTILE_CONT(x, 0.90)` with `PERCENTILE(x, 0.90)`
   - Prefix table names with your catalog and schema, e.g. `main.mrp.silver_planning_record`
4. Add `USING DELTA` to the gold tables so they are queryable from Power BI
   over the SQL warehouse connector.

Connecting Power BI to Databricks directly (instead of the CSVs) means the
report refreshes against the lakehouse rather than a folder — worth doing
once, because it is the question an interviewer asks next.

---

## What stays the same everywhere

- `02_silver.sql` — the measurement layer. Window functions only.
- `03_gold.sql` — the rules, the cost model, the what-if curve.
- `src/evaluate.py` — precision/recall against ground truth.
- The Power BI model and every DAX measure in `POWERBI_SPEC.md`.

That is the point of keeping the logic in SQL rather than in a notebook full
of pandas: the engine is the SQL, and the SQL travels.
