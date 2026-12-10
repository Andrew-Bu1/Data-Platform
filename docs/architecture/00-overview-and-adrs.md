# Architecture Overview & Core Decision Records (ADRs)

This document captures the foundational Architecture Decision Records (ADRs) for **Data-Platform**, a unified, declarative, SQL-first, cloud-agnostic Lakehouse and data platform.

---

## ADR-001: Apache Polaris + RustFS as the Unified Lakehouse Catalog & Storage

- **Decision**: Standardize on **Apache Polaris** (Iceberg REST Catalog) backed by **RustFS** (S3-compatible object storage) for all Lakehouse tables (`raw`, `staging`, `curated`, `archive`).
- **Context**: Previously, catalog and storage were split across AWS Glue, S3, DynamoDB, and Redshift.
- **Rules**:
  1. All compute engines (**Spark, Flink, DuckDB, StarRocks**) must read and write Lakehouse tables via the **Polaris REST Catalog**—never via hardcoded object-store paths in business logic.
  2. Direct RustFS prefix access is restricted to the ephemeral `landing` zone, `archive` raw drops, and runtime artifacts (JARs, dbt `manifest.json`, logs).

---

## ADR-002: Apache Airflow as the Single Orchestrator

- **Decision**: Standardize on **Apache Airflow** (TaskFlow + Dataset/Asset-aware scheduling) as the sole workflow orchestrator, replacing the Airflow + Dagster + Prefect split.
- **Rules**:
  1. Airflow DAGs and YAML pipeline specs live in Git and are delivered to Airflow via **`git-sync`** (atomic commits, no database queries inside `DagBag` parsing).
  2. **ArgoCD** manages Kubernetes infrastructure, operators, Debezium/Kafka Connect CRDs, and platform services from Git—not runtime Airflow DAG execution.

---

## ADR-003: Compute & Extraction Engine Routing Policy (Polars vs. Spark vs. DuckDB vs. Flink)

- **Decision**: Standardize on **Polars (`ConnectorX` / `ADBC`) + `PyIceberg`** as the unified zero-JVM batch engine for small/medium `extract -> load -> stage` (`apps/engine`), **Spark** for large/complex extractions and heavy Iceberg maintenance, **DuckDB** for SQL-first `dbt-duckdb` (`curated`) and ad-hoc/export SQL, and **Flink** for continuous streaming.
- **Rules**:
  1. **Polars (`ConnectorX` / `ADBC` + `PyIceberg`)** *(default for M3 small/medium batch)*: Unified zero-JVM `extract` (`postgres`, `mysql`, `oracle`, `mssql` via `ConnectorX`, REST JSON flattening, SFTP), `load`, and `stage` (`anti`/`inner` joins + `diff_hash`), plus in-flight PII encryption with zero-copy Arrow handoff to Iceberg.
  2. **DuckDB** *(SQL-first `dbt` & exports)*: `dbt` Iceberg models (`dbt-duckdb` in M5 for `curated`), ad-hoc SQL queries over Polaris Iceberg, and FastAPI exports (M8).
  3. **Apache Spark**: Large RDBMS JDBC parallel extraction (10M+ rows, CLOB/BLOB, `ORA_HASH`/PK-hash slicing), heavy `SCD2`/`SCD4` `diff_hash` anti-joins, and Iceberg maintenance (`rewrite_data_files`, `expire_snapshots`, `remove_orphan_files`).
  4. **Apache Flink**: Continuous streaming ingestion, event-time stream-stream joins, and temporal lookup joins from Kafka/Debezium.

---

## ADR-004: Universal Ephemeral Landing Zone Policy

- **Decision**: Standardize on **one unified ingestion path** (`Source → Landing [RustFS Parquet, PII Encrypted/Masked] → Raw Iceberg → Staging Iceberg`) for all batch sources (`DBMS`, `REST API`, `SFTP`) and Kafka Connect S3 sinks—accepting modest ephemeral RustFS I/O in exchange for maximum OLTP protection, fault isolation, and a single codebase.
- **Rules**:
  1. **Extract (`Source → Landing`)**: Streams raw data (sliced for RDBMS), encrypts/masks PII in-flight (`encrypt_inplace` or `encrypt_and_mask` via OpenBao), writes standard Parquet to `landing/{source}/{schema}/{table}/run_date=.../run_id=.../` with a `_SUCCESS` / `_manifest.json` marker—zero Iceberg sort/shuffle while connected to OLTP DBs.
  2. **Load (`Landing → Raw`)**: Validates schema, sanitizes column names, casts types, deduplicates keys, and commits to **`raw` Iceberg** via Polaris (never needing OpenBao encryption keys).
  3. **TTL & Cost Control**: Enforce short RustFS lifecycle TTL on `landing/` (`3d`–`7d` for DBs, `7d`–`14d` for API/SFTP) to keep ephemeral storage overhead minimal.
  4. **Real-Time Streaming Path**: Debezium → Kafka still streams directly to **StarRocks `ods`** and **Flink** for sub-minute serving, while Kafka Connect S3 Sink lands CDC batches into `landing/` for Lakehouse `load → stage`. *(Tiny static lookup tables can optionally skip `landing` as a future Phase-2 optimization.)*

---

## ADR-005: Dual-Mode Pipeline Model (Low-Code YAML + Pro-Code Python Escape Hatch)

- **Decision**: Support both declarative YAML pipelines and direct Python pipelines under a shared governance contract.
- **Rules**:
  1. **Mode A (`DeclarativePipeline`)** *(~80% of workloads)*: Authored via React Visual Designer or Git YAML (`source → transform/pattern → lifecycle → sink`), strictly validated against JSON Schema before merge.
  2. **Mode B (`CustomPythonPipeline`)** *(~20% bespoke workloads)*: Complex parsing (e.g., T24 `FM/VM/SM`), custom stateful APIs, or specialized Flink/ML jobs import standard Python DAGs/modules directly into Git alongside a required `pipeline.meta.yaml` sidecar so OpenLineage, OPA, OpenBao, and OpenCost visibility remain intact.

---

## ADR-006: Cross-Cutting Security & Governance (OPA + OpenBao + OpenLineage)

- **Decision**: Enforce Zero-Trust policy, envelope/deterministic encryption, and automated lineage from Day 1.
- **Rules**:
  1. **OpenBao**: Stores all connection secrets and KMS/Transit keys. Supports deterministic-IV AES-256-GCM encryption for joinable PII columns (citizen ID, account number, phone).
  2. **Open Policy Agent (OPA)**: Governs both Control Plane actions (Go API, deployment promotion, backfill/vacuum approval) and Data Plane RBAC/ABAC & masking.
  3. **OpenLineage**: Every Airflow run, dbt run, Spark job, and custom Python pipeline emits dataset lineage events (`polaris://...`, `starrocks://...`, `kafka://...`).

---

## ADR-007: Huge-Table Backfills — Airflow Date-Chunking (Phase 1) vs. Checkpointed `extraction_chunks` (Phase 2)

- **Decision**: In Phase 1, handle very large backfills via **Airflow date-chunked runs** (or Debezium initial snapshots for CDC-enabled sources) combined with Spark JDBC slicing (`EXACT_BOUNDARY`, `HASH_MODULO`). Defer building a custom Postgres `extraction_chunks` state machine to **Phase 2**.
- **Rationale**: Most large banking tables are date-partitioned (`TXN_DATE`, `BOOKING_DATE`), where Airflow's native run/retry tracking + Iceberg partition overwrite already gives resumable backfills with zero custom state DB. A Postgres `extraction_chunks` manifest (`_chunk_id` + Iceberg WAP branch) is rarely needed and only warranted in Phase 2 if a `500M+` non-date-partitioned legacy table requires multi-night pause/resume.
