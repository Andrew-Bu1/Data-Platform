# Implementation Roadmap (M1–M12)

This roadmap defines the build plan for **Data-Platform** with an **80/20 feature-first sequence**:

1. **Core Batch First (M1–M5)**: Build `extract -> load -> stage` on **Polars (`ConnectorX` / `ADBC`) + `PyIceberg`** first (use Polars or Spark JDBC directly per ADR-003), then add Airflow, Spark + Java Crypto UDF, `dbt` (`dbt-duckdb`/`dbt-spark`/`dbt-starrocks`), and StarRocks.
2. **Governance Early (M6)**: Wire Keycloak, OPA, OpenLineage, and Prometheus/OpenCost *before* opening up real-time streams, external Data APIs, and the Control Plane UI.
3. **Real-Time, T24, Delivery & Portal (M7–M10)**: Cover CDC/Flink + T24 parsing, Data API/Outflow/Kafka app events/Feast, Go Control Plane + React UI, and Archive/DR.
4. **Selectable Techniques per Step (M11)**: Avoid locking any stage to one fixed approach. Design clean strategy interfaces early (M3–M10) with 1–2 MVP options, then dedicate **M11** to expanding each step's technique menu across **GB → TB → PB** (100M+ users) workloads.
5. **Edge-Case Hardening Last (M12)**: Keep M2–M11 focused on getting core features and multi-technique paths working end-to-end; defer advanced edge-case guards (circuit breakers, row-level quarantine, compliance erasure, etc.) to M12.
6. **Just-in-Time Contracts**: Keep **M1** contracts minimal right now and extend `apps/engine` schemas only in the milestone that implements each feature.

---

## Status Overview

| Milestone | Focus | Status |
| :--- | :--- | :--- |
| **M1** | Minimal Declarative Contracts & Validator CLI | **Done** |
| **M2** | Kubernetes Lakehouse Stack (`OpenBao`, `RustFS`, `Polaris`) & Canonical `crypto` | **Done** |
| **M3** | Batch Engine MVP (`extract -> load -> stage` on Polars / PyIceberg) | **In Progress** |
| **M4** | Airflow Factory, Working-Day Calendar & Spark Cluster Scale-Out (`libs/crypto-java`) | Planned |
| **M5** | Curated Layer (`dbt`), Multi-Horizon Rollups (`1d -> 6m`), StarRocks & BI | Planned |
| **M6** | Governance Core (`Keycloak`, `OPA`, `OpenLineage`, `Prometheus`, `OpenCost`) | Planned |
| **M7** | Real-Time CDC, T24 Batch/Cutoff & Stateful Streaming (`Kafka Connect` + `Flink`) | Planned |
| **M8** | Data Delivery, Kafka App Notifications, Outflow & ML Serving (`Data API` + `Feast`) | Planned |
| **M9** | Control Plane & Visual Studio (`apps/api` Go + Validator Sidecar + `apps/web` React) | Planned |
| **M10** | Archive Flow (WORM/DLQ), Backup & Disaster Recovery (DR) | Planned |
| **M11** | Multi-Technique Expansion per Stage (GB → TB → PB Scale & Escape Hatches) | Planned |
| **M12** | Production Hardening & Enterprise Edge Cases *(after all core features work)* | Planned |

---

## M1 — Minimal Declarative Contracts & Validator CLI *(Done)*
- **Deliverables**: `apps/engine/src/engine/models/` (`common.py`, `source.py`, `target.py`, `pipeline.py`), `cli.py` (`engine validate`), and `tests/test_contracts.py` (`13/13` passed).
- **Rule**: Do not bloat M1 models upfront; extend schemas incrementally per milestone.

---

## M2 — Kubernetes Lakehouse Stack & Security Core *(Done)*
- **Scope**: Kubernetes core stack (`OpenBao`, `RustFS`, `Postgres`, `Polaris`), secret resolution, and **one canonical** deterministic AES-256-GCM encryption/masking core.
- **Deliverables**:
  - Local `kind` Kubernetes manifests, Helm values, and idempotent bootstrap under `infra/`:
    - `infra/helm/postgres/values-dev.yaml` (CNPG `pg-cluster` with `polaris` DB) & `infra/helm/rustfs/values-dev.yaml` (standalone RustFS + `lakehouse-landing`, `lakehouse-warehouse`, `lakehouse-archive` buckets) — *Done*
    - `infra/helm/openbao/values-dev.yaml` (OpenBao KV v2 + Kubernetes Auth `engine-worker` role & dev PII/storage secrets) — *Done*
    - `infra/helm/polaris/values-dev.yaml` (Apache Polaris `1.9.0` Helm chart + `polaris` catalog) — *Done*
    - `infra/scripts/bootstrap-dev.sh` & `infra/README.md` — *Done*
  - `apps/engine/src/engine/core/secrets.py` (`OpenBaoSecretProvider` with K8s ServiceAccount JWT auth + `401/403` token refresh) — *Done*
  - `apps/engine/src/engine/core/crypto.py` (`DeterministicCrypto` with keyed `HMAC-SHA256` 12-byte IV, `mask_pii`, additive `apply_pii_to_cols`) — *Done*
  - `apps/engine/tests/resources/crypto/crypto-vectors.json` (golden test vectors shared by Python in M2 and Java in M4/M7) — *Done*
  - `apps/engine/tests/test_secrets.py` and `apps/engine/tests/test_crypto.py` — *Done*
- **Design Standard**: Uses one canonical keyed `HMAC-SHA256` IV layout for deterministic AES-256-GCM encryption across Python and Java engines.
- **Exit Criteria**: Secret & crypto tests pass against `crypto-vectors.json` (`37/37` passed); `kind-dataplatform` verifies OpenBao K8s SA JWT auth + Polaris `/q/health/ready` (`UP`) and `polaris` catalog REST config.

---

## M3 — Batch Engine MVP (`extract -> load -> stage` on Polars / PyIceberg)
- **Scope**: First full vertical batch slice (`Source -> Landing Parquet -> Raw Iceberg -> Staging Iceberg`) with zero Spark/Airflow overhead and **no custom Rust ODBC dependency** (uses **Polars (`ConnectorX`) + `PyIceberg`** uniformly across `extract`, `load`, and `stage`).
- **Deliverables**:
  - `apps/engine/src/engine/core/storage.py`: Unified RustFS `s3fs` + Polaris `PyIceberg` catalog factory
  - `apps/engine/src/engine/compute/`: Swappable `ComputeEngine` protocol (`base.py`, `__init__.py`), `PolarsComputeEngine` (`polars.py`, M3), and `SparkComputeEngine` stub (`spark.py`, M4) driven by `cfg.compute.engine`
  - `apps/engine/src/engine/flows/`: Pure step entrypoints (`extract.py`, `load.py`, `stage.py`):
    - `extract`: Polars `ConnectorX` for `FULL` & bounded `INCREMENTAL` (`DIRECT`, `EXACT_BOUNDARY`, `HASH_MODULO`) across all 4 DBMS dialects; `httpx` OAuth2 `client_credentials` + pagination + `429`/`5xx` backoff for `rest_api`; `Paramiko` + `.gpg`/RSA-OAEP/`.zip`/`.gz` decrypt for `sftp`; in-flight PII encrypt/mask -> Landing Parquet + `_manifest.json`
    - `load`: Landing Parquet -> Polars column sanitize, strict `DECIMAL(p,s)` & type cast, UTC timestamps, PK dedup -> **Raw Iceberg** via Polaris (`PyIceberg` `append`, `overwrite_partition`, `merge`) + `ingestion_file_log`
    - `stage`: Raw -> **Staging Iceberg** via Polars joins (`anti`/`inner`) + `PyIceberg` (`append`/`__fa`, `upsert`/`__fu`, `scd2`/`__s2`, `single_snapshot`/`__snp`, `multi_snapshot`/`__mnp`, `scd4`/`__s4m`+`__s4h`, `diff_hash`, `tf_*` audit cols, `delete_policy`, `wap_enabled`)
  - CLI subcommands in `apps/engine/src/engine/cli.py`: `engine extract`, `engine load`, `engine stage`
- **Design Standard**: Structure `extract`, `load`, and `stage` around pluggable strategy registries (`SlicingStrategy`, `WriteMode`, `StagingPattern`, `PartitionSpec` with configurable `bucket_count`) rather than hardcoded single-technique paths; column-level in-flight encryption avoids whole-file `.parquet.encrypted` wrappers, enforces strict TLS verification, and uses atomic Iceberg `INSERT OVERWRITE` for `__snp` tables.
- **Exit Criteria**: Local integration test runs `extract -> load -> stage` on sample DB/API/SFTP sources into local RustFS + Polaris Iceberg tables.

---

## M4 — Airflow Factory, Working-Day Calendar & Spark Scale-Out
- **Scope**: Single production orchestrator + distributed Spark execution for `10M+` row tables & `CLOB`/`BLOB`.
- **Deliverables**:
  - `airflow/dags/declarative_factory.py` (reads `airflow/configs/declarative/**/*.yaml` from `git-sync`, builds `[checksource] -> extract -> load -> [stage] -> Asset`, zero DB queries in `DagBag`)
  - `airflow/dags/custom/` + `pipeline.meta.yaml` (Mode B `CustomPythonPipeline` per ADR-005)
  - CheckSource sensors (`table_log` with `<900` `IN` batching, `api`, `flag_file`, `Dataset`/`Asset`) + **Working-Day Calendar Service & `WorkingDayTimetable`** (central Postgres `working_day_calendar` synced from `t24_holiday__snp` / `way4_date__mnp` for `EOM` payroll, `last_working_day`, and SBV/T24/WAY4 holidays)
  - `libs/crypto-java/` (shared Java AES-256-GCM + masking verified against `apps/engine/tests/resources/crypto/crypto-vectors.json`, packaged as a **Spark Java UDF** for distributed encryption without Python row UDF overhead)
  - Spark cluster-mode runner (`EXACT_BOUNDARY`, `HASH_MODULO` Oracle `ORA_HASH`, heavy Spark `scd2`/`scd4`) + `MaintenancePolicy` jobs (`rewrite_data_files`, `expire_snapshots`, `remove_orphan_files`)
  - *(Phase 2 only if needed per ADR-007)*: `extraction_chunks` checkpoint table for `500M+` non-date-partitioned tables
- **Contract Extensions**: `metadata.{env,cost_center}`, `schedule.{sla_minutes,calendar_rule}`, `compute.profile`, `CustomPythonPipeline`, `MaintenancePolicy`.
- **Exit Criteria**: Airflow factory schedules and runs DuckDB pods and cluster-mode Spark jobs with working-day gating; Java UDF matches `crypto-vectors.json`.

---

## M5 — Curated Layer (`dbt`), Multi-Horizon Rollups, StarRocks & BI
- **Scope**: Business domain modeling, daily-to-6-month rollups, OLAP serving, and BI tools.
- **Deliverables**:
  - `dbt/` models: `dbt-duckdb`/`dbt-spark` for Polaris `curated`, `dbt-starrocks` for `mart` rollups & **dbt MetricFlow** semantic layer, `dbt test` quality gates, and **incremental rollup pyramid** (`daily -> monthly -> quarterly -> 6-month` rolling interest/income models reading partitioned Iceberg)
  - **StarRocks** FE + CN cluster, Polaris external Iceberg catalog, Tier-2 runtime masking policies/secure views, and scheduled async mview refresh
  - **Apache Superset** & **CloudBeaver** wired via **Keycloak OIDC** (per-user identity)
- **Contract Extensions**: `sinks` (`dbt`, `starrocks`) and `quality` blocks.
- **Exit Criteria**: `dbt` transforms `staging -> curated -> mart` (including a daily-to-6-month rollup); Superset/CloudBeaver query `mart`.

---

## M6 — Governance Core (`Keycloak`, `OPA`, `OpenLineage`, `Observability`)
- **Scope**: Enforce AuthN/AuthZ, automated lineage, and operational observability *before* streaming, external Data APIs, and self-service UI go live.
- **Deliverables**:
  - **Keycloak OIDC + OPA** policy bundle + Go Policy Reconciler syncing grants to Polaris and StarRocks
  - **OpenLineage** HTTP collector in Postgres wired into Airflow, Spark, and dbt (`polaris://`, `starrocks://`)
  - **Prometheus + Grafana + Alertmanager + OpenTelemetry + OpenCost** (`domain`, `pipeline_id`, `cost_center`, `env` labels)
- **Exit Criteria**: Lineage graph connects `source -> staging -> dbt -> StarRocks`; unauthorized decrypt/backfill/vacuum actions are denied by OPA and audited.

---

## M7 — Real-Time CDC, T24 Migration & Stateful Streaming (`Kafka Connect` + `Flink`)
- **Scope**: Real-time CDC ingestion, T24 core banking batch/cutoff migration, and continuous stateful Flink streams.
- **Deliverables**:
  - **CDC Path A/C (`streaming/kafka-connect/`)**: Strimzi CRDs + Schema Registry (`BACKWARD`) + OpenBao secrets + `EncryptionTransform` (OpenBao + tombstone guard) and `TombstoneToDelete` SMTs → StarRocks `ods` & `landing/kafka/`
  - **T24 Batch & Hourly Cutoff (Mode B)**: `merge_raw_full` & T24 parser (Latin-1 BLOB, `þ`/`ý`/`ü` & `EF A3 BE/BD/BC` delimiters, Master `S`/Detail `M`, hourly `[last_cutoff, current_cutoff]`) + GitOps VOC config
  - **Apache Flink (`streaming/flink/`)**: Mode A declarative `StreamingPipeline` YAML (Flink SQL `ROW_NUMBER` dedup, temporal JDBC lookup, RocksDB TTL, `upsert-kafka`/Iceberg/StarRocks sinks) + Mode B `CustomFlinkJob` Java JAR escape hatch (`pipeline.meta.yaml` sidecar for byte-level T24 `_MST`/`_DTL` parser, RocksDB `ListState` tombstone reconciliation, custom CEP), `join-stream` stateful joins, VOC listener/autoscaler (`parser-manager`), real-time domain rules (e.g. instant salary-credit event), direct `Flink -> Polaris Iceberg` sink + `*.dlq`, and OpenLineage Flink integration
- **Exit Criteria**: CDC changes land sub-minute in StarRocks `ods` and `staging` via `landing/`; T24 batch/cutoff and Flink T24 parser/join jobs recover cleanly from checkpoints.

---

## M8 — Data Delivery, Kafka App Notifications, Outflow & `Feast`
- **Scope**: All downstream serving APIs, outbound Kafka app-notification events, reverse ETL, partner file exchange, and ML features.
- **Deliverables**:
  - **`apps/data-api` (FastAPI)**: Keycloak JWT + OPA row/column RBAC & authorized unmasking + Postgres `api_request_logs` audit (`/v1/query/online`, `/v1/query/historical`, `/v1/data-requests` async queue → RustFS)
  - **`engine outflow`**:
    - **Kafka Pub/Sub & App Notifications**: versioned event envelope (`event_id`, `event_type`, `cif`, `occurred_at`, `idempotency_key`, `payload`, `traceparent`) for month-end payroll, 6-month interest, and real-time insight events consumed by App/Notification services
    - **Inbound Kafka-to-Airflow Trigger Bridge**: starts calculation DAGs on upstream app/core events
    - **`sftp_out`**, **`jdbc`**, and **`rest_api` Reverse ETL**
  - **Feast Feature Store**: Iceberg `curated`/`__s4h` Offline Store + scheduled materialization to Online Store (Redis/StarRocks/Postgres)
- **Contract Extensions**: `outflow` targets and `checksource.method: kafka_event`.
- **Exit Criteria**: Online API, async export, outbound Kafka events, `sftp_out`, Reverse ETL, and Feast feature lookup run end-to-end under OPA enforcement.

---

## M9 — Control Plane & Visual Studio (`apps/api` Go + `apps/web` React)
- **Scope**: Self-service engineering UI and GitOps PR automation.
- **Deliverables**:
  - **Python Validator Sidecar** in `apps/engine` (`POST /validate` + `engine export-schemas`)
  - **`apps/api` (Go)**: project/pipeline scaffolding, **Keycloak OIDC + OPA** auth, OpenBao connection tester, JSON-to-YAML compiler, and Git branch/PR creation
  - **`apps/web` (React + `@xyflow/react`)**: unified Visual Designer, extraction/run status, OpenLineage catalog/impact graph, and FinOps views
  - **CI & ArgoCD**: `engine validate` + `dbt parse` + Airflow DagBag PR gates, Airflow `git-sync`, ArgoCD sync waves (`dev -> staging -> prod`)
  - **Contract Harmonization**: reconcile remaining YAML aliases (`schema`, `primary_key`, per-column `security.pii_columns`, extended `rest_api`/`sftp` options)
- **Exit Criteria**: Saving a pipeline in React validates via Go + Validator Sidecar, opens a Git PR passing CI, and syncs to Airflow on merge.

---

## M10 — Archive Flow, Backup & Disaster Recovery (DR)
- **Scope**: Immutable compliance archival, StarRocks cold partition unload, and automated backup/restore verification.
- **Deliverables**:
  - `ArchiveConfig` for WORM Object Lock raw drops, Kafka `*.dlq` archiver (`s3://lakehouse-archive/`), StarRocks partition unload/archive, and retired-system Iceberg snapshots
  - Automated **OpenBao** Raft snapshots + seal key escrow, `pgBackRest` WAL archiving (Polaris/Airflow/Keycloak/Control Plane DBs), **RustFS** cross-site replication, **StarRocks** `BACKUP SNAPSHOT` runbook, and missed-backup alerts
- **Exit Criteria**: Verified DR restore drill recovers OpenBao keys, Polaris catalog, and Lakehouse queryability into a clean environment within RPO/RTO targets.

---

## M11 — Multi-Technique Expansion per Stage (GB → TB → PB Scale & Escape Hatches)
- **Scope**: Expand each pipeline step from its single MVP path into a selectable multi-technique toolkit (2–4 proven options per stage + governed Mode B escape hatches) so the platform adapts smoothly from **GB** tables to **TB/PB** ecosystems (`90M+` users).
- **Deliverables**:
  - **Extract Options**: Oracle `ALL_TAB_PARTITIONS` native-partition slicing (`NATIVE_PARTITION`), optional `rust_odbc` (ODPI-C / ODBC) extractor fallback for legacy on-prem drivers unsupported by ConnectorX/JDBC, async/bulk API paginators & `.enc`/`.parquet.bin` file handlers, and runtime `compute.engine: auto` volume/byte-size routing (`Polars` ↔ `Spark` ↔ `CDC`).
  - **Load & Stage Layout Options**: Configurable Iceberg `bucket(N, logical_id)` scaling (`16` for GB → `64/128/256` for 90M-user `MERGE INTO` / `__s4m`), Iceberg `sort_order` compaction (`rewrite_data_files(strategy => 'sort')`) + Bloom filters, cross-table `reference`/`xref` filtering, `TAG` backdate rollback (`set_current_snapshot`) before ordered replay, and optional `direct_raw_bypass` policy for extreme edge cases.
  - **Transform, Quality & Maintenance Options**: `dbt-duckdb` ↔ `dbt-spark` ↔ `dbt-starrocks` tiering, spill-safe `MEMORY_AND_DISK` `.subtract()` key reconciliation, `.files` small-file telemetry auditing, and `30d` rolling frequency anomaly checks.
  - **Streaming Options**: Full Mode A declarative `StreamingPipeline` (Kafka Connect SMT library + Flink SQL joins/lookups) paired with Mode B Java Flink `DataStream`/`KeyedProcessFunction` templates + offline `xxh3_64` savepoint bootstrapper.
  - **Serve & Outflow Options**: Hot/Cold StarRocks + Polaris Iceberg tiered query router (`INSERT INTO FILES` paged Parquet exports for deep multi-year queries), StarRocks multi-warehouse CN auto-scaling + Resource Group isolation (`rg_etl` vs `rg_api_viewer`), and multi-threaded on-prem outflow (`oracledb` thick-mode / `rewriteBatchedStatements` batching).
  - **Orchestration Options**: Cross-calendar dependency dilation (`T24Point` / `Way4Point` / `DynamicRange`) over `working_day_calendar` + deterministic K8s Spark job deduplication (`on_kill` cleanup & `WAIT` re-attach).
- **Exit Criteria**: Benchmark suite validates automatic/declarative technique selection across GB (`Polars`/`DuckDB`), TB (`Spark`), and 90M-user PB (`__s4m`/`__s4h` + Hot/Cold StarRocks/Iceberg + Flink) workloads.

---

## M12 — Production Hardening & Enterprise Edge Cases *(After All Core Features Work)*
- **Scope**: Advanced resilience, data-correctness edge cases, and regulatory/self-service refinements once M1–M11 are operational.
- **Deliverables**:
  - **Batch & Staging Resilience**: `max_delete_ratio` mass-delete circuit breaker on `FULL` `__s2`/`__s4` dumps, `tf_sourcing_at` merge monotonicity guard, Oracle `""` vs `NULL` & length-prefixed `logical_id`/`diff_hash` canonicalization, and row-level `_quarantine/` splitting
  - **Operational & Streaming Edge Cases**: Automated cross-DAG Backdate Cascade, Iceberg schema-evolution tag re-tagging, Iceberg ↔ StarRocks DDL drift sync, and Flink HA Zookeeper/checkpoint recovery drills
  - **Financial, Notification & Governance Hardening**: cross-layer `COUNT`/`SUM(DECIMAL)` control-total recon gates + OPA/maker-checker approval, outbound Kafka outbox deduplication + `silent_backfill` + quiet-hours metadata, atomic `sftp_out` `*.tmp` → `rename`, statistical drift profiling alerts, zero-copy Polaris Iceberg dev branching, and OPA-governed compliance erasure / crypto-shredding
- **Exit Criteria**: Chaos/edge-case test suite verifies truncated-extract circuit breaking, out-of-order replay safety, silent backfill suppression, backdate cascade, and governed erasure.
