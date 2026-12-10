# Data Products & Delivery — Data Channels, Data API & Reverse ETL Flow Spec

## 1. End-to-End Serving & Exchange Topology

```mermaid
flowchart TD
    Mart["StarRocks Mart / ODS"] --> Superset["Apache Superset\n(BI Dashboards)"]
    Mart --> CloudBeaver["CloudBeaver\n(Ad-hoc SQL IDE)"]
    Mart --> FastAPI["FastAPI Data API\n(Online Queries + OPA Masking)"]
    Curated["Iceberg Curated (Polaris)"] --> FastAPI

    FastAPI --> Async["Async Data Request Engine\n(Postgres Queue -> DuckDB/Spark/StarRocks -> RustFS/SFTP)"]
    Mart --> Retl["Reverse ETL / PubSub\n(Kafka Topics, Partner SFTP, CRM/ERP APIs)"]
    Curated --> Retl
```

---

## 2. Data Channels (Human Consumers)

1. **Apache Superset (Dashboards & Semantic Exploration)**:
   - Authenticated via **Keycloak OIDC**.
   - Queries **StarRocks `mart`** using role-isolated / per-user identity mapping so Tier-1 pre-masked columns (`_masked`, `_token`) and Tier-2 StarRocks masking/row policies apply accurately.
2. **CloudBeaver (SQL Workbench)**:
   - Browser-based SQL IDE for analysts & data engineers—connected via Keycloak SSO to **StarRocks** (`mart`) and optionally **DuckDB/Spark** SQL gateways (`curated`/`staging`).

---

## 3. Data Exchange (Programmatic & Downstream Systems)

### A. FastAPI Data API (`data-api`)
- **AuthN & AuthZ**: Validates **Keycloak JWT** → queries **OPA sidecar** for allow/deny, row-level filters, and dynamic column masking.
- **Three Serving Patterns**:
  1. **Online Low-Latency Queries** (`/v1/query/online`): Queries **StarRocks `ods`/`mart`** with pagination (`page_size` capped, e.g., `1–5000`).
  2. **Historical Deep Queries** (`/v1/query/historical`): Queries **Polaris Iceberg (`curated` / `staging`)** via DuckDB/StarRocks external catalog.
  3. **Async Bulk Data Requests** (`/v1/data-requests`):
     - Stores request in Control Plane Postgres (`status=NEW`) → Airflow sensor/trigger dispatches DuckDB, Spark, or StarRocks `UNLOAD` → writes Parquet/CSV to **RustFS** (`landing-out` or SFTP push) → sends webhook notification on completion.
- **Audit Logging**: Logs every API call, caller identity, OPA decision, and row count to Postgres (`api_request_logs`) for banking compliance.

### B. Pub/Sub, App Notification Events, File Exchange & Reverse ETL
- **Pub/Sub & App Notification Events (`Kafka`)**:
  - **Decoupled Delivery**: The Data Platform **never calls mobile push providers (FCM/APNs) directly**. Instead, batch jobs (e.g., month-end payroll/salary, 6-month interest accrual) or real-time Flink jobs publish a versioned domain event envelope (`event_id`, `event_type`, `cif`, `occurred_at`, `calculation_mode`, `notify_eligible_after`, `idempotency_key`, `payload`, `traceparent`) to an outbound Kafka topic; downstream Notification/App services consume it and apply user preferences and quiet hours.
  - **Idempotency & Silent Backfills**: Outbound Kafka publishers track `(entity_id, business_date, metric_version, diff_hash)` in an outbox/checkpoint table so Airflow retries never emit duplicate notifications, and support `silent_backfill: true` when replaying historical partitions.
  - **Pre-Publish Financial Gate**: Sensitive payout/payroll/interest batches require passing WAP control-total reconciliation (`COUNT(*)`, `SUM(amount)`) and optional OPA/maker-checker approval before publishing to Kafka.
- **File / SFTP Exchange (`RustFS` + SFTP)**: Scheduled exports encrypted (GPG / RSA-OAEP if external partner requires) and pushed to partner SFTP using **write-to-`*.tmp` then atomic `rename`** (or `.done` sentinel last), or served via pre-signed RustFS URLs.
- **Reverse ETL (`CRM` / `ERP` / Downstream DBs)**: Scheduled Airflow tasks read `curated`/`mart` deltas (`diff_hash` / watermark) and push batch/API updates to enterprise CRM/ERP or JDBC targets with idempotency keys, retry, and DLQ tracking.
