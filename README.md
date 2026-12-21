# Antigravity & Gemini Enterprise AI Governance

Fork of [adithaha/gcp-agy-governance](https://github.com/adithaha/gcp-agy-governance) extended to monitor **both**:

1. **Gemini Enterprise (`businessaicode.googleapis.com` / BAIC)** — Seat-included usage (`REGULAR_QUOTA`), seat overages (`OVERAGE_QUOTA`), and non-seat GE Pay-As-You-Go (`OVERAGE_QUOTA`).
2. **Direct-to-Vertex PayGo (`aiplatform.googleapis.com`)** — Direct Vertex AI Publisher Model usage via BigQuery Request-Response logging (`antigravity_logs.gemini_req_resp_logs`).

It ships with a single-command deployment CLI (`deploy.sh`), a minimalist Cloud Run web UI protected by Identity-Aware Proxy (IAP) or Cloud Run IAM, a native 6-panel Cloud Monitoring dashboard (`monitoring/dashboard.json`), and unified BigQuery SQL views/queries (`sql/`).

---

## 1-Command Deploy

[![Open in Cloud Shell](https://gstatic.com/cloudssh/images/open-btn.svg)](https://shell.cloud.google.com/cloudshell/editor?cloudshell_git_repo=https://github.com/eazyCee/gcp-agy-governance)

```bash
git clone https://github.com/eazyCee/gcp-agy-governance.git && cd gcp-agy-governance && ./deploy.sh --project YOUR_PROJECT_ID
```

If you already set your active project in Cloud Shell (`gcloud config set project YOUR_PROJECT_ID`), run `./deploy.sh` with no arguments:

```bash
git clone https://github.com/eazyCee/gcp-agy-governance.git && cd gcp-agy-governance && ./deploy.sh
```

By default, `./deploy.sh`:
* Upgrades `_Default` log bucket to Log Analytics and links `agy_log_analytics._Default`
* Creates the unified BigQuery view `antigravity_logs.v_unified_token_usage`
* Creates or updates the 6-chart native Cloud Monitoring dashboard
* Builds the web UI via a dedicated least-privilege Cloud Build service account (compatible with enterprise org policies that restrict default service account grants) and deploys it to Cloud Run behind IAP, automatically granting IAP access to your active `gcloud` user account
* Leaves existing Org Policies and Vertex publisher model configs untouched unless you pass `--with-governance` or `--with-vertex-logging`

### Common CLI Options

```bash
./deploy.sh --project YOUR_PROJECT_ID --auth iam                      # IAM-only Cloud Run (no GCP Org / IAP required)
./deploy.sh --project YOUR_PROJECT_ID --iap-accessors "domain:example.com,user:alice@example.com"
./deploy.sh --project YOUR_PROJECT_ID --with-governance               # Also apply Vertex allowedModels Org Policy + BQ req/resp logging
./deploy.sh --project YOUR_PROJECT_ID --with-vertex-logging           # Enable Vertex req/resp logging without Org Policy
./deploy.sh --project YOUR_PROJECT_ID --region europe-west1           # Deploy Cloud Run & Artifact Registry in another region
```

You can also copy `config.env.example` to `config.env` (git-ignored) if you want persistent settings across runs.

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
├── config.env.example              # Optional persistent config template (copy to config.env)
├── deploy.sh                       # 1-command idempotent deployment & teardown CLI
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
  * `roles/run.admin`, `roles/cloudbuild.builds.editor`, `roles/artifactregistry.admin`, `roles/storage.admin`, `roles/iam.serviceAccountAdmin`, `roles/resourcemanager.projectIamAdmin` (provision UI + builder SAs, build image, and deploy Cloud Run)
  * Optional (only if `--with-governance`): `roles/orgpolicy.policyAdmin`
  * Optional (only if `--with-governance` or `--with-vertex-logging`): `roles/aiplatform.admin`
  * **For enabling GE Metadata logging in Console:** `roles/discoveryengine.agentspaceAdmin`
* **Runtime Service Accounts Created Automatically by `deploy.sh`:**
  * `agy-governance-ui@<PROJECT_ID>.iam.gserviceaccount.com` — read-only runtime roles only (`bigquery.jobUser`, `bigquery.dataViewer`, `monitoring.viewer`, `logging.viewer`, `discoveryengine.viewer`, `serviceusage.serviceUsageConsumer`).
  * `agy-governance-ui-builder@<PROJECT_ID>.iam.gserviceaccount.com` — scoped build roles only (`logging.logWriter`, `artifactregistry.writer`, `storage.admin`).

---

## 2. Subcommands

Run individual stages at any time:

```bash
./deploy.sh governance --project YOUR_PROJECT_ID --with-governance   # Org Policy + Vertex req/resp logging
./deploy.sh analytics  --project YOUR_PROJECT_ID                     # Log Analytics bucket + linked BQ + unified view
./deploy.sh monitoring --project YOUR_PROJECT_ID                     # Create/update native Cloud Monitoring dashboard
./deploy.sh dashboard  --project YOUR_PROJECT_ID                     # Cloud Build + Cloud Run UI (IAP or IAM)
./deploy.sh verify     --project YOUR_PROJECT_ID                     # Check BigQuery links, GE Metadata logging, & URLs
./deploy.sh teardown   --project YOUR_PROJECT_ID --yes               # Remove Cloud Run, dashboard, and SAs (keeps BQ logs)
```

---

## 3. Enable Per-User GE Attribution (1-Click Console Step)

Cloud Monitoring BAIC metrics (`used_tokens_count`, `actual_overage_charge_usd`, `estimated_payg_cost_usd`, `quota_units_consumed_wtu`, `api_calls_count`) work automatically at the project level.

To also populate per-user `businessaicode.googleapis.com/inference_response` logs in BigQuery (`agy_log_analytics._Default`):

1. Open **Google Cloud Console -> Gemini Enterprise -> Settings -> AI developer tools**:
   `https://console.cloud.google.com/gemini-enterprise/settings/ai-developer-tools?project=YOUR_PROJECT_ID`
2. Under **Compliance**, click **Edit** and turn on **Metadata logging** (requires `roles/discoveryengine.agentspaceAdmin`).

*(Keep prompt/response body logging disabled unless your compliance team explicitly requires it.)*

The web dashboard includes a live readiness card showing whether Metadata logging is enabled and links directly to that **AI developer tools** tab.

---

## 4. Authentication Modes & Local Development

### Cloud Run Authentication (`AUTH_MODE` / `--auth`)

* **`iap` (default):** Deploys Cloud Run with `--no-allow-unauthenticated --iap`, grants `roles/run.invoker` to the IAP service agent, and grants `roles/iap.httpsResourceAccessor` to `IAP_ACCESSORS` (or automatically to your active `gcloud` user account when omitted; pass `--iap-accessors none` to skip).
* **`iam`:** Uses Cloud Run IAM-only (useful for projects without a GCP Organization). Open the dashboard locally over an authenticated tunnel:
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

## 5. Attribution

Forked from [adithaha/gcp-agy-governance](https://github.com/adithaha/gcp-agy-governance). The original Vertex AI model allowlist + request-response logging script remains available in [`setup_logging_allowed_model.sh`](./setup_logging_allowed_model.sh).
