# Repositories & Compute — Staging Patterns & Relational Join Flows

## 1. Standard Technical Audit Columns (`tf_*`)

Every standardized table in `staging` carries platform audit metadata:

| Column | Semantics |
|---|---|
| `tf_created_at` | Validity start (`__s2`, `__s4`) or initial insert timestamp (`__fu`) |
| `tf_updated_at` | Expiration timestamp (`3000-01-01` when active in `__s2`) or last change timestamp (`__fu`) |
| `tf_record_status` | `1` = Active/Current, `0` = Expired/Deleted |
| `tf_etl_at` | Pipeline execution timestamp |
| `tf_sourcing_at` | Upstream source/extraction timestamp |
| `tf_partition_date` | Snapshot partition key (`__mnp`, `__s4h`) |
| `logical_id` | Deterministic concatenation/hash of sorted Primary Keys |
| `diff_hash` | 64-bit `xxhash64` of sorted non-PK business columns *(excluding CDC `op_type`)* |

---

## 2. Pattern Selection Decision Flow

```mermaid
flowchart TD
    Start["Raw -> Staging Design"] --> HasPK{"Has Primary Key?"}

    HasPK -->|No| NoPK{"Need Daily History?"}
    NoPK -->|No| SNP["__snp (Single Snapshot)\nAtomic INSERT OVERWRITE"]
    NoPK -->|Yes| MNP["__mnp (Multiple Snapshot)\nDaily Partition Overwrite"]

    HasPK -->|Yes| Immutable{"Append-Only Immutable Events?"}
    Immutable -->|Yes| FA["__fa (Fact Append)\nLEFT ANTI JOIN dedup + date partitions"]

    Immutable -->|No| Hist{"Need Historical Versions?"}
    Hist -->|No - Current State Only| FU["__fu (Fact Upsert)\nIn-place MERGE by PK + diff_hash"]
    Hist -->|Yes| Freq{"Update Frequency / Serving Need?"}

    Freq -->|T-1 Daily / Single Table Query| S2["__s2 (SCD Type 2)\nActive + Expired rows in 1 table"]
    Freq -->|40m/1h Micro-Batch, CDC,\nor Fast Current Lookups| S4["__s4 (SCD Type 4)\n__s4m (Current) + __s4h (Append History)"]
```

---

## 3. Initial Load vs. Incremental Relational Flows (Every Pattern)

Before any staging pattern runs, the engine:
1. Reads incoming slice from `raw` Iceberg (filtering to the new window / watermark / `run_date`).
2. **Deduplicates on PK** (keeping latest `tf_sourcing_at` / CDC offset) so bounded overlap windows never produce duplicate keys, and enforces `tf_sourcing_at` monotonicity on merges so out-of-order replays never overwrite newer active state.
3. **Canonicalizes & Hashes**: Normalizes `NULL` vs. empty string (handling Oracle `""` semantics), trailing whitespace, and `DECIMAL` scale, then computes length-prefixed `logical_id` and `xxhash64` `diff_hash` (excluding `op_type`).
4. **Timezone Standard**: Stores all `tf_*` audit columns in **UTC (`timestamptz`)** and derives `tf_partition_date` / `data_date` deterministically in `Asia/Ho_Chi_Minh`.
5. **Mass-Delete Circuit Breaker (`FULL` dumps)**: Aborts before `MERGE INTO` if detected deletes exceed `max_delete_ratio` (e.g., `> 5%`) or incoming row count drops precipitously vs. rolling baseline, protecting `__s2`/`__s4` from truncated upstream extracts unless explicitly overridden.
6. Encrypts Tier-1/staging PII columns in-place using **OpenBao** deterministic AES-256-GCM (already applied during `extract` for standard batch pipelines).

---

### Pattern 1: `__s2` (SCD Type 2 — Single-Table History)
- **Initial Load (`init_load`)**: No existing target read; set `tf_created_at = sourcing_ts`, `tf_updated_at = 3000-01-01`, `tf_record_status = 1`; write baseline table.
- **Incremental / CDC Flow (3-Way Relational Anti-Join & Hash-Diff)**:

```mermaid
flowchart TD
    In["Deduplicated Incoming Batch\n(with logical_id + diff_hash)"] --> ReadCur["Read Active Rows Only\n(target WHERE tf_record_status = 1)"]
    ReadCur --> Mode{"Source Mode?"}

    Mode -->|FULL Dump| FullDel["1. DELETES:\ncurrent LEFT ANTI JOIN incoming ON pk\n-> Set status=0, tf_updated_at=run_ts"]
    Mode -->|CDC Stream| CdcDel["1. DELETES:\ncurrent INNER JOIN incoming ON pk\nWHERE incoming.op_type = 'D'\n-> Set status=0, tf_updated_at=run_ts"]
    Mode -->|Incremental Watermark| NoDel["1. DELETES:\nSkipped (no delete signal);\nrely on periodic FULL recon if needed"]

    In --> Ins["2. INSERTS:\nincoming LEFT ANTI JOIN current ON pk\n(Exclude op_type='D')\n-> status=1, created=run_ts, updated=3000-01-01"]
    In --> Upd["3. UPDATES:\nincoming INNER JOIN current ON pk\nWHERE incoming.diff_hash != current.diff_hash\n-> Expire old (status=0, updated=run_ts)\n+ Insert new (status=1, created=run_ts, updated=3000-01-01)"]

    FullDel --> Merge["4. Atomic Iceberg MERGE INTO __s2\n(Match on pk + diff_hash + status=1 -> UPDATE;\nNOT MATCHED -> INSERT)"]
    CdcDel --> Merge
    NoDel --> Merge
    Ins --> Merge
    Upd --> Merge
```

- **Iceberg Partitioning**: `PARTITIONED BY (tf_record_status, bucket(16, logical_id))` so active queries (`tf_record_status = 1`) prune all expired historical files.

---

### Pattern 2: `__s4` (SCD Type 4 — Split Current `__s4m` + Append History `__s4h`)
Ideal for **`40m`/`1h` micro-batches, CDC, and high-concurrency lookups**, avoiding `__s2` Parquet rewrite amplification on historical rows:

- **Initial Load (`init_load`)**: Write baseline current rows to `__s4m`; append initial `op_type = 'I'` snapshot to `__s4h` (`tf_partition_date = run_date`).
- **Incremental / CDC Flow**:

```mermaid
flowchart TD
    In["Deduplicated Incoming Batch\n(with logical_id + diff_hash)"] --> Diff["Compare vs. __s4m (Current State)"]

    Diff --> Ins["1. INSERTS (incoming LEFT ANTI JOIN __s4m ON pk)\n-> __s4m: INSERT\n-> __s4h: APPEND (op_type='I')"]
    Diff --> Upd["2. UPDATES (incoming INNER JOIN __s4m ON pk\nWHERE incoming.diff_hash != __s4m.diff_hash)\n-> __s4m: UPDATE in-place\n-> __s4h: APPEND (op_type='U', prev_diff_hash)"]
    Diff --> Del["3. DELETES (CDC op='D' or FULL __s4m ANTI JOIN incoming)\n-> __s4m: DELETE (or soft_delete status=0)\n-> __s4h: APPEND (op_type='D')"]

    Ins --> Commit["Commit via WAP / Idempotent Partition Overwrite\n(__s4h partitioned by tf_partition_date)"]
    Upd --> Commit
    Del --> Commit
```

- **Intra-Window CDC History Option**: When fed by CDC (`40m`/`1h`), `__s4h` can either record **every intermediate state transition** from `raw` CDC logs (`I → U → U`) OR collapse to **net change per window** (`__s4m` diff).
- **Retry / Backfill Safety**: `__s4h` uses partition/run-scoped idempotent writes inside a WAP flow so retrying a failed run never duplicates history entries.

---

### Pattern 3: `__fa` (Fact Append — Immutable Events)
- **Initial Load**: Derive `days(tf_sourcing_at)` partition; append all rows.
- **Incremental Flow**:
  - **With `primary_key`:** Read existing PKs from the overlapping target date partition(s), run **`incoming LEFT ANTI JOIN existing_partition ON pk`**, and **`APPEND`** remaining new rows (safe for `40m`/`1h` micro-batches & overlap reruns).
  - **Without `primary_key` (`[]`):** Skip anti-join and execute **`INSERT OVERWRITE` on the `data_date` partition** (daily `T-1` idempotency without needing a unique ID).

---

### Pattern 4: `__fu` (Fact Upsert — Mutable Current State Only)
*(Whether the source is a full dump or an incremental delta is governed by `arrival_mode` rather than splitting `__fu` into separate table suffixes.)*

- **Initial Load**: Compute `logical_id` + `diff_hash`, set `tf_created_at = sourcing_ts`, `tf_updated_at = sourcing_ts`; write baseline.
- **Incremental / Full-Dump Flow**:
  1. **`incoming LEFT ANTI JOIN target ON pk`** → **Inserts** (`tf_created_at = run_ts`, `tf_updated_at = run_ts`).
  2. **`incoming INNER JOIN target ON pk`** → **Updates**:
     - Preserve original `target.tf_created_at`.
     - **Hash-Diff Rule (`diff_hash`)**: Update `tf_updated_at = run_ts` **only** when `incoming.diff_hash != target.diff_hash` (no-op re-dumps keep existing `tf_updated_at` and are skipped before `MERGE INTO`).
  3. Commit via single atomic Iceberg `MERGE INTO`.

---

### Pattern 5: `__snp` & `__mnp` (Snapshot Patterns & Idempotency Contract)
- **`__snp` (Single Snapshot)**: Used for reference tables without tracking columns/history. **Always execute as a single atomic Iceberg `INSERT OVERWRITE`** (never two-step `DELETE` + `INSERT`).
- **`__mnp` (Multiple Snapshot)**: Used for **PK-less tables** or **high-churn (>70%) daily EOD snapshots**. Executes atomic partition `INSERT OVERWRITE` on `tf_partition_date = data_date`.

#### Idempotency Acceptance Matrix for `__snp` & `__mnp`
| Dimension | Behavior | Platform Guardrail |
|---|---|---|
| **Write Retry Idempotency** *(re-running today's job)* | **Idempotent** | Atomic `INSERT OVERWRITE` (table for `__snp`, `tf_partition_date` for `__mnp`) prevents duplicate rows. |
| **Source Backfill Idempotency** *(re-running `T-N` from live OLTP)* | **NOT Idempotent** *(accepted tradeoff)* | Mark `FULL` (`1=1`) `__snp`/`__mnp` pipelines with `backfill_from_source: false` so UI/Airflow blocks blind `T-N` OLTP re-extraction; `raw → staging` replay remains deterministic while `raw` snapshot is retained. |
