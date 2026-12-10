# Batch Integration — RDBMS Extraction & Slicing Flow Spec

## 1. Purpose, Engine-Agnostic Slicing & End-to-End Flow

Extracts data from on-premise relational databases (`oracle`, `mssql`, `postgres`, `mysql`), applies in-flight PII encryption/masking, and dumps standard Parquet files to **RustFS `landing/`** (isolated by `run_date` + `run_id` + `_manifest.json`) with **zero Iceberg sort/shuffle**—releasing the OLTP DB immediately before the offline `load` step commits to **`raw` Apache Iceberg**.

**All 3 SQL slicing strategies (`DIRECT`, `EXACT_BOUNDARY`, `HASH_MODULO`) are engine-agnostic SQL patterns**—they can be executed by **Spark JDBC** (for huge/distributed pulls) **OR** by lightweight **Polars (`ConnectorX` / `ADBC`)** (using Python thread pools or Airflow dynamic task mapping).

```mermaid
flowchart TD
    Start["Airflow Task Triggered (T-1 / 40m / 1h)"] --> Creds["Fetch DB Creds + PII Key from OpenBao"]
    Creds --> Mode{"Extraction Mode"}

    Mode -->|FULL| FullFilter["Base Filter: 1=1\n(Init, __snp, __mnp, non-CDC __s2/__s4/__fu)"]
    Mode -->|INCREMENTAL| IncFilter["Bounded Time / Watermark Range\n(With Lookback Overlap; Never Open-Ended)"]

    FullFilter --> Strat{"Developer Slicing Strategy"}
    IncFilter --> Strat

    Strat -->|DIRECT| S1["Single Cursor Stream (fetchsize=10k)\n(Polars or Spark)"]
    Strat -->|EXACT_BOUNDARY| S2["ROW_NUMBER() Boundary Query (Single PK) ->\nCapped Predicates (16-64) -> Spark / Worker Pool"]
    Strat -->|HASH_MODULO| S3["DB Hash Bucket (0..N-1, 1+ PKs) ->\nParallel Partitioned Scan (Spark / Worker Pool)"]

    S1 --> Crypto["In-Flight Column Projection +\nPII Encrypt / Mask (OpenBao AES-256-GCM)"]
    S2 --> Crypto
    S3 --> Crypto

    Crypto --> Write["Write Parquet + _manifest.json to RustFS landing/\n(run_date=.../run_id=.../ | Zero Iceberg Shuffle)"]
    Write --> Load["Offline `load` Step -> polaris.{env}.raw.{domain}_{entity}"]
    Load --> Telemetry["Emit OpenLineage + Prometheus Metrics"]
```

---

## 2. Extraction Modes (What to Extract)

Supports **`T-1` daily** and **intra-day micro-batches (`40m` / `1h`)**.

### Mode A: Full Table Snapshot (`FULL`)
- **When to use**: Reference/lookup tables (`__snp`, `__mnp`), initial baseline syncs, or **non-CDC sources feeding `__s2` / `__s4` / `__fu`** (where downstream `diff_hash` + anti-joins detect inserts, updates, and deletes).
- **Filter**: No date filter (`1=1`).
- **Parallelization**: Sliced using `EXACT_BOUNDARY` or `HASH_MODULO`.

### Mode B: Bounded Watermark Slice (`INCREMENTAL`)
- **When to use**: Transaction ledgers, audit logs, or tables with reliable `updated_at` or monotonic `id`.
- **Mandatory Bounded Rule** *(never use open-ended `>=` without an upper bound)*:
  1. **Daily `T-1` Window**: Bounded start-of-day to end-of-day range (`>= :t_minus_1_start AND < :t_minus_1_end`, or `BETWEEN` date bounds). Never use equality `col = :T_MINUS_1` on `DATE`/`TIMESTAMP` columns that carry time-of-day, and never wrap the column in `TRUNC(col)` (preserves DB index usage).
  2. **Intra-day Timestamp Window (`40m` / `1h`)**: Bounded window with lookback overlap (`>= :window_start - lookback AND < :window_end`, or `BETWEEN`) to catch in-flight OLTP commits.
  3. **Monotonic ID Watermark**: Strictly non-overlapping bounded range (`BETWEEN :last_id + 1 AND :max_id`).
- **Idempotency**: When lookback overlap is enabled, the `raw` / `staging` merge deduplicates on Primary Key (retaining the latest `op_timestamp` / `tf_sourcing_at`).

*(Both modes support explicit column projection or `custom_sql` overrides to avoid pulling unnecessary wide `CLOB`/`BLOB` columns.)*

---

## 3. The 3 Developer-Selectable Slicing Strategies

Every strategy works orthogonally with **both `FULL` and `INCREMENTAL`**:

```mermaid
flowchart LR
    Dev["Config Selection"] --> Strat{"strategy:"}
    Strat --> S1["DIRECT\nSmall tables / deltas < 500k rows"]
    Strat --> S2["EXACT_BOUNDARY\nSingle PK (Int, String, UUID, or Gapped)"]
    Strat --> S3["HASH_MODULO\n1 to many PKs, or Unindexed Oracle"]
```

### Strategy 1: `DIRECT` (Single-Stream Cursor)
- **Best for**: Reference tables, lookups, and small `40m`/`1h` incremental windows (`< 500k` rows), or when DBAs enforce a single connection.
- **Flow**:
  1. Open a single read-only JDBC/ADBC cursor with streaming `fetchsize` (`10,000` rows per batch—no full-table memory buffering and no `ORDER BY`).
  2. Prefer lightweight **Polars (`ConnectorX`/`ADBC`) + `PyIceberg`** to avoid Spark JVM startup overhead; use Spark JDBC only if already inside a Spark session.
  3. Stream batches directly into `landing` Parquet / `raw` Iceberg.

### Strategy 2: `EXACT_BOUNDARY` (`ROW_NUMBER` Chunk Predicates — Single PK)
- **Best for**: **Any single-column PK** (`BIGINT` with gaps, String, UUID, Alphanumeric, or sequence IDs — prevents skewed/empty partitions), and **DBA timeout-limited sources**.
- **Guardrail**: Requires **exactly 1 `pk_column`** (`len(pk_columns) == 1`).
- **Flow**:
  1. Driver/planner counts rows under `base_filter` (`0` rows = empty guard, returns cleanly) and computes `chunk_size` dynamically so total predicates stay capped (`16–64` partitions max—preventing 1,000+ concurrent DB queries).
  2. Executes a `ROW_NUMBER() OVER (ORDER BY pk)` boundary query to fetch evenly spaced split keys.
  3. Builds type-safe bounded predicates (`pk >= b[i] AND pk < b[i+1]`), preserving index types.
  4. Executes predicates in parallel (via **Spark JDBC** `predicates=`, **Polars** worker pool, or Airflow dynamic tasks)—or **sequentially (`max_concurrency: 1`)** if DBAs forbid parallel connections while enforcing short per-query timeouts.

### Strategy 3: `HASH_MODULO` (1 to Many PKs or Unindexed Keys)
- **Best for**: **Composite multi-column PKs** (`1..N` columns), unindexed tables where `ORDER BY` sorting would spill to source `tempdb`, or single-PK tables when avoiding boundary pre-queries.
- **Flow**:
  1. Wrap the filtered query with a dialect-native deterministic bucket `0 .. N-1` as `partition_bucket`:
     - **Oracle**: `ORA_HASH(t.rowid, N - 1)`
     - **SQL Server**: `ABS(CHECKSUM(pk_cols)) % N`
     - **PostgreSQL**: `ABS(hashtext(CONCAT_WS('|', pk_cols))) % N`
     - **MySQL**: `ABS(CRC32(CONCAT_WS('|', pk_cols))) % N`
  2. Execute bucket queries `0..N-1` in parallel (**Spark JDBC** `partitionColumn`, or **Polars/DuckDB** concurrent workers reading `WHERE partition_bucket = k`).
  3. Drop the synthetic `partition_bucket` column before committing to `raw` Iceberg.
- **Guardrail**: Cap `N` at `4–16` partitions because the engine executes `N` concurrent filtered scans against the source DB.

---

## 4. Very Large Tables & Multi-Year Backfills (Phase 1 vs. Phase 2)

- **Phase 1 Default (Used for ~90% of huge tables):**
  - **Date-Partitioned Tables**: Split backfills into **Airflow daily/monthly runs (`date_chunking`)**, each committing atomically to `raw` Iceberg via dynamic partition overwrite (`days(date_col)`). Airflow natively tracks succeeded vs. failed dates for 1-click retries.
  - **CDC-Enabled Huge Tables**: Use **Debezium initial snapshot** instead of repeated JDBC full pulls.
- **Phase 2 *(Deferred — see ADR-007)*:** If a `500M+` row table has **no usable date column** and cannot complete in a single `EXACT_BOUNDARY`/`HASH_MODULO` window, add a Postgres `extraction_chunks` manifest (`_chunk_id` + Iceberg WAP branch) for multi-night pause/resume.

---

## 5. Source DB Protection, Type Mapping & Casting Rules
1. **Read Replica Routing**: Prefer standby / Data Guard replicas over primary OLTP nodes.
2. **Pool & Fetch Caps**: Default `fetch_size: 10000`, cap concurrent JDBC/ADBC partitions per source pool (`8–16`).
3. **Snapshot / Isolation Options**: Support Oracle `AS OF SCN`, MSSQL `READ UNCOMMITTED`, and Postgres `REPEATABLE READ` read-only transactions.
4. **Canonical Source → Iceberg Type Mapping & Casting**:
   - **Auto-Discovery**: Go Control Plane inspects `ALL_TAB_COLUMNS` (Oracle) / `information_schema.columns` (Postgres/MSSQL/MySQL) and auto-populates each column's `source_type` → canonical **Iceberg `target_type`** (`string`, `int`, `bigint`, `float`, `double`, `decimal(p,s)`, `boolean`, `date`, `timestamp`, `binary`).
   - **Financial Precision Rule**: Never auto-map `NUMBER(p,s)` or `DECIMAL(p,s)` (`p <= 38`) to `double`/`float`—preserve exact `decimal(p,s)` to avoid floating-point rounding drift in banking amounts and `diff_hash`. Unbounded Oracle `NUMBER` defaults to `decimal(38,10)` or `string` unless explicitly overridden.
   - **Developer Override (`cast_expression` & `target_type`)**:
     - If `cast_expression` is specified, apply it at source SQL projection (`{cast_expression} AS {target_name}`).
     - Before writing **`raw` Iceberg**, the compute engine enforces an explicit cast to every column's declared Iceberg `target_type` (guaranteeing consistent schemas across Spark, DuckDB, and Polars).

---

## 6. Declarative Config Contract (`source` block)

```yaml
schedule:
  cron: "0 2 * * *"                  # T-1 daily or "*/40 * * * *" micro-batch

source:
  type: jdbc
  engine: auto                       # auto | spark_jdbc | polars_adbc | duckdb
  connection_ref: openbao://secret/data/prod/connections/core_oracle
  dialect: oracle                    # oracle | mssql | postgres | mysql
  schema: T24
  table: STMT_ENTRY
  columns:                           # Auto-populated by Control Plane schema browser; overridable
    - { source: ENTRY_ID, target: entry_id, source_type: VARCHAR2, target_type: string }
    - { source: AMOUNT, target: amount, source_type: NUMBER(18,2), target_type: "decimal(18,2)" }
    - { source: LAST_MODIFIED_DATE, target: last_modified_date, source_type: DATE, target_type: timestamp, cast_expression: "CAST(LAST_MODIFIED_DATE AS TIMESTAMP)" }
  extraction:
    mode: INCREMENTAL                # FULL | INCREMENTAL
    tracking_column: LAST_MODIFIED_DATE
    lookback_minutes: 60             # Bounded overlap buffer
    custom_sql: null
  slicing:
    strategy: EXACT_BOUNDARY         # DIRECT | EXACT_BOUNDARY | HASH_MODULO
    pk_columns: ["ENTRY_ID"]
    target_partitions: 16            # Capped 16-64 for EXACT_BOUNDARY, 4-16 for HASH_MODULO
    max_concurrency: 8               # Set to 1 if DBA forbids parallel connections
    fetch_size: 10000
  landing:
    format: parquet
    codec: snappy
    ttl_days: 7
  raw:
    catalog: polaris
    namespace: prod.raw
    table: stmt_entry
    codec: zstd
    write_mode: overwrite_partition
```
