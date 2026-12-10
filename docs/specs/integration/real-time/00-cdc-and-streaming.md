# Streaming Integration — Debezium CDC, Kafka, Flink & StarRocks Spec

## 1. Purpose & Execution Patterns
Kafka acts as the durable, replayable CDC event buffer (default retention `72h`–`168h`). Depending on latency and compute cost, CDC streams feed downstream targets via **three supported paths**:

```text
[Source OLTP DB (Oracle/Postgres/MSSQL)]
         │  (Debezium CDC + optional Source Encrypt/Mask SMT via OpenBao)
         ▼
[Apache Kafka (Strimzi on K8s)] ──► Dead-Letter Topic (*.dlq) ──► RustFS Archive/Alert
         │
         ├──► Path A (Real-Time Warehouse): StarRocks Routine Load / Kafka Connect ──► starrocks.{env}.ods_{domain}
         │
         ├──► Path B (Continuous Stream Processing): Apache Flink (reads directly from Kafka)
         │         ├── Stream-Stream / Temporal Lookup Joins ──► StarRocks ODS (Partial-Column PK Upsert)
         │         └── Flink Iceberg Sink (via Polaris) ──────► polaris.{env}.raw.{domain}_{entity}
         │
         └──► Path C (CDC → Landing → Micro-Batch Lakehouse):
                   Kafka Connect S3 Sink (RustFS `landing/` + `TombstoneToDelete` + `EncryptionTransform` SMTs)
                   ──► Scheduled Airflow Batch Job (every 40m / 1h / T-1)
                   ──► Deduplicates & merges CDC (`I`/`U`/`D`) into staging (`__s2` / `__s4` / `__fu`)
```

### When to Choose Path B (Continuous) vs. Path C (CDC → 40m/1h Batch)
- **Use Path B (Flink Continuous)**: Sub-minute Lakehouse freshness or real-time stateful stream joins (e.g., core-banking narrative/entry enrichment).
- **Use Path C (CDC → 40m/1h/T-1 Batch)**: Most Lakehouse `staging` (`__s2` / `__s4`) tables! Instead of running 24/7 Flink merge state for hundreds of tables, Debezium captures every change without touching the OLTP DB, writes append-only CDC logs into `raw` Iceberg (or ephemeral `landing` Avro/Parquet), and a **40-minute / 1-hour Airflow batch job** (DuckDB or Spark) applies `scd2_cdc` / `scd4_cdc` cleanly with `MaintenancePolicy` compaction.

---

## 2. Component Contracts

### A. CDC Ingestion & Kafka Connect SMTs (Strimzi CRDs)
- Deployed declaratively via GitOps (`KafkaConnector` CRDs managed by ArgoCD).
- Credentials injected via **OpenBao** Kubernetes external secrets—no plaintext passwords in connector JSON.
- Standard envelope: normalized Debezium payload (`before`, `after`, `op`: `c`/`u`/`d`/`r`, `ts_ms`, `source.scn`/`lsn`).
- **Schema Registry (Apicurio / Confluent-compatible)**: Enforces Avro/JSON Schema compatibility (`BACKWARD`) on topics.
- **Tombstone & Delete Handling**:
  - For Debezium sources: configure `ExtractNewRecordState` (`delete.handling.mode=rewrite`, `drop.tombstones=true`) so deletes carry `__op='d'` + `__deleted=true` without `null` payloads crashing Parquet/Avro S3 writers.
  - For OGG / tombstone-emitting topics: apply the custom `TombstoneToDelete` SMT on the RustFS Sink to materialize key-only `null` payloads into explicit delete records.
- **Encrypt & Masking SMT (`EncryptionTransform`)**:
  - `EncryptionTransform` (AES-256-GCM + card/PII masking) uses an **OpenBao** secret fetcher (`openbao.secret.path`) and enforces `if (record.value() == null) return record;` tombstone safety.
  - **Placement rule**:
    - Place on **Debezium Source** if InfoSec requires zero plaintext PII inside Kafka (all consumers—Landing, Flink, StarRocks—receive encrypted/masked PII uniformly; deterministic IV must match Python/Spark so joins still work).
    - Place on **RustFS Landing Sink** if Flink/StarRocks require raw/differently-tiered PII from locked-down Kafka ACL topics.

### B. Real-Time Processing (Apache Flink)
Used when streaming requires:
1. **Stateful Stream-Stream Joins**  with RocksDB state backend and explicit `table.exec.state.ttl`.
2. **Temporal Table Lookup Joins** against slow-moving dimensions (e.g., virtual account lookup).
3. **Direct Iceberg Sink**: Commits checkpointed micro-batches (e.g., every `60s`–`300s`) directly into `raw` Iceberg via Polaris, paired with scheduled `MaintenancePolicy` compaction (`rewrite_data_files`).

### C. Warehouse Ingestion (StarRocks `ods`)
- **Primary Key Table Model**: Supports real-time inserts, updates, deletes, and **asynchronous partial-column upserts**.
- **Routine Load / Flink StarRocks Sink**: Consumes directly from Kafka with exactly-once/at-least-once offset tracking.

### D. Dead-Letter Queue (DLQ) & Lag Monitoring
1. **Poison-Pill Protection**: Deserialization or schema-mismatch records route to `{topic}.dlq` (optionally dumped to RustFS `archive/_dlq/`) without crashing the Flink job or StarRocks Routine Load.
2. **Health & Lag Monitoring**: Kafka Connect JMX + Kafka consumer group lag + Flink checkpoint/watermark lag scraped by **Prometheus** → **Grafana Alertmanager** with real-time alerts and optional auto-restart hooks.
