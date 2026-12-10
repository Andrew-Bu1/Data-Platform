# Batch Integration — REST API & SFTP Ingestion Spec

Like all batch sources in the platform (ADR-004), **REST APIs** and **SFTP drops** write into **RustFS `landing/`** as an ephemeral, TTL-bound buffer (`7d`–`14d`), with PII encrypted/masked in-flight before the unified `load` step commits typed tables into **`raw` Iceberg**.

---

## 1. REST API Ingestion (`type: rest_api`)

### Flow
`Source API (OAuth2 / API Key)` → `Python/Polars Extractor` → `RustFS landing (raw JSONL/Parquet)` → `DuckDB / Spark` → `polaris.{env}.raw.{domain}_{entity}`

### Key Capabilities
1. **Authentication (via OpenBao)**:
   - OAuth2 `client_credentials` token caching & auto-refresh
   - Bearer / API-Key / mTLS client certificates stored in OpenBao
2. **Pagination Strategies**:
   - `page_number` (`page`, `page_size`)
   - `cursor` / `next_token` (`next_page_url` / JSONPath token)
   - `time_window` (splits `[start_ts, end_ts]` into hourly/minute slices)
3. **Resilience & Rate Limiting**:
   - Exponential backoff with jitter on HTTP `429` / `502` / `503`
   - Per-page checkpointing to `landing` so partial failures resume without re-fetching completed pages
4. **Schema Enforcement**:
   - Polars / Pydantic validates required fields and normalizes nested JSON before Iceberg commit.

---

## 2. SFTP File Ingestion (`type: sftp`)

### Flow
`Partner SFTP Server` → `Airflow SFTP Sensor / Schedule` → `Paramiko Downloader + Decryptor` → `RustFS landing` → `DuckDB / Spark` → `polaris.{env}.raw.{domain}_{entity}`

### Key Capabilities
1. **File Discovery & Idempotency**:
   - Tracks `(remote_path, file_size, mtime, sha256)` in Control Plane Postgres (`ingestion_file_log`) so duplicate files are skipped and modified files trigger controlled reprocessing.
2. **Decryption & Compression**:
   - Supports `.gpg` / `RSA-OAEP + AES-256` envelope decryption (private keys fetched at runtime from **OpenBao**) and `.zip` / `.gz` extraction.
3. **Quarantine / Dead-Letter**:
   - Malformed CSV/XML/JSON files that fail schema validation are moved to `s3://lakehouse-landing/_quarantine/{domain}/{source}/` and trigger a Prometheus/Alertmanager notification.
4. **Landing Lifecycle**:
   - RustFS bucket lifecycle rule automatically expires raw files after `landing.ttl_days` (default `14` days; longer only if copied to `archive`).
