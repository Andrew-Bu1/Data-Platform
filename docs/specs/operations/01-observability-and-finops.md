# Data Operations — Observability, Alerting & FinOps Flow

## 1. Metrics & Alerting Flow (Prometheus + Grafana + Alertmanager)

Replaces AWS CloudWatch, Managed Grafana, SNS, and legacy Redshift NOC views with an on-prem-native observability stack:

- **Scraped Targets**:
  - **Airflow**: DAG/task duration, SLA misses, queued slots.
  - **Spark / DuckDB**: Active tasks, shuffle spill, executor failures/evictions.
  - **Kafka / Connect / Flink**: Consumer group offset lag, connector task state, Flink checkpoint & watermark lag.
  - **Iceberg Health**: Snapshot counts, small-file density per partition, orphan vacuum metrics.
- **Alert Routing (Alertmanager)**: Pushes SLA breaches, data quality failures, quarantine drops, and Kafka lag spikes to SMTP Email, Microsoft Teams/Slack, or internal NOC webhooks.

---

## 2. Distributed Tracing (OpenTelemetry)
- Injects W3C `traceparent` headers from **Debezium / Kafka Connect** → **Flink** → **StarRocks / Iceberg** commits and **FastAPI Data API** calls for end-to-end latency debugging.

---

## 3. Data FinOps Flow (OpenCost)
- **Mandatory K8s Pod Labels**: Every Airflow task, Spark driver/executor, Flink TaskManager, and DuckDB pod carries:
  - `platform.data/domain`
  - `platform.data/pipeline_id`
  - `platform.data/cost_center`
  - `platform.data/env`
- **Chargeback & Quotas**: **OpenCost** aggregates compute, memory, NVMe, and RustFS storage per `domain` and `cost_center` into **Grafana FinOps dashboards**, guiding **YuniKorn/Kueue** quota limits (on-prem) and Spot savings tracking (cloud).
