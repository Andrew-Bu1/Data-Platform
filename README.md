# Data-Platform

Unified, declarative, SQL-first, cloud-agnostic **Lakehouse & Data/AI Platform** built on **Apache Polaris**, **RustFS**, **OpenBao**, **Polars + PyIceberg**, **Apache Airflow**, **Apache Spark**, **Apache Flink**, **dbt**, **StarRocks**, **Keycloak**, and **OPA**.

---

## Architecture at a Glance

- **Catalog & Storage ([ADR-001](docs/architecture/00-overview-and-adrs.md#adr-001-apache-polaris--rustfs-as-the-unified-lakehouse-catalog--storage)):** **Apache Polaris** (Iceberg REST Catalog) backed by **RustFS** (S3-compatible object storage) across `landing`, `raw`, `staging`, `curated`, `mart`, and `archive`.
- **Orchestration ([ADR-002](docs/architecture/00-overview-and-adrs.md#adr-002-apache-airflow-as-the-single-orchestrator)):** **Apache Airflow** (TaskFlow + Asset-aware scheduling, `git-sync`) for workflows; **ArgoCD** for Kubernetes infrastructure.
- **Compute Routing ([ADR-003](docs/architecture/00-overview-and-adrs.md#adr-003-compute--extraction-engine-routing-policy-polars-vs-spark-vs-duckdb-vs-flink)):** **Polars (`ConnectorX`/`ADBC`) + `PyIceberg`** for small/medium batch (`apps/engine`), **Apache Spark** for `10M+` row slicing & Iceberg maintenance, **DuckDB** for `dbt-duckdb` & SQL exports, **Apache Flink** for continuous streaming, and **StarRocks** for low-latency OLAP/BI serving.
- **Universal Ephemeral Landing ([ADR-004](docs/architecture/00-overview-and-adrs.md#adr-004-universal-ephemeral-landing-zone-policy)):** `Source -> Landing Parquet (PII encrypted/masked in-flight) -> Raw Iceberg -> Staging Iceberg`.
- **Dual-Mode Pipelines ([ADR-005](docs/architecture/00-overview-and-adrs.md#adr-005-dual-mode-pipeline-model-low-code-yaml--pro-code-python-escape-hatch)):** Mode A (`DeclarativePipeline` YAML) and Mode B (`CustomPythonPipeline` + `pipeline.meta.yaml`).
- **Zero-Trust Security ([ADR-006](docs/architecture/00-overview-and-adrs.md#adr-006-cross-cutting-security--governance-opa--openbao--openlineage)):** **Keycloak** (OIDC), **OPA** (control/data-plane RBAC/ABAC), **OpenBao** (secrets + deterministic AES-256-GCM PII crypto), and **OpenLineage**.

---

## Repository Structure

```text
.
├── apps/
│   ├── airflow/dags/        # Airflow DAGs & declarative factory (M4)
│   ├── engine/              # Python batch engine & contract validator CLI (M1–M3)
│   └── web/                 # Control Plane & Visual Studio UI (M9)
├── docs/
│   ├── architecture/        # ADRs & M1–M12 implementation roadmap
│   ├── ai-platform/         # Future AI/ML/LLM/Multimodal ADRs & roadmap
│   ├── images/              # System context, logical & technology diagrams
│   └── specs/               # Detailed domain specs (compute, batch, streaming, security, etc.)
└── infra/
    ├── kind/                # Local kind cluster config (80/443 ingress port mappings)
    ├── kustomize/           # Namespaces, app manifests (engine), & Helm values-dev.yaml
    └── opentofu/            # Declarative RustFS buckets, OpenBao auth/secrets, Postgres & Polaris
```

---

## Implementation Status

| Milestone | Scope | Status |
| :--- | :--- | :--- |
| **M1** | Declarative Contracts (`DeclarativePipeline`) & `engine validate` CLI | Done |
| **M2** | Local K8s Lakehouse Stack (`ingress-nginx`, `Postgres`, `RustFS`, `OpenBao`, `Polaris`) + OpenTofu + Canonical `crypto` | Done |
| **M3** | Batch Engine MVP (`extract -> load -> stage` on Polars / `PyIceberg`) | In Progress |
| **M4–M12** | Airflow, Spark, `dbt` + StarRocks, Governance, CDC/Flink, Data API/Feast, Go API/React UI, DR, Multi-Technique Scale-Out, Hardening | Planned |

See [docs/architecture/01-implementation-roadmap.md](docs/architecture/01-implementation-roadmap.md) for the full breakdown.

---

## Quick Start

1. **Bring up M2 infrastructure on `kind`:** follow [infra/README.md](infra/README.md).
2. **Validate declarative contracts & run engine tests:** follow [apps/engine/README.md](apps/engine/README.md).

---

## Documentation Map

- **Core ADRs & Roadmap:** [Overview & ADRs](docs/architecture/00-overview-and-adrs.md) · [Roadmap (M1–M12)](docs/architecture/01-implementation-roadmap.md)
- **Integration:** [Batch Overview](docs/specs/integration/batch/00-overview.md) · [RDBMS Extraction](docs/specs/integration/batch/01-rdbms-extraction.md) · [API & SFTP](docs/specs/integration/batch/02-api-and-sftp-ingestion.md) · [Landing to Raw](docs/specs/integration/batch/03-landing-to-raw.md) · [CDC & Streaming](docs/specs/integration/real-time/00-cdc-and-streaming.md)
- **Repositories & Compute:** [Zones & Lakehouse](docs/specs/repositories/00-zones-and-lakehouse-warehouse.md) · [Staging Patterns](docs/specs/repositories/01-staging-patterns.md) · [Engines & Routing](docs/specs/compute/00-engines-and-workload-routing.md)
- **Products, Delivery & Ops:** [dbt, Semantic & Feast](docs/specs/products/00-dbt-semantic-and-feast.md) · [Data API & Exchange](docs/specs/delivery/00-channels-api-and-exchange.md) · [Control Plane & GitOps](docs/specs/development/00-control-plane-and-gitops.md) · [Orchestration](docs/specs/operations/00-orchestration-and-lifecycle.md) · [Observability & FinOps](docs/specs/operations/01-observability-and-finops.md)
- **Security & Governance:** [AuthN, AuthZ & Audit](docs/specs/security/00-authn-authz-and-audit.md) · [Encryption & Masking](docs/specs/security/01-encryption-and-masking.md) · [Catalog, Lineage & Quality](docs/specs/governance/00-catalog-lineage-quality-and-glossary.md)
