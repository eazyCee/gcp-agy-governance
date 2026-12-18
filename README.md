# Antigravity & Gemini Enterprise AI Governance

Fork of [adithaha/gcp-agy-governance](https://github.com/adithaha/gcp-agy-governance) extended to monitor **both**:

1. **Gemini Enterprise (`businessaicode.googleapis.com` / BAIC)** — Seat-included usage (`REGULAR_QUOTA`), seat overages (`OVERAGE_QUOTA`), and non-seat GE Pay-As-You-Go (`OVERAGE_QUOTA`).
2. **Direct-to-Vertex PayGo (`aiplatform.googleapis.com`)** — Direct Vertex AI Publisher Model usage via BigQuery Request-Response logging (`antigravity_logs.gemini_req_resp_logs`).

It includes a modular deployment script (`deploy.sh`), a minimalist Cloud Run web UI protected by Identity-Aware Proxy (IAP) or Cloud Run IAM, a native 6-panel Cloud Monitoring dashboard (`monitoring/dashboard.json`), and unified BigQuery SQL views/queries (`sql/`).

---

## Why Both Telemetry Tracks Matter

| Track | API Endpoint | What It Covers | Primary Telemetry Sources |
| :--- | :--- | :--- | :--- |
| **Gemini Enterprise (BAIC)** | `businessaicode.googleapis.com` | Seat regular quota (`REGULAR_QUOTA`), seat overage (`OVERAGE_QUOTA`), non-seat GE Pay-As-You-Go (`OVERAGE_QUOTA`) | Cloud Monitoring (`businessaicode.googleapis.com/ai_dev_tools/*`) + Cloud Logging (`businessaicode.googleapis.com/inference_response`) |
| **Direct-to-Vertex PayGo** | `aiplatform.googleapis.com` | Direct Vertex AI publisher calls billed straight to the GCP project | Vertex `setPublisherModelConfig` BigQuery table (`gemini_req_resp_logs`) + Cloud Monitoring (`aiplatform.googleapis.com/publisher/online_serving/token_count`) |

Because Gemini Enterprise routes traffic through `businessaicode.googleapis.com` rather than direct customer-project calls to `aiplatform.googleapis.com`, Vertex AI Request-Response BigQuery logging alone will not show GE regular quota, seat overage, or non-seat GE Pay-As-You-Go usage. Both pipelines are needed for complete visibility.

---

## Repository Layout

```text
.
├── config.env.example              # Copy to config.env (git-ignored) and set PROJECT_ID
├── deploy.sh                       # Idempotent deployment & teardown CLI
├── setup_logging_allowed_model.sh  # Original standalone Vertex allowlist + logging script
├── monitoring/
│   └── dashboard.json              # Native Cloud Monitoring dashboard (6 charts)
├── sql/
│   ├── token-usage-ge-baic.sql     # Per-user GE regular, overage & non-seat PAYG query
│   ├── token-usage-vertex-paygo.sql# Antigravity-filtered Direct-to-Vertex PayGo query
│   ├── token-usage-user.sql        # Backwards-compatible Vertex query (+ thoughtsTokenCount)
│   └── v_unified_token_usage.sql   # Unified BigQuery view normalizing both tracks
└── dashboard/
    ├── Dockerfile
    ├── requirements.txt
    ├── main.py                     # FastAPI API (Cloud Monitoring + BigQuery + readiness check)
    └── static/index.html           # Editorial web dashboard (CSV export, SQL viewer, charts)
```

---

## 1. Prerequisites

* **CLIs:** `gcloud`, `bq`, `curl`, `python3` (all preinstalled in Cloud Shell).
* **IAM Permissions (for running `deploy.sh`):**
  * `roles/serviceusage.serviceUsageAdmin` (enable required APIs)
  * `roles/logging.admin` (enable Log Analytics on `_Default` bucket & create linked BQ dataset)
  * `roles/bigquery.admin` (create datasets and `v_unified_token_usage` view)
  * `roles/monitoring.editor` (create/update Cloud Monitoring dashboard)
  * `roles/run.admin`, `roles/cloudbuild.builds.editor`, `roles/artifactregistry.admin`, `roles/iam.serviceAccountAdmin`, `roles/resourcemanager.projectIamAdmin` (deploy the Cloud Run UI & bind read-only SA roles)
  * Optional (only if `APPLY_ORG_POLICY=true`): `roles/orgpolicy.policyAdmin`
  * Optional (only if `ENABLE_VERTEX_LOGGING=true`): `roles/aiplatform.admin`
* **Runtime Service Account Permissions (created automatically by `deploy.sh`):**
  `agy-governance-ui@<PROJECT_ID>.iam.gserviceaccount.com` receives read-only roles only (`bigquery.jobUser`, `bigquery.dataViewer`, `monitoring.viewer`, `logging.viewer`, `discoveryengine.viewer`, `serviceusage.serviceUsageConsumer`).

---

## 2. Quickstart

```bash
cp config.env.example config.env
# Edit config.env and set PROJECT_ID (plus IAP_ACCESSORS or AUTH_MODE=iam if needed)

chmod +x deploy.sh
./deploy.sh
```

By default, `./deploy.sh` runs safely without modifying Organization Policies (`APPLY_ORG_POLICY=false`) or existing Vertex publisher model configs (`ENABLE_VERTEX_LOGGING=false`). To enable strict Vertex allowlisting and request-response BigQuery logging as well, set both flags to `true` in `config.env` or pass them inline:

```bash
APPLY_ORG_POLICY=true ENABLE_VERTEX_LOGGING=true ./deploy.sh
```

### Individual Subcommands

```bash
./deploy.sh governance   # Optional Org Policy + Vertex setPublisherModelConfig
./deploy.sh analytics    # Enable _Default Log Analytics, link agy_log_analytics, create SQL view
./deploy.sh monitoring   # Create/update native Cloud Monitoring dashboard
./deploy.sh dashboard    # Build via Cloud Build & deploy Cloud Run UI (IAP or IAM)
./deploy.sh verify       # Check BigQuery links, GE Metadata logging state, and dashboard URLs
./deploy.sh teardown     # Remove Cloud Run service, Monitoring dashboard, and UI SA (keeps BQ logs)
```

---

## 3. Enable Per-User GE Attribution (1-Click Console Step)

Cloud Monitoring BAIC metrics (`used_tokens_count`, `actual_overage_charge_usd`, `estimated_payg_cost_usd`, `quota_units_consumed_wtu`, `api_calls_count`) work automatically at the project level.

To also populate per-user `businessaicode.googleapis.com/inference_response` logs in BigQuery (`agy_log_analytics._Default`):

1. Open **Google Cloud Console -> Gemini Enterprise -> Settings -> AI developer tools -> Compliance**:
   `https://console.cloud.google.com/gemini-enterprise/settings?project=YOUR_PROJECT_ID`
2. Enable **Metadata logging**.

*(Keep prompt/response body logging disabled unless your compliance team explicitly requires it.)*

The web dashboard includes a live readiness card showing whether Metadata logging is enabled and links directly to that settings page if it is still off.

---

## 4. Authentication Modes & Local Development

### Cloud Run Authentication (`AUTH_MODE`)

* **`AUTH_MODE="iap"` (default):** Deploys Cloud Run with `--no-allow-unauthenticated --iap` and grants `roles/run.invoker` to the IAP service agent. Set `IAP_ACCESSORS` in `config.env` (comma-separated, e.g. `user:alice@example.com,domain:example.com`) to grant browser access, or manage IAP principals in Cloud Console.
* **`AUTH_MODE="iam"`:** Uses plain Cloud Run IAM (useful for projects without a GCP Organization). Open the dashboard locally over an authenticated tunnel:
  ```bash
  gcloud run services proxy agy-governance-dashboard \
    --region=us-central1 \
    --project=YOUR_PROJECT_ID
  ```

### Running the Dashboard Locally

```bash
cd dashboard
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt
export PROJECT_ID="YOUR_PROJECT_ID"
uvicorn main:app --reload --port 8080
```

---

## 5. Verification & Teardown

Check deployed resource status and URLs:

```bash
./deploy.sh verify
```

Remove the Cloud Run UI, Monitoring dashboard, and service account (BigQuery datasets and Org Policies are preserved):

```bash
./deploy.sh teardown
```

---

## Attribution

Forked from [adithaha/gcp-agy-governance](https://github.com/adithaha/gcp-agy-governance). The original Vertex AI model allowlist + request-response logging script remains available in [`setup_logging_allowed_model.sh`](./setup_logging_allowed_model.sh).
