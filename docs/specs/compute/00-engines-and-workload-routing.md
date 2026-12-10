# Data Compute — Engines, Workload Routing & Execution Flow

## 1. Execution Engines & Responsibilities

| Engine | Role in Platform | Best Workload Fit |
|---|---|---|
| **Polars + `PyIceberg`** | Lightweight Batch Engine (M3) | Default zero-JVM engine for small/medium `extract -> load -> stage` (`ConnectorX`/`ADBC` across `postgres`, `mysql`, `oracle`, `mssql`, Arrow/Polars transforms, `PyIceberg` commits). |
| **DuckDB** | SQL Analytics & `dbt` Engine | `dbt` Iceberg SQL models (`dbt-duckdb` in M5 for `curated`), ad-hoc SQL queries over Polaris Iceberg, FastAPI file exports, and out-of-core SQL spill on local NVMe. |
| **Apache Spark** | Distributed Batch & Lakehouse Engine | Large RDBMS JDBC parallel slicing (`EXACT_BOUNDARY`, `HASH_MODULO`), heavy `SCD2`/`SCD4` `diff_hash` anti-joins, `dbt-spark`, and Iceberg maintenance (`rewrite_data_files`, `expire_snapshots`, `remove_orphan_files`). |
| **Apache Flink** | Streaming Engine | Continuous Debezium/Kafka processing, stateful stream-stream joins (RocksDB + state TTL), temporal lookup joins, and sub-minute Iceberg sinks. |
| **StarRocks (FE + CN/BE)** | MPP Query & Serving Engine | High-concurrency BI (`Superset`, `CloudBeaver`), low-latency `FastAPI` serving, real-time PK partial-column upserts (`ods`), and external Iceberg queries via Polaris. |

---

## 2. Batch Workload Routing Flow

```mermaid
flowchart TD
    Task["Batch Task Triggered"] --> Type{"Task Type?"}
    Type -->|Iceberg Maintenance / Vacuum| Spark["Apache Spark\n(Distributed Compaction & Vacuum)"]
    Type -->|RDBMS Extract / Staging / dbt| Size{"Volume & Complexity?\n(< 5M rows, < 5GB, no heavy skew)"}
    Size -->|Small / Medium| Duck["DuckDB / Polars + PyIceberg\n(Zero JVM Startup, Fast Execution)"]
    Size -->|Large / Parallel JDBC / Heavy Join| Spark
    Duck --> Pol["Commit via Apache Polaris REST Catalog"]
    Spark --> Pol
```

---

## 3. Write-Audit-Publish (WAP) Execution Flow

Used on critical `raw`, `staging` (`__s4` dual-table), and `curated` commits so consumers on `main` never observe partial or failed runs:

```mermaid
flowchart LR
    B["1. Target Isolated Iceberg Branch\n(wap_{run_id})"] --> W["2. Compute Engine Writes\n& Encrypts PII"]
    W --> Q{"3. Quality Gates\n(PK Unique, Not-Null, Row Count)"}
    Q -->|Pass| P["4. Atomic Fast-Forward\nPublish Branch -> main"]
    Q -->|Fail| Halt["Halt & Alert NOC\n(main stays untouched)"]
```

---

## 4. Infrastructure Placement & Portability (`On-Prem` ↔ `Cloud`)

| Concern | On-Premises | Cloud (EKS / GKE / AKS) |
|---|---|---|
| **Queueing & Isolation** | **YuniKorn / Kueue** queues (`tier-1` preempts `tier-2`); compute nodes tainted/isolated from `RustFS`/`StarRocks`/`Kafka`. | **Karpenter** routes Spark Drivers & Airflow workers to **On-Demand**; Executors to **Spot**. |
| **Local Scratch & Cache** | Local **NVMe `emptyDir`** for DuckDB spill, Spark shuffle, and StarRocks CN Data Cache. | Instance-store NVMe / EBS scratch for shuffle & StarRocks CN Data Cache. |
| **Storage Access** | Polaris REST Catalog + **RustFS** (credentials via OpenBao / STS). | Polaris REST Catalog + **S3/GCS/ADLS** (IRSA / Workload Identity). |
