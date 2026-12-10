# Batch Integration Layer — Overview

## 1. Purpose
Governs all scheduled and triggered batch ingestion into the Lakehouse (`landing` and `raw` Iceberg via Apache Polaris).

## 2. Unified Landing Policy (All Batch Sources)

Every batch source (`DBMS`, `REST API`, `SFTP`) follows **one uniform 2-step ingestion flow** (`Source → Landing → Raw`):

| Step | Target | Responsibilities |
|---|---|---|
| **1. `extract` (`Source → Landing`)** | `s3://lakehouse-landing/.../run_date=.../run_id=.../` | Reads source (sliced for DBMS, paginated for API, downloaded/decrypted for SFTP), applies **OpenBao PII encryption/masking** (`encrypt_inplace` / `encrypt_and_mask`), writes Parquet (`snappy`/`zstd`) + `_manifest.json` marker with **no Iceberg shuffle**. Expires in **`3d`–`7d`** (`14d` max for SFTP/API). |
| **2. `load` (`Landing → Raw`)** | `polaris.{env}.raw.{domain}_{entity}` | Tracks `run_id` / files in `ingestion_file_log`, sanitizes column names, casts Iceberg types, deduplicates keys, adds `tf_sourcing_at`, and commits to **Iceberg (`zstd`)**—without needing OpenBao PII keys. |

> [!NOTE]
> **Tradeoff Accepted (ADR-004):** Writing `landing/` adds `1x` ephemeral write/read I/O on RustFS, but eliminates dual code paths, disconnects OLTP databases fast without Iceberg shuffle risk, keeps OpenBao keys isolated to `extract`, and makes `landing → raw` replayable without re-querying sources.

## 3. Execution Engine Selection (RDBMS)

| Table Size / Complexity | Engine | Target Writer |
|---|---|---|
| **Small / Medium** (`< 5M rows` or `< 2 GB`, no heavy CLOBs) | **Polars + `ConnectorX`/`ADBC`** *(all 4 dialects: `postgres`/`mysql`/`oracle`/`mssql`)* | Polars + `PyIceberg` → Polaris + RustFS |
| **Large / Complex** (`>= 5M rows`, `CLOB/BLOB`, parallel slicing needed) | **Spark JDBC** (On-Demand Driver + Spot Executors) | Spark Iceberg Catalog (`polaris`) |

## 4. Mandatory Cross-Cutting Behavior
1. **Credentials**: Always resolved at runtime from **OpenBao** (`openbao://secret/data/{env}/connections/{id}`) — never stored in YAML or Airflow Variables.
2. **Observability**: Every extraction emits expected vs. extracted row counts (`expected_records`, `extracted_records`), OpenLineage `START`/`COMPLETE`/`FAIL` events, and Prometheus duration/throughput metrics.
3. **K8s Labels**: Pods carry `domain`, `pipeline_id`, `env`, `cost_center`, `engine` for **OpenCost** & **YuniKorn/Kueue** scheduling.
