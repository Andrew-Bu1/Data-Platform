# Data Governance — Catalog, Lineage, Data Quality & Glossary Flow

## 1. Metadata & Iceberg Catalog (Apache Polaris)
- **Apache Polaris** is the single source of truth for all Lakehouse namespaces (`raw`, `staging`, `curated`), table schemas, partition specs, snapshots, and branches/tags across **Spark**, **DuckDB**, **Flink**, and **StarRocks**.

---

## 2. Unified OpenLineage Collector + React UI (Replacing Marquez & OpenMetadata)

Instead of deploying heavy standalone catalogs (OpenMetadata) or disconnected UIs (Marquez), the **Go Control Plane + React UI** serves as the single Metadata, Catalog & Lineage portal—combining **Dagster-style design-time visibility** with **standard OpenLineage runtime events**:

```mermaid
flowchart TD
    Static["Design-Time Sources\n(Mode A YAML, Mode B meta.yaml,\ndbt manifest.json, Debezium/StarRocks)"] --> Go["Go Control Plane\nCatalog & Lineage Service"]
    Runtime["Runtime OpenLineage HTTP Events\n(Airflow, Spark, Flink, dbt)"] -->|POST /api/v1/lineage/events| Go

    Go --> PG[("Postgres (CNPG)\ndatasets | lineage_edges | dataset_runs")]
    PG -->|WITH RECURSIVE Impact Query| React["React Lineage & Catalog UI\n(Shared @xyflow/react Graph)"]
```

- **Zero Custom SQL Parsers**: Consume standard `columnLineage` facets emitted by dbt/`sqlglot`/Spark/Flink directly.
- **Portability**: Because ingestion uses standard OpenLineage HTTP JSON, events can be forwarded to any external enterprise catalog later with zero lock-in.

---

## 3. Data Quality, Profiling & Policy Governance

1. **Shift-Left Contract Validation**: CI & Go Control Plane validate pipeline YAMLs against JSON Schemas (`pydantic`/Go structs) before Git merge.
2. **Runtime Quality Gates**:
   - **Ingestion / Staging**: PK uniqueness, not-null, schema compatibility (`BACKWARD` in Schema Registry), and row-count tolerance checks gate Iceberg **WAP branch publish**.
   - **Curated / Products**: `dbt test` asset checks (`required` blocks downstream Mart sync; `advisory` alerts NOC without halting).
3. **Profiling & Business Glossary**: Dataset registry in Postgres stores column descriptions, PII classifications, domain owners, and automated table profiling stats (row counts, null rates, freshness SLAs) alongside the React lineage graph.
