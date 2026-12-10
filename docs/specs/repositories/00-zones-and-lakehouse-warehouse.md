# Data Repositories — Zones, Formats & Storage Topology

## 1. Lakehouse & Warehouse Zone Architecture

```mermaid
flowchart LR
    Src["Sources\n(DB, API, SFTP, Kafka)"] -->|Extract + PII Encrypt/Mask| Land["Landing Zone\n(RustFS Parquet TTL 3-14d)"]
    Land -->|Load, Cast & Dedup| Raw["Raw Zone\n(Iceberg v2, ZSTD/Snappy)"]
    Raw -->|tf_*, diff_hash, SCD4/SCD2| Stg["Staging Zone\n(__fa, __fu, __s2, __s4, __snp, __mnp)"]
    Stg -->|dbt Models| Cur["Curated Zone\n(Domain Models, Tag-Pinned)"]

    Land -.->|WORM Raw Proof / DLQ| Arch["Archive Zone\n(RustFS Object Lock 5-10y)"]
    Src -->|Kafka / Flink| ODS["StarRocks ODS\n(Real-Time PK Upserts)"]
    Cur -->|Sync / External Catalog| Mart["StarRocks Mart\n(BI, FastAPI, Semantic Views)"]
    ODS --> Mart
```

| Logical Zone | Store | Catalog / Namespace | Format & Codec | Retention / Mutability |
|---|---|---|---|---|
| **Landing** *(ephemeral)* | RustFS | `s3://lakehouse-landing/{source}/{db}/{schema}/{table}/year=YYYY/month=MM/day=DD/[hour=HH/]run_id={id}/` | Parquet (`snappy`/`zstd`), Avro, JSONL, CSV | Ephemeral buffer (`3d`–`7d` DB; `7d`–`14d` API/SFTP); PII already encrypted/masked |
| **Raw** | RustFS + Iceberg | `polaris.{env}.raw.{domain}_{entity}` | Iceberg v2 (`zstd` default; `snappy` micro-batch) | Snapshot retain `14d`; hidden partition `days(tf_sourcing_at)` |
| **Staging** | RustFS + Iceberg | `polaris.{env}.staging.{domain}_{entity}__{suffix}` | Iceberg v2 (`zstd`) | Standardized `tf_*`, encrypted PII, snapshot retain `30d`–`45d` |
| **Curated** | RustFS + Iceberg | `polaris.{env}.curated.{domain}_{model}` | Iceberg v2 (`zstd`) | Tag-pinned dbt releases (`45d`–`90d`); storage-tiered in place |
| **Archive** | RustFS (Object Lock) | `s3://lakehouse-archive/{domain}/{entity}/` | Original raw / Parquet (`zstd`) | WORM compliance proof, DLQs, retired DB dumps (`5y`–`10y`) |
| **ODS** | StarRocks | `starrocks.{env}.ods_{domain}.{table}` | StarRocks PK Table | Real-time CDC & partial-column upserts |
| **Mart** | StarRocks | `starrocks.{env}.mart_{domain}.{model}` | StarRocks Agg/Dup/PK + Views | Tier-1 `_masked`/`_token` + Tier-2 runtime-masked serving |

> [!NOTE]
> **Modern Archive Principle**: Multi-year structured Iceberg tables (`__fa`, `__s4h`, `curated`) remain in their primary Iceberg zones using RustFS storage tiering rather than running duplicate archive ETL copies. `Archive` is reserved for immutable WORM raw proof, streaming DLQs, and retired system dumps.
