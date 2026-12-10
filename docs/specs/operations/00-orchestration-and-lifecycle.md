# Data Operations — Airflow Orchestration, Usage & Lifecycle Runbook

## 1. How Engineers Use the Platform Day-to-Day

1. **Standard Pipelines (Mode A — YAML + SQL/dbt)**:
   - Configure source connection in UI (stored in **OpenBao**) → build pipeline visually in React or author `DeclarativePipeline` YAML in Git → open PR → CI validates JSON Schema + `dbt parse` → merge triggers `git-sync` to Airflow.
2. **Bespoke Pipelines (Mode B — Python Escape Hatch)**:
   - Write standard Airflow Python DAG (`dags/*.py`) + `pipeline.meta.yaml` sidecar → CI tests DagBag import & metadata → merge triggers `git-sync`.
3. **Scheduling, Business Calendars & Event Triggers**:
   - **Standard & Micro-Batch**: `T-1` Daily (`0 2 * * *`), Intra-Day Micro-Batch (`*/40 * * * *` / `1h` with `__s4`/`__fu`/`__fa`), and **Airflow Dataset** chaining (`raw → staging → curated → mart`).
   - **Business-Calendar Schedules**: End-of-Month payroll (`last_working_day_of_month`), `1st_working_day`, quarterly, and **daily-to-6-month rolling rollups** evaluated against the central **`working_day_calendar`** table (SBV/T24 holidays & weekends)—never raw day-of-month cron alone.
   - **Event-Driven Triggers**: SFTP file arrival sensors, `checksource` upstream book-closure gates, and an optional **Kafka-to-Airflow Trigger Bridge** for app/core-banking events that initiate on-demand recalculations.
   - **Automated Backdate Cascade**: When late-arriving partitions or upstream `sourceEndTime` updates land (e.g., `T-5` interest/transaction correction), backdate detection marks affected partitions dirty and cascades deterministic `staging → curated → mart` recomputation.

```mermaid
flowchart LR
    Git["GitOps Repo\n(Mode A YAMLs + Mode B Python\n+ MaintenancePolicy)"] -->|git-sync sidecar| AF["Apache Airflow\n(dag_factory.py + Custom DAGs)"]
    AF --> CS["1. Checksource\n(API / Table Log / Flag)"]
    CS --> Ext["2. Extract + PII Encrypt\n(Source -> Landing Parquet)"]
    Ext --> Load["3. Load\n(Landing -> Raw Iceberg)"]
    Load --> Stg["4. Stage\n(Raw -> Staging __s4/__s2)"]
    Stg --> DBT["5. Transform & Join\n(dbt: Curated -> Mart)"]
    DBT --> Aud["6. Audit & Lineage\n(Counts + OpenLineage)"]
```

*(Airflow never queries external Control Plane databases during `DagBag` parsing; `dag_factory.py` reads only local `git-sync`ed YAML files.)*

---

## 2. Iceberg Lifecycle Operations (Vacuum, Auto-Expire & Compaction)

A single scheduled **Airflow Maintenance DAG** evaluates inline `lifecycle:` blocks + zone-level `MaintenancePolicy` YAMLs during off-peak windows (`04:00 AM`):

```mermaid
flowchart TD
    Sched["Off-Peak Maintenance Trigger"] --> Plan["Merge MaintenancePolicy + Per-Pipeline lifecycle:\nDiscover Tables via Polaris Catalog"]
    Plan --> Dry{"dry_run = true?"}
    Dry -->|Yes| Report["Audit Snapshots, Small Files, Orphans\nWithout Mutating"]
    Dry -->|No| Run["Bounded Spark Pool Execution"]

    Run --> S1["1. Data Retention Purge (Optional)\nDelete partitions > keep_days\n(Guard: block WHERE 1=1)"]
    S1 --> S2["2. Compaction (rewrite_data_files)\nBinpack 128-512MB (skip if < min_input_files)"]
    S2 --> S3["3. Manifest Rewrite (rewrite_manifests)"]
    S3 --> S4["4. Tag & Snapshot Expiration\nDrop expired tags -> expire_snapshots (retain_last >= 3)"]
    S4 --> S5["5. Orphan File Vacuum (remove_orphan_files)\nSafety Floor: older_than_hours >= 48h (default 72h)"]
```

- **Schema Evolution Tag Re-tagging**: When an Iceberg table evolves (e.g., adding columns), scheduled maintenance/migration utilities can branch and re-tag active retention tags so historical time-travel queries (`FOR VERSION AS OF 'tag'`) remain schema-compatible.

### Zone Retention Defaults
- **`landing`**: RustFS bucket TTL (`7d`–`30d`) — no Iceberg maintenance needed.
- **`raw`**: `expire_snapshots` `14d` (`retain_last: 3`), `remove_orphan_files` `72h`, compact weekly.
- **`staging`**: `expire_snapshots` `45d` (`retain_last: 3`), `remove_orphan_files` `72h`, compact daily for `__s4h`/`__fa`.
- **`curated`**: Tag-pinned releases (`45d`–`90d`), `remove_orphan_files` `72h`.
