# Security & Governance — Authentication (Keycloak) & Authorization (OPA) Flow Spec

## 1. Clear Responsibility Split
- **Keycloak = AuthN ("Who are you?")**: Single OIDC/SSO identity provider issuing JWTs and group/role claims across all UIs, APIs, and engines.
- **OPA (Open Policy Agent) = AuthZ ("What can you do/see?")**: Central Policy-as-Code brain evaluating runtime API requests and reconciling role/masking grants down to Polaris and StarRocks.

---

## 2. End-to-End AuthN & AuthZ Flow

```mermaid
flowchart TD
    User["User / Service Client"] --> KC["Keycloak OIDC\n(Login, Logout, MFA, JWT)"]
    KC --> Token["Signed JWT (sub, email, groups, roles)"]

    Token --> CP["Go Control Plane / Airflow UI\n-> OPA Sidecar (Allow/Deny Action)"]
    Token --> API["FastAPI Data API\n-> OPA Sidecar (Allow + Row Filter + Mask List)"]
    Token --> Pol["Apache Polaris REST API\n-> Native RBAC + Credential Vending\n(Optional Envoy/OPA Gateway)"]
    Token --> BI["Superset / CloudBeaver\n-> StarRocks\n(Per-User OIDC / Role Mapping)"]

    GitPolicy["Git Policy-as-Code (Rego + YAML)"] --> Reconcile["Go Policy Reconciler"]
    Reconcile -->|Sync Grants| Pol
    Reconcile -->|Sync Roles, Row & Mask Policies| BI
```

---

## 3. Enforcement Matrix by Component

| Component | Authentication (Keycloak) | Authorization & Filtering |
|---|---|---|
| **React UI & Go Control Plane** | Keycloak OIDC + JWKS verification | **OPA runtime check**: Who can edit connections, publish pipelines, promote `dev → prod`, approve backfills/vacuums (`allow_full_table_delete`). |
| **Apache Airflow** | Keycloak OIDC SSO (login/logout) | Airflow RBAC mapped from Keycloak groups + OPA gate on sensitive DAG trigger APIs. |
| **FastAPI Data API (`data-api`)** | Keycloak User JWT or `client_credentials` | **OPA runtime check (<2ms)**: Evaluates `{user, roles, dataset, requested_cols}` → injects SQL `WHERE` row filter + masks restricted fields in JSON response. |
| **Apache Polaris** | Keycloak OIDC/JWT or Polaris OAuth2 | Polaris native `PrincipalRole` / `CatalogRole` (synced from Git/OPA) + scoped RustFS storage credential vending (optional Envoy+OPA REST proxy for centralized audit). |
| **StarRocks (`Superset` / `CloudBeaver`)** | Per-user Keycloak OIDC / role-isolated connections | **StarRocks native RBAC, Row Access Policies & Masking Policies / Secure Views** (reconciled from Git/OPA policy). |

---

## 4. BI Tool Identity Guardrail (Superset & CloudBeaver)
> [!IMPORTANT]
> Never connect Superset or CloudBeaver to StarRocks via a single shared superuser service account. If StarRocks sees only one service user, per-user runtime row/column policies cannot distinguish analysts from admins. Always pass per-user OIDC identity or enforce role-isolated StarRocks connections per Keycloak group.

---

## 5. Compliance Audit Logging
- **Control Plane & Airflow**: Every connection edit, pipeline PR/deploy, manual trigger, backfill, and vacuum action logs `{actor, role, opa_decision, timestamp, target_resource}` to Control Plane Postgres.
- **Data Access**: FastAPI Data API logs every query (`caller`, `opa_filter`, `masked_fields`, `row_count`) into `api_request_logs`; StarRocks query audit logs track BI/SQL access for regulatory review.
