# Data Products & Delivery — dbt Domain Models, Semantic Layer & Feast ML Spec

## 1. Domain Modeling & Transformation Flow (`dbt`)

Transforms standardized `staging` Iceberg tables (and StarRocks `ods` streams) into governed **Domain Data Models**, **Metric Stores**, and **ML Features**.

```mermaid
flowchart LR
    Stg["Iceberg Staging\n(__fa, __fu, __s2, __s4m/__s4h)"] --> dbtLake["dbt Core (DuckDB / Spark)\nSQL Models + Tests"]
    ODS["StarRocks ODS\n(Real-time Debezium/Flink)"] --> dbtSR["dbt-starrocks\nSQL Models + Aggs"]

    dbtLake --> Curated["Iceberg Curated Zone\n(Domain Models + Tag Releases)"]
    Curated -->|Sync / External Catalog| Mart["StarRocks Mart Zone\n(Serving Views & Rollups)"]
    dbtSR --> Mart

    Mart --> Sem["Semantic Layer / Metric Store\n(Consistent KPIs for BI & APIs)"]
    Curated --> Feast["Feast Feature Store\n(Offline Training + Online Inference)"]
```

---

## 2. Execution Rules

1. **Dual Compute Execution for `dbt`**:
   - **`dbt-duckdb`**: Default for small/medium domain models reading/writing Polaris Iceberg (`curated`) with fast startup.
   - **`dbt-spark`**: Automatically selected for large multi-terabyte joins or historical backfills.
   - **`dbt-starrocks`**: Builds high-concurrency `mart` tables, rollups, and materialized views directly inside StarRocks.
2. **Data Quality Gates (Shift-Left Validation)**:
   - Strict YAML validation + `dbt test` asset checks (`not_null`, `unique`, `accepted_values`, referential integrity, custom SQL assertions).
   - **Required vs. Advisory Checks**: Required check failures block WAP publish / downstream StarRocks Mart sync and trigger Alertmanager; advisory checks alert without halting delivery.
3. **Domain Metric & Semantic Layer**:
   - Business KPIs (revenue, active accounts, delinquency ratios) are defined once in **dbt MetricFlow / semantic YAMLs** so Superset dashboards, FastAPI endpoints, and analysts never compute conflicting definitions.

---

## 3. ML Feature Store Flow (`Feast`)
- **Offline Store**: Reads point-in-time-correct domain tables from **Polaris Iceberg (`curated` / `__s4h` / `__s2`)** for ML model training without data leakage.
- **Feature Materialization**: Scheduled Airflow/Spark/DuckDB job materializes latest feature vectors into **Feast Online Store** (e.g., Redis / PostgreSQL / StarRocks) for low-latency (`<20ms`) real-time scoring via FastAPI / microservices.
