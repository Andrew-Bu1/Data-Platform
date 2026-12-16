# Data Development — Visual Designer, Control Plane, GitOps & YAML Contracts

## 1. Purpose
Governs how data engineers author, validate, test, and deploy pipelines across environments (`dev` → `staging` → `prod`) using the **React UI**, **Go Control Plane**, **Git**, **CI**, and **ArgoCD**.

---

## 2. End-to-End Development & Deployment Flow

```mermaid
flowchart LR
    UI["React Visual Pipeline Designer\n& IDE (YAML / Python)"] --> Go["Go Control Plane\n- Connection Management (OpenBao)\n- JSON Schema Validation\n- Environment & Release Mgmt"]
    Go -->|Open PR / Commit| Git["GitOps Repository\n(Mode A YAMLs, Mode B Python,\ndbt SQL, MaintenancePolicy)"]

    Git --> CI["CI Quality Gates\n- JSON Schema & Pydantic\n- dbt parse + pytest\n- Airflow DagBag Import Test"]
    CI -->|Merge| Sync1["Airflow git-sync\n(Loads Mode A + Mode B DAGs)"]
    CI -->|Merge| Sync2["ArgoCD Sync\n(Infra Helm, Debezium CRDs,\nFlink & Platform Services)"]
```

### Core Capabilities
1. **Visual Pipeline Designer (React + `@xyflow/react`)**: Drag-and-drop canvas for Mode A pipelines (Source → Slicing → Staging Pattern `__s2`/`__s4`/`__fa`/`__fu` → PII Rules → dbt/StarRocks Sink → Lifecycle), compiling bidirectionally to Git YAML.
2. **Connection Management (Go + OpenBao)**: Tests JDBC/API/SFTP/Kafka/StarRocks connectivity and stores credentials strictly in **OpenBao** (`openbao://secret/data/{env}/connections/{id}`)—never in Postgres or Git.
3. **Environment & Deployment Management**: Promotes validated YAML/dbt/CRD bundles from `dev` → `staging` → `prod` via Git PRs and **ArgoCD** sync waves.

---

## 3. Dual-Mode Pipeline Model (80/20 Rule)

| Mode | Kind | When to Use | Artifact in Git |
|---|---|---|---|
| **Mode A (Declarative Batch)** *(~80%)* | `DeclarativePipeline` | Standard RDBMS/API/SFTP ingestion, `SCD2`/`SCD4`/`APPEND`/`UPSERT`, PII encryption, dbt, StarRocks sync | Pipeline YAML + SQL/dbt |
| **Mode A (Declarative Stream)** *(~80%)* | `StreamingPipeline` | Standard CDC dedup, stream-stream joins, temporal JDBC lookups, SQL rules → Iceberg / StarRocks / Kafka | Streaming YAML + Flink SQL |
| **Mode B (Python Escape Hatch)** *(~20%)* | `CustomPythonPipeline` | Bespoke batch parsing, complex multi-step APIs, custom Python/Spark ML jobs | Python DAG + mandatory `pipeline.meta.yaml` |
| **Mode B (Java Flink Escape Hatch)** *(~20%)* | `CustomFlinkJob` | Ad-hoc Java `DataStream`/`KeyedProcessFunction`, side-output splits, custom RocksDB state/timers, CEP | Java Flink JAR + mandatory `pipeline.meta.yaml` |
| **Platform Lifecycle** | `MaintenancePolicy` | Scheduled Iceberg compaction, snapshot/tag expiration, orphan vacuum, partition retention | Namespace/Zone Policy YAML |

---

## 4. Canonical YAML Contracts

### Mode A: `DeclarativePipeline`

```yaml
apiVersion: platform.data/v1
kind: DeclarativePipeline
metadata:
  id: core_customer_to_staging
  domain: retail_banking
  owner: team-core-data
  env: prod
  tags: [tier-1, pii, core-banking]
  cost_center: CC-1042

schedule:
  cron: "0 2 * * *"                  # Supports T-1 daily or "*/40 * * * *" micro-batch
  timezone: "Asia/Ho_Chi_Minh"
  sla_minutes: 60
  catchup: false

checksource:                         # Pre-flight upstream readiness gate (runs before extract)
  enabled: true
  type: table_log                    # api | table_log | flag_file | dataset
  connection_ref: openbao://secret/data/prod/connections/core_oracle
  query_or_endpoint: "SELECT status FROM BATCH_LOG WHERE bus_date = :data_date AND job = 'EOD_CLOSE'"
  expected_value: "SUCCESS"
  poke_interval_seconds: 60
  timeout_minutes: 120

compute:
  engine: spark                      # auto | duckdb | spark | flink
  profile: medium-spot

source:
  type: dbms                         # dbms | rest_api | sftp | kafka
  connection_ref: openbao://secret/data/prod/connections/core_oracle
  dialect: oracle
  schema: T24
  table: CUSTOMER
  columns:
    - { source: CUSTOMER_ID, target: customer_id, source_type: VARCHAR2, target_type: string }
    - { source: FULL_NAME, target: full_name, source_type: VARCHAR2, target_type: string }
    - { source: NATIONAL_ID, target: national_id, source_type: VARCHAR2, target_type: string }
    - { source: CREDIT_LIMIT, target: credit_limit, source_type: NUMBER(18,2), target_type: "decimal(18,2)" }
    - { source: UPDATED_AT, target: updated_at, source_type: DATE, target_type: timestamp }
  extraction:
    mode: FULL                       # FULL | INCREMENTAL
    tracking_column: UPDATED_AT
    lookback_minutes: 60
  slicing:
    strategy: EXACT_BOUNDARY         # DIRECT | EXACT_BOUNDARY | HASH_MODULO
    pk_columns: ["CUSTOMER_ID"]
    target_partitions: 16
    max_concurrency: 8

landing:                             # Unified ephemeral buffer (Parquet, PII already encrypted/masked)
  format: parquet
  codec: snappy
  ttl_days: 7

raw:                                 # Source-faithful Iceberg table (loaded from landing)
  catalog: polaris
  namespace: prod.raw
  table: core_customer
  codec: zstd                        # zstd (default) | snappy
  write_mode: overwrite_partition    # append | overwrite_partition | merge

staging:
  catalog: polaris
  namespace: prod.staging
  table: retail_customer
  pattern: scd4                      # append | upsert | scd2 | scd4 | single_snapshot | multi_snapshot
  primary_key: [customer_id]
  delete_policy: hard_delete         # ignore | soft_delete | hard_delete
  wap_enabled: false

security:
  pii_columns:
    - name: national_id
      mode: encrypt_and_mask         # encrypt_inplace | encrypt_and_mask (creates *_encrypted + *_masked)
      mart_exposure: masked_and_token
      key_ref: openbao://transit/keys/pii-customer
    - name: full_name
      mode: encrypt_inplace
      mart_exposure: runtime_mask
      key_ref: openbao://transit/keys/pii-customer

quality:
  fail_on_error: true
  checks:
    - not_null: [customer_id, diff_hash]
    - unique_pk_in: [main]
    - row_count_min: 1000

lifecycle:
  auto_expire:
    enabled: true
    older_than_days: 45
    retain_last: 3
    tag_retain_days: 60
  vacuum_orphans:
    enabled: true
    older_than_hours: 72
  compaction:
    enabled: true
    strategy: binpack
    target_file_size_mb: 256

sinks:
  - type: dbt                        # staging -> curated (Iceberg) -> mart (StarRocks) joins & models
    project: retail_domain
    layers:
      - target: curated              # dbt-duckdb / dbt-spark
        select: ["+int_customer_enriched", "+dim_customer"]
      - target: mart                 # dbt-starrocks
        select: ["+mart_customer_360"]
  - type: starrocks                  # Optional direct sync from __s4m / curated
    database: prod.ods_retail
    table: customer_current
    write_mode: partial_upsert
```

### Mode B: `CustomPythonPipeline` Sidecar (`pipeline.meta.yaml`)

```yaml
apiVersion: platform.data/v1
kind: CustomPythonPipeline
metadata:
  id: t24_clob_delimiter_parser
  domain: core_banking
  owner: team-t24
  env: prod
  cost_center: CC-1001

entrypoint:
  dag_file: dags/t24_clob_parser_dag.py
  dag_id: t24_clob_delimiter_parser
  python_requirements: requirements.txt

schedule:
  cron: "30 1 * * *"
  sla_minutes: 90

governance:
  secrets:
    - openbao://secret/data/prod/t24/vocab_db
  opa_policy: data.platform.core_banking
  inputs:
    - polaris://prod/raw/t24_customer_clob
  outputs:
    - polaris://prod/staging/t24_customer__s4m
    - polaris://prod/staging/t24_customer__s4h

lifecycle:
  inherit_zone_default: true
```

### Mode A (Streaming): `StreamingPipeline` (Flink SQL YAML)

```yaml
apiVersion: platform.data/v1
kind: StreamingPipeline
metadata:
  id: retail_txn_enrichment_stream
  domain: retail_banking
  owner: team-realtime-data
  env: prod
  cost_center: CC-1042

runtime:
  engine: flink
  state_backend: rocksdb
  state_ttl: 86400s
  checkpoint_interval_ms: 60000
  parallelism: 4

sources:
  - name: txn_events
    type: kafka
    topic: prod.cdc.core.stmt_entry
    format: avro-confluent
    primary_key: [rec_id]
    dedup_order_by: op_ts
    watermark_column: event_time
    watermark_delay: 5s
  - name: virtual_account_dim
    type: jdbc                       # Temporal lookup table (FOR SYSTEM_TIME AS OF)
    connection_ref: openbao://secret/data/prod/connections/core_oracle_ro
    table: PARM_VIRTUAL_ACCOUNT
    lookup_cache_ttl: 300s

security:
  pii_columns:
    - name: national_id
      mode: encrypt_and_mask
      key_ref: openbao://secret/data/prod/keys/pii-retail_banking

sql: |
  SELECT
    t.rec_id,
    t.account_number,
    v.virtual_acct_name,
    pii_encrypt(t.national_id) AS national_id,
    pii_mask(t.national_id)    AS national_id_masked,
    t.amount,
    t.op_ts
  FROM txn_events t
  LEFT JOIN virtual_account_dim FOR SYSTEM_TIME AS OF t.proc_time AS v
    ON t.account_number = v.account_number

sink:
  type: starrocks                    # starrocks | polaris_iceberg | upsert_kafka | kafka
  database: prod.ods_retail
  table: txn_enriched
  dlq_topic: prod.cdc.core.stmt_entry.dlq
```

### Mode B (Streaming Escape Hatch): `CustomFlinkJob` (`pipeline.meta.yaml`)

```yaml
apiVersion: platform.data/v1
kind: CustomFlinkJob
metadata:
  id: nested_payload_lifecycle_splitter
  domain: retail_banking
  owner: team-realtime-data
  env: prod
  cost_center: CC-1042

entrypoint:
  jar_uri: s3://lakehouse-artifacts/flink/nested-splitter-1.2.0.jar
  main_class: com.platform.flink.NestedLifecycleJob
  flink_version: "1.19"
  savepoint_dir: s3://lakehouse-artifacts/flink/savepoints/nested_payload_lifecycle_splitter
  state_ttl: 259200s

governance:
  secrets:
    - openbao://secret/data/prod/keys/pii-retail_banking
  opa_policy: data.platform.retail_banking
  inputs:
    - kafka://prod.cdc.core.complex_payload
  outputs:
    - kafka://prod.curated.complex_header
    - kafka://prod.curated.complex_detail
    - kafka://prod.cdc.core.complex_payload.dlq
```

### `MaintenancePolicy`

```yaml
apiVersion: platform.data/v1
kind: MaintenancePolicy
metadata:
  id: iceberg_staging_maintenance
  domain: platform_ops
  owner: team-data-platform
  env: prod

schedule:
  cron: "0 4 * * *"
  concurrency: 4

selector:
  catalog: polaris
  namespaces: ["prod.raw", "prod.staging", "prod.curated"]
  include_suffixes: ["__fa", "__fu", "__s2", "__s4m", "__s4h"]

defaults:
  dry_run: false
  compute_engine: spark
  operations:
    expire_snapshots: { enabled: true, older_than_days: 45, retain_last: 3, respect_tags: true }
    rewrite_data_files: { enabled: true, strategy: binpack, target_file_size_mb: 256, min_input_files: 10 }
    rewrite_manifests: { enabled: true }
    remove_orphan_files: { enabled: true, older_than_hours: 72 }
    retention_delete: { enabled: false, allow_full_table_delete: false }
```
