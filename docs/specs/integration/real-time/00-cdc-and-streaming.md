# Streaming Integration — Kafka Connect, Apache Flink & StarRocks Spec

## 1. Purpose & Execution Model
Kafka acts as the durable, replayable CDC and event buffer (default retention `72h`–`168h`). Streaming uses **Kafka Connect** and **Apache Flink** (no Spark Structured Streaming—keeping Spark dedicated to heavy batch/maintenance) under a **Dual-Mode 80/20 model**:

- **Mode A (`StreamingPipeline` YAML + Kafka Connect / Flink SQL, ~80%):** Declarative YAML configs executed by Kafka Connect CRDs and a shared generic **Flink SQL runner** (`ROW_NUMBER` dedup, stream-stream joins, temporal lookups, SQL rules).
- **Mode B (`CustomFlinkJob` Java JAR + `pipeline.meta.yaml`, ~20%):** Ad-hoc Java Flink (`DataStream`, `KeyedProcessFunction`, `OutputTag` side outputs, custom RocksDB state/timers, CEP, bespoke parsers) governed by the same OpenBao, OPA, OpenLineage, and ArgoCD controls.

```text
[Source OLTP DB (Oracle/Postgres/MSSQL) / App Events]
         │  (Debezium / OGG CDC + optional Source EncryptionTransform SMT)
         ▼
[Apache Kafka (Strimzi on K8s) + Schema Registry (BACKWARD)] ──► Dead-Letter Topic (*.dlq) ──► RustFS Archive/Alert
         │
         ├──► Path A (Direct CDC Mirror): Kafka Connect Sink / StarRocks Routine Load ──► starrocks.{env}.ods_{domain}
         │
         ├──► Path B (Continuous Processing): Apache Flink (Mode A SQL YAML or Mode B Java JAR)
         │         ├── Dedup / Stream-Stream / Temporal Lookup Joins ──► StarRocks ODS (PK Partial Upsert)
         │         ├── Direct Flink Iceberg Sink (via Polaris) ──────► polaris.{env}.raw/staging.{domain}_{entity}
         │         └── Real-Time Rules / Alerts ─────────────────────► Outbound Kafka Topics (App/Notif)
         │
         └──► Path C (CDC → Landing → Micro-Batch Lakehouse):
                   Kafka Connect S3 Sink (RustFS `landing/kafka/` + `TombstoneToDelete` + `EncryptionTransform` SMTs)
                   ──► Scheduled Airflow Batch Job (every 40m / 1h / T-1)
                   ──► Deduplicates & merges CDC (`I`/`U`/`D`) into staging (`__s2` / `__s4` / `__fu`)
```

### When to Choose Path B (Continuous Flink) vs. Path C (CDC → 40m/1h Batch)
- **Use Path B (Apache Flink):** Sub-minute Lakehouse freshness, stateful stream-stream joins, temporal dimension lookups, real-time domain rules/alerts, or child-key lifecycle splitting.
- **Use Path C (CDC → 40m/1h/T-1 Batch):** Most Lakehouse `staging` (`__s2` / `__s4` / `__fu`) tables! Instead of running 24/7 Flink state for hundreds of tables, Debezium captures changes without touching OLTP, writes CDC drops into `landing/kafka/`, and a **40-minute / 1-hour Airflow batch job** (`apps/engine` / Spark) merges cleanly with `MaintenancePolicy` compaction.

---

## 2. Standard Streaming Processing Patterns (Source-Agnostic)

| Pattern | Mode / Engine | What It Solves | Key Techniques |
|---|---|---|---|
| **S1: CDC Mirror & Protect** | Mode A — **Kafka Connect** | Replicating OLTP changes to StarRocks `ods` or `landing/kafka/` | Envelope flattening (`before`/`after`), `TombstoneToDelete`, `EncryptionTransform` (`libs/crypto-java`), Schema Registry (`BACKWARD`) |
| **S2: Dedup & Iceberg Sink** | Mode A — **Flink SQL** | Sub-minute streaming writes directly into Polaris Iceberg | Event-time / `op_ts` `ROW_NUMBER()` dedup, RocksDB TTL, checkpointed Iceberg v2 commits + `MaintenancePolicy` compaction |
| **S3: Stateful Stream-Stream Join** | Mode A — **Flink SQL** | Joining two live streams (e.g., header + detail/enrichment) | Bounded RocksDB state (`table.exec.state.ttl`), watermark alignment, late-event routing to `*.dlq` |
| **S4: Temporal Dimension Lookup** | Mode A — **Flink SQL** | Enriching a fast stream with slow-moving reference/account data | `FOR SYSTEM_TIME AS OF PROCTIME()` lookup join against JDBC/StarRocks/Iceberg dimension with TTL cache |
| **S5: Nested Explosion & Child-Key Lifecycle** | Mode B — **Java Flink** | Splitting 1 parent message (nested JSON/XML/multi-value) into child rows and emitting deletes when children vanish | `OutputTag` side outputs, RocksDB `ListState` diffing to emit tombstones, offline `xxh3_64` savepoint bootstrapping |
| **S6: Real-Time Rule & Outbox Event** | Mode A/B — **Flink** → **Kafka** | Instant domain triggers (alerts, thresholds, salary-credit events) | Versioned event envelope (`event_id`, `idempotency_key`, `traceparent`) + `*.dlq` poison-pill protection |

---

## 3. Component Contracts & Security Placement

### A. CDC Ingestion & Kafka Connect SMTs (Strimzi CRDs)
- Deployed declaratively via GitOps (`KafkaConnector` CRDs managed by ArgoCD).
- Credentials injected via **OpenBao** Kubernetes external secrets—no plaintext passwords in connector JSON.
- Standard envelope: normalized Debezium payload (`before`, `after`, `op`: `c`/`u`/`d`/`r`, `ts_ms`, `source.scn`/`lsn`).
- **Schema Registry (Apicurio / Confluent-compatible)**: Enforces Avro/JSON Schema compatibility (`BACKWARD`) on topics.
- **Tombstone & Delete Handling**:
  - For Debezium sources: configure `ExtractNewRecordState` (`delete.handling.mode=rewrite`, `drop.tombstones=true`) so deletes carry `__op='d'` + `__deleted=true` without `null` payloads crashing Parquet/Avro S3 writers.
  - For OGG / tombstone-emitting topics: apply `TombstoneToDelete` SMT on the Sink to materialize key-only `null` payloads into explicit delete records (`isDeleted=true`).
- **Shared Crypto & Placement (`libs/crypto-java` — `crypto-connect-smt`)**:
  - Uses the canonical `crypto-core` library (deterministic `HMAC-SHA256` IV + `AES-256-GCM` + `maskPii` + OpenBao key fetcher) with strict tombstone safety (`if (record.value() == null) return record;`).
  - **Placement rule (keep StarRocks free of OpenBao PII keys):**
    - **Place on Debezium/OGG Source** if InfoSec forbids plaintext PII in Kafka *or* when using direct **StarRocks `Routine Load`** (StarRocks consumes already-encrypted/masked strings with zero crypto UDFs).
    - **Place on RustFS/StarRocks Sink (or inside Flink via `crypto-flink-udf`)** if Flink jobs require plaintext PII from locked-down Kafka ACL topics before writing to Lakehouse/StarRocks.

### B. Real-Time Processing (Apache Flink — Mode A & Mode B)
- **Mode A (`StreamingPipeline` YAML):** Executed by the shared generic Flink SQL runner (`FlinkDeployment` CRD):
  - Enables incremental **RocksDB** state backend + explicit `table.exec.state.ttl`.
  - Runs `ROW_NUMBER()` source dedup views, stream-stream joins, `FOR SYSTEM_TIME AS OF` JDBC/Iceberg lookup joins, and `crypto-flink-udf` SQL functions.
  - Commits checkpointed micro-batches (`60s`–`300s`) to **Polaris Iceberg**, **StarRocks `ods`**, or `upsert-kafka` / outbound Kafka topics.
- **Mode B (`CustomFlinkJob` Java JAR + `pipeline.meta.yaml`):** Used for ad-hoc or complex stateful workloads (`KeyedProcessFunction`, custom `OutputTag` side outputs, RocksDB `ListState` lifecycle tracking, State Processor API savepoint bootstrapping, custom binary/delimiter parsers, or CEP).

### C. Warehouse Ingestion (StarRocks `ods`)
- **Primary Key Table Model**: Supports real-time inserts, updates, deletes, and **asynchronous partial-column upserts** (pre-joining streams at write time so serving views require zero runtime joins).
- **Kafka Connect StarRocks Sink / Routine Load**: Consumes from Kafka with offset tracking; never holds OpenBao PII decryption/encryption keys.

### D. Dead-Letter Queue (DLQ), Lag Monitoring & Self-Healing
1. **Poison-Pill Protection**: Deserialization, schema-mismatch, or late-event errors route to `{topic}.dlq` (periodically archived to `s3://lakehouse-archive/_dlq/`) without crashing Flink jobs or StarRocks Routine Load.
2. **Health, Auto-Healing & Lag Monitoring**:
   - Scheduled health-check monitors Kafka Connect tasks and consumer group states—automatically restarting `RUNNING` connectors stalled in `EMPTY` state and alerting NOC.
   - Kafka Connect JMX, Kafka consumer group lag, and Flink checkpoint/watermark lag are scraped by **Prometheus** → **Grafana Alertmanager** with OpenTelemetry `traceparent` propagation.
