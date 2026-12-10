# Security & Governance — OpenBao Secrets, Encryption & Hybrid Masking Flow Spec

## 1. Secrets & Key Management (`OpenBao` + `engine.core.secrets`)

**OpenBao** replaces AWS Secrets Manager + AWS KMS (on-prem native; portable to cloud behind the `SecretProvider` protocol).

### Standard Secret & Key Path Hierarchy
- **Source / Sink Credentials**: `openbao://secret/data/{env}/connections/{connection_id}`
- **PII AES-256 Keys (KV v2)**: `openbao://secret/data/{env}/keys/pii-{domain}` (contains `{"key_b64": "<32-byte base64>"}`)
- **Internal TLS / mTLS PKI**: `openbao://pki_int/` (consumed by `cert-manager`)

### Pod Authentication & `get_secret()` Flow (`OpenBaoSecretProvider`)

```mermaid
sequenceDiagram
    autonumber
    participant K8s as Kubernetes Kubelet
    participant Pod as Engine Pod (secrets.py)
    participant Bao as OpenBao (/v1)

    K8s->>Pod: Mounts ServiceAccount JWT at<br/>/var/run/secrets/kubernetes.io/serviceaccount/token
    Note over Pod: ConfigMap injects OPENBAO_ADDR &<br/>OPENBAO_K8S_ROLE (domain-scoped SA)
    Pod->>Bao: POST /v1/auth/kubernetes/login {role, jwt}
    Bao-->>Pod: Short-lived client_token (cached in memory)
    Pod->>Bao: GET /v1/{path} (Header: X-Vault-Token)
    alt 401 / 403 (token expired)
        Pod->>Bao: POST /v1/auth/kubernetes/login (force_refresh=True)
        Bao-->>Pod: Fresh client_token
        Pod->>Bao: Retry GET /v1/{path}
    end
    Bao-->>Pod: 200 JSON {"data": {"data": {...}}}
```

1. **Pod Identity (`ConfigMap` + `ServiceAccount`)**: Airflow/Spark task pods receive only non-secret config (`OPENBAO_ADDR`, `OPENBAO_K8S_ROLE`). Kubernetes mounts the pod's rotating `ServiceAccount` JWT at `/var/run/secrets/kubernetes.io/serviceaccount/token` (`K8S_JWT_PATH`).
2. **Domain Blast-Radius Isolation**: Each `metadata.domain` maps to a dedicated K8s `ServiceAccount` + OpenBao policy (e.g., `engine-retail_banking-sa` can only read `secret/data/{env}/retail_banking/*`), enforced by OpenBao itself rather than trusting worker code.
3. **Path Normalization & Errors**: `OpenBaoSecretProvider.get_secret(ref)` strips `openbao://` and leading `/`, calls `GET /v1/{path}`, caches the OpenBao `client_token` in memory, auto-refreshes once on `401`/`403`, and raises `SecretNotFoundError` on `404`.
4. **No Static Secrets**: No passwords, API keys, or static `OPENBAO_TOKEN`s live in Git, YAML, or production ConfigMaps.

---

## 2. Deterministic PII Encryption & Masking Flow (`engine.core.crypto`)

### Algorithm: Keyed `HMAC-SHA256` IV + `AES-256-GCM`

```mermaid
flowchart LR
    Val["Plaintext String (UTF-8)"] -->|None| NullOut["Return None"]
    Val -->|str| Bytes["UTF-8 plain_bytes"]
    Bytes --> IV["12-byte IV =\nHMAC-SHA256(key, plain_bytes)[:12]"]
    Bytes --> GCM["AES-256-GCM Encrypt\n(key=32B, iv=12B)"]
    IV --> GCM
    GCM --> Out["Base64(iv + ciphertext + 16B tag)"]
```

- **Why Keyed `HMAC-SHA256` IV instead of unkeyed `mmh3`**:
  - Replaces unkeyed `MurmurHash3` IV approaches with one canonical keyed implementation.
  - Still **100% deterministic** (`JOIN`, `GROUP BY`, `MERGE INTO`, and `diff_hash` work without decrypting), uses only Python (`hmac`, `hashlib`) & Java (`javax.crypto.Mac`) stdlibs, and **prevents offline dictionary/IV-guessing attacks** against structured PII (`phone`, `CCCD`) without the OpenBao key.
- **Cross-Language Golden Vectors**: Frozen test cases in `apps/engine/tests/resources/crypto/crypto-vectors.json` guarantee identical Base64 outputs between Python (`apps/engine`) and Java (`libs/crypto-java` for Spark UDFs and Kafka Connect SMTs).
- **Masking Rules (`mask_pii`)**:
  - **16–19 digit Card PAN (`^\d{16,19}$`)**: Keep first 6 (BIN) + `'x'` middle + last 4 (e.g., `411122xxxxxx6677`).
  - **Short strings (`len <= 4`)**: Full `'*' * len` mask so short values never leak in plaintext.
  - **Other strings**: `'*' * (len - 4) + value[-4:]` (e.g., `******4567`).

### Additive Column Convention (`encrypt_inplace` vs. `encrypt_and_mask`)

- **No column renaming (`apply_pii_to_cols`)**:
  - `encrypt_inplace`: Overwrites `col` with deterministic ciphertext.
  - `encrypt_and_mask`: Computes `f"{col}_masked"` first (`mask_pii`), then overwrites `col` with ciphertext.
  - **Why**: Switching a pipeline from `encrypt_inplace` to `encrypt_and_mask` later is purely additive (`ADD COLUMN {col}_masked`)—`pk_cols`, `logical_id`, and `dbt` joins on `col` never break.
- **Batch ↔ Streaming (`Kafka Connect`) Alignment**:
  - In Kafka Connect (`EncryptionTransform`), `col` is set to `null` alongside `col_ENCRYPTED` and `col_MASKED` to preserve Avro Schema Registry `BACKWARD` compatibility.
  - In the Lakehouse `load` step (`landing/kafka/` → `raw`), `COALESCE(col_encrypted, col) AS col` restores the unified 2-column layout (`col` + `col_masked`) and drops `col_encrypted`, so batch and streaming `raw`/`staging` schemas match 1-to-1.

---

## 3. Storage & File Encryption Flow (No `.parquet.encrypted`)

```mermaid
flowchart LR
    Src["External Source / Kafka"] --> Ingest["In-Flight Column PII Encrypt\n(OpenBao Deterministic AES-256-GCM)"]
    Ingest --> Land["RustFS Landing / Lakehouse\n(Standard Parquet / Avro / Iceberg)"]
    Land --> SSE["RustFS SSE-KMS (OpenBao) + Disk Encryption\n(+ WORM Object Lock for Archive)"]
```

- **Default (On-Prem & Cloud VPC)**: Use **RustFS SSE-KMS (OpenBao)** (or Cloud S3/GCS SSE-KMS) + **column-level deterministic AES-256-GCM**—never `.parquet.encrypted` whole-file wrappers, which break native Spark/DuckDB/StarRocks reads.
- **Parquet Modular Encryption (PME)**: **Off by default.** Only enable as an opt-in policy on **Spark-only** cold compliance tables if InfoSec explicitly forbids trusting storage-layer SSE-KMS.
- **Key Version Retention**: Never purge old OpenBao key versions (`min_decryption_version = 1`) so 5–10 year `archive` / `staging` data remains decryptable after key rotation.

---

## 4. Zone & Sensitivity-Tier Hybrid Masking Flow

| Zone / PII Tier | Storage Strategy | How Users / Engines Access It |
|---|---|---|
| **Landing & Lakehouse (`landing`, `raw`, `staging`)** | **Encrypt/Mask in-flight during `extract`** (`encrypt_inplace` or `encrypt_and_mask` via `DeterministicCrypto`) | Zero plaintext PII touches RustFS (`landing`, `raw`, `staging`). `load` & `stage` jobs need **no OpenBao PII keys**; Spark & DuckDB can still `JOIN`, `GROUP BY`, and compute `diff_hash` on `col` ciphertext. |
| **Serving `mart` — Tier 1 Critical PII** *(National ID / CCCD, Card PAN, Phone)* | **Pre-computed at ETL time:** `col_masked` (`****1234`) + `col` (deterministic ciphertext token) | **No plaintext in general StarRocks `mart` tables** (safe even if a BI dashboard breaks). Privileged apps/ops fetch plaintext only via **FastAPI Data API + OPA** (`DeterministicCrypto.decrypt`). |
| **Serving `mart` — Tier 2 Display PII** *(Customer Name, Email, Address)* | **Single column** in StarRocks `mart` (protected by RustFS SSE-KMS + RBAC, or decrypted on `mart` sync if required by InfoSec) | **Runtime masking** via StarRocks Masking Policies / Secure Views (for Superset & CloudBeaver) and **OPA** (for FastAPI). |
