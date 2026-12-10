# Batch Integration — Landing to Raw Iceberg Flow Spec

## 1. Purpose
Governs the unified **`load` step** for all batch sources (`RDBMS`, `REST API`, `SFTP`, and `Kafka Connect S3 Sink`): reading ephemeral files from **RustFS `landing/`**, validating/casting types, deduplicating keys, and committing into **`polaris.{env}.raw.{domain}_{entity}`** Apache Iceberg tables.

*(PII columns are already encrypted/masked in `extract` before touching `landing/`, so the `load` job never requires OpenBao PII decryption/encryption keys.)*

---

## 2. End-to-End Landing → Raw Flow

```mermaid
flowchart TD
    Land["RustFS Landing Prefix\n({source}/{db}/{schema}/{table}/year/month/day/[hour]/run_id/ + _manifest.json)"] --> Ledger["1. Marker & Ledger Check\nVerify _SUCCESS / _manifest.json\nCompare vs. ingestion_file_log; group into ~128MB Buckets"]
    Ledger --> Decode["2. Decode & Decrypt Envelope (SFTP only)\nGPG / RSA-OAEP (OpenBao key)\nLatin-1 -> UTF-8 / T24 unpack hook"]
    Decode --> Validate{"3. Schema, Sanitize & Cast\nSanitize column names, null-fill missing cols,\nenforce target Iceberg types"}

    Validate -->|Invalid / Corrupt| Quar["Move to _quarantine/\nEmit Alertmanager Notification"]
    Validate -->|Valid| Dedup["4. PK Dedup & Audit Columns\nKeep latest op_ts/offset per PK,\nattach tf_sourcing_at, tf_etl_at, _source_file"]

    Dedup --> WriteMode{"5. Raw Iceberg Write Mode"}
    WriteMode -->|CDC / API / Micro-Batch| Append["APPEND to Raw Iceberg\n(Preserves every I/U/D event)"]
    WriteMode -->|Dated Daily Batch (T-1)| Overwrite["INSERT OVERWRITE Partition\n(Idempotent per run_date)"]
    WriteMode -->|Deduplicated Raw Mirror| Merge["MERGE INTO Raw Iceberg by PK\n(e.g., T24 merge_raw_full)"]

    Append --> Commit["Commit Iceberg v2 Table (ZSTD Parquet)\nUpdate ingestion_file_log = DONE"]
    Overwrite --> Commit
    Merge --> Commit
```

---

## 3. Input Formats & Storage Codecs

### A. Supported Landing Input Formats
| Source | Landing Format & Codec | Notes |
|---|---|---|
| **Kafka Connect S3 Sink (CDC)** | **Parquet (`snappy` / `zstd`)** or **Avro (`snappy`)** | Produced with `TombstoneToDelete` (or Debezium `ExtractNewRecordState`) + `EncryptionTransform`. |
| **REST API Extractor** | **Parquet (`snappy`)** or **JSONL (`gzip` / `zstd`)** | Written page-by-page for resume safety. |
| **Partner SFTP** | **CSV / XML / JSON / Parquet** (`.gpg` / `.zip` / `.gz`) | Decrypted at ingest using OpenBao private keys; original optionally copied to WORM `archive/`. |

### B. Raw Iceberg Storage & Codec Standard
- **Table Format**: Apache Iceberg v2 managed by **Apache Polaris** on RustFS.
- **Data File Format & Compression Codec**:
  - **Parquet with `zstd` (Default for `raw`)**: ~25–35% smaller storage footprint than `snappy` with fast decompression on modern CPUs—ideal for raw history and high-volume tables.
  - **Parquet with `snappy`**: Optional for latency-sensitive `40m`/`1h` micro-batch tables where CPU write speed matters more than storage ratio.
- **Partitioning Standard in `raw`**:
  - Event/CDC/Time-sliced tables: `PARTITIONED BY (days(tf_sourcing_at))` (Iceberg hidden partitioning—no manual `year`/`month`/`day` columns required in queries).
  - Large mutable raw mirrors (`MERGE INTO`): `PARTITIONED BY (bucket(16, logical_id))` or `(days(tf_sourcing_at), bucket(16, logical_id))`.
- **Mandatory `raw` Audit Columns**:
  - `tf_sourcing_at` (`TIMESTAMP`) — Source commit/file timestamp
  - `tf_etl_at` (`TIMESTAMP`) — Lakehouse ingestion timestamp
  - `_source_file` (`STRING`) — Landing object key (for audit/lineage debugging)
  - `_op_type` (`STRING`, nullable) — `I` / `U` / `D` when fed by CDC

---

## 4. Schema Hardening, File Bucketing & Idempotency Rules
1. **File-Level Exactly-Once & `~128MB` File Bucketing**:
   - `ingestion_file_log` in Control Plane Postgres records `(pipeline_id, object_key, etag, status)`. Retrying only reprocesses `PENDING`/`FAILED` files.
   - Before reading tiny files (e.g., thousands of 20KB Kafka Connect/API drops), group keys into **~128MB processing buckets** (`calculate_file_buckets`) to avoid Spark/DuckDB task explosion.
2. **Column Sanitization & Missing-Column Null-Fill**:
   - Normalize source column names (lowercase + replace Iceberg/Spark-disallowed chars `[ ,;{}()\n\t=.]` with `_`).
   - If an incoming API/SFTP/JSON file omits an optional declared column, fill with typed `NULL` matching the target Iceberg schema rather than failing; fail fast on invalid type casts.
3. **PII Already Protected Before `landing/`**:
   - `extract` (and Kafka Connect `EncryptionTransform` SMT) encrypts/masks PII columns **before writing `landing/`** (`encrypt_inplace` or `encrypt_and_mask`), so neither `landing/` nor `raw` holds plaintext PII, and the `load` job never needs OpenBao PII keys.
4. **Run Isolation, Quarantine & TTL Cleanup**:
   - Every `extract` attempt writes to `{source}/{db}/{schema}/{table}/year=YYYY/month=MM/day=DD/[hour=HH/]run_id={run_id}/` and emits `_manifest.json` (`row_count`, `schema`, `_SUCCESS`) only on completion; `load` ignores incomplete directories.
   - **File-Level & Row-Level Quarantine**: Corrupt files or individual malformed rows (bad UTF-8, invalid JSON, out-of-range dates) are routed to `s3://lakehouse-landing/_quarantine/...` with error diagnostics and an Alertmanager alert—allowing valid records in the batch to proceed unless `strict_fail_on_corrupt: true` is set.
   - **UTC & Financial Precision**: Normalize `tf_sourcing_at` / `tf_etl_at` to **UTC (`timestamptz`)** and preserve declared `decimal(p,s)` types (never downgrading financial/rate columns to `float`/`double`).
   - RustFS bucket lifecycle rules expire `landing/` objects after `3d`–`7d` (RDBMS) or `7d`–`14d` (API/SFTP).
