#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

DASHBOARD_DISPLAY_NAME="Antigravity & GE Token Governance (BAIC + Direct Vertex)"
ALLOWED_MODELS=(
  "gemini-4-hydrogen"
  "gemini-3.8-flash"
  "gemini-3.7-flash"
  "gemini-3.5-flash"
  "gemini-3.5-flash-lite"
  "gemini-3.1-flash-lite"
  "gemini-3.1-pro-preview"
  "gemini-2.5-pro"
  "gemini-2.5-flash"
  "gemini-2.5-flash-lite"
)

usage() {
  cat <<EOF
Usage: ./deploy.sh [command] [options]

Commands:
  all          Run governance (if enabled), analytics, monitoring, dashboard, and verify (default)
  governance   Apply Vertex AI allowedModels Org Policy and/or request-response logging
  analytics    Upgrade _Default log bucket to Log Analytics, link BQ dataset, and create unified view
  monitoring   Create or update the native Cloud Monitoring dashboard
  dashboard    Build and deploy the Cloud Run web UI (AUTH_MODE=iap|iam)
  verify       Check readiness of BigQuery datasets, GE Metadata logging, Monitoring, and Cloud Run
  teardown     Delete Cloud Run service, Monitoring dashboard, and UI/build service accounts (keeps BQ logs)
  help         Show this help text

Options:
  -p, --project <id>         GCP project ID (defaults to config.env, PROJECT_ID env, or active gcloud project)
  -r, --region <region>      Cloud Run / Cloud Build / Artifact Registry region (default: us-central1)
      --auth <iap|iam>       Dashboard auth mode (default: iap)
      --iap-accessors <csv>  Comma-separated IAP principals, or "none" to skip (defaults to active gcloud user)
      --with-governance      Enable BOTH Org Policy allowlist and Vertex Request-Response BQ logging
      --with-vertex-logging  Enable Vertex Request-Response BQ logging (without Org Policy)
  -y, --yes                  Skip confirmation prompt during teardown
  -h, --help                 Show this help text

Examples:
  ./deploy.sh --project my-gcp-project
  ./deploy.sh --project my-gcp-project --auth iam
  ./deploy.sh --project my-gcp-project --with-governance --iap-accessors "domain:example.com"
  ./deploy.sh teardown --project my-gcp-project --yes
EOF
}

COMMAND="all"
AUTO_YES="false"
_CLI_PROJECT_ID=""
_CLI_REGION=""
_CLI_AUTH_MODE=""
_CLI_IAP_ACCESSORS=""
_CLI_APPLY_ORG_POLICY=""
_CLI_ENABLE_VERTEX_LOGGING=""

while [ $# -gt 0 ]; do
  case "$1" in
    all|governance|analytics|monitoring|dashboard|verify|teardown)
      COMMAND="$1"
      shift
      ;;
    -p|--project)
      [ $# -lt 2 ] && { echo "Error: $1 requires a value." >&2; exit 1; }
      _CLI_PROJECT_ID="$2"
      shift 2
      ;;
    --project=*)
      _CLI_PROJECT_ID="${1#*=}"
      shift
      ;;
    -r|--region)
      [ $# -lt 2 ] && { echo "Error: $1 requires a value." >&2; exit 1; }
      _CLI_REGION="$2"
      shift 2
      ;;
    --region=*)
      _CLI_REGION="${1#*=}"
      shift
      ;;
    --auth)
      [ $# -lt 2 ] && { echo "Error: $1 requires a value." >&2; exit 1; }
      _CLI_AUTH_MODE="$2"
      shift 2
      ;;
    --auth=*)
      _CLI_AUTH_MODE="${1#*=}"
      shift
      ;;
    --iap-accessors)
      [ $# -lt 2 ] && { echo "Error: $1 requires a value." >&2; exit 1; }
      _CLI_IAP_ACCESSORS="$2"
      shift 2
      ;;
    --iap-accessors=*)
      _CLI_IAP_ACCESSORS="${1#*=}"
      shift
      ;;
    --with-governance)
      _CLI_APPLY_ORG_POLICY="true"
      _CLI_ENABLE_VERTEX_LOGGING="true"
      shift
      ;;
    --with-vertex-logging)
      _CLI_ENABLE_VERTEX_LOGGING="true"
      shift
      ;;
    -y|--yes)
      AUTO_YES="true"
      shift
      ;;
    -h|--help|help)
      usage
      exit 0
      ;;
    *)
      echo "Error: Unknown argument '$1'" >&2
      usage >&2
      exit 1
      ;;
  esac
done

CONFIG_KEYS=(
  PROJECT_ID REGION BQ_LOCATION VERTEX_LOCATION
  BQ_DATASET BQ_TABLE LINKED_DATASET
  SERVICE_NAME SA_NAME AR_REPO
  APPLY_ORG_POLICY ENABLE_VERTEX_LOGGING ENABLE_GE_LOG_ANALYTICS
  DEPLOY_MONITORING_DASHBOARD DEPLOY_UI
  AUTH_MODE IAP_ACCESSORS VERTEX_CLIENT_PREFIX
)

# Preserve explicit shell environment overrides over config.env values.
for _k in "${CONFIG_KEYS[@]}"; do
  if [ -n "${!_k+x}" ]; then
    printf -v "_PRE_${_k}" '%s' "${!_k}"
    printf -v "_HAS_${_k}" '%s' "1"
  fi
done

if [ -f "${SCRIPT_DIR}/config.env" ]; then
  set -a
  # shellcheck disable=SC1091
  source "${SCRIPT_DIR}/config.env"
  set +a
fi

for _k in "${CONFIG_KEYS[@]}"; do
  _has="_HAS_${_k}"
  _val="_PRE_${_k}"
  if [ -n "${!_has:-}" ]; then
    export "${_k}=${!_val}"
  fi
done

# CLI flags take highest precedence.
[ -n "${_CLI_PROJECT_ID}" ] && PROJECT_ID="${_CLI_PROJECT_ID}"
[ -n "${_CLI_REGION}" ] && REGION="${_CLI_REGION}"
[ -n "${_CLI_AUTH_MODE}" ] && AUTH_MODE="${_CLI_AUTH_MODE}"
[ -n "${_CLI_IAP_ACCESSORS}" ] && IAP_ACCESSORS="${_CLI_IAP_ACCESSORS}"
[ -n "${_CLI_APPLY_ORG_POLICY}" ] && APPLY_ORG_POLICY="${_CLI_APPLY_ORG_POLICY}"
[ -n "${_CLI_ENABLE_VERTEX_LOGGING}" ] && ENABLE_VERTEX_LOGGING="${_CLI_ENABLE_VERTEX_LOGGING}"

PROJECT_ID="${PROJECT_ID:-YOUR_PROJECT_ID}"
REGION="${REGION:-us-central1}"
BQ_LOCATION="${BQ_LOCATION:-US}"
VERTEX_LOCATION="${VERTEX_LOCATION:-global}"
BQ_DATASET="${BQ_DATASET:-antigravity_logs}"
BQ_TABLE="${BQ_TABLE:-gemini_req_resp_logs}"
LINKED_DATASET="${LINKED_DATASET:-agy_log_analytics}"
SERVICE_NAME="${SERVICE_NAME:-agy-governance-dashboard}"
SA_NAME="${SA_NAME:-agy-governance-ui}"
AR_REPO="${AR_REPO:-agy-governance}"

APPLY_ORG_POLICY="${APPLY_ORG_POLICY:-false}"
ENABLE_VERTEX_LOGGING="${ENABLE_VERTEX_LOGGING:-false}"
ENABLE_GE_LOG_ANALYTICS="${ENABLE_GE_LOG_ANALYTICS:-true}"
DEPLOY_MONITORING_DASHBOARD="${DEPLOY_MONITORING_DASHBOARD:-true}"
DEPLOY_UI="${DEPLOY_UI:-true}"
AUTH_MODE="${AUTH_MODE:-iap}"
IAP_ACCESSORS="${IAP_ACCESSORS:-}"
VERTEX_CLIENT_PREFIX="${VERTEX_CLIENT_PREFIX:-antigravity}"

require_tools() {
  for tool in gcloud bq curl python3; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
      echo "Error: Required CLI '${tool}' not found in PATH." >&2
      exit 1
    fi
  done
}

retry_cmd() {
  local attempts="$1"
  local sleep_secs="$2"
  shift 2
  local i=1
  while true; do
    if "$@"; then
      return 0
    fi
    if [ "${i}" -ge "${attempts}" ]; then
      return 1
    fi
    echo "   -> Retrying in ${sleep_secs}s (attempt ${i}/${attempts})..." >&2
    sleep "${sleep_secs}"
    i=$((i + 1))
  done
}

check_project() {
  if [ -z "${PROJECT_ID}" ] || [ "${PROJECT_ID}" = "YOUR_PROJECT_ID" ]; then
    local detected
    detected="$(gcloud config get-value project 2>/dev/null || true)"
    if [ -n "${detected}" ] && [ "${detected}" != "(unset)" ]; then
      PROJECT_ID="${detected}"
      echo "==> Auto-detected active gcloud project: ${PROJECT_ID}"
    else
      echo "Error: No GCP project specified. Run './deploy.sh --project YOUR_PROJECT_ID' or set PROJECT_ID." >&2
      exit 1
    fi
  fi
  PROJECT_NUMBER="$(gcloud projects describe "${PROJECT_ID}" --format='value(projectNumber)')"
  SA_EMAIL="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
  BUILD_SA_NAME="${SA_NAME}-builder"
  BUILD_SA_EMAIL="${BUILD_SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
}

ensure_bq_dataset() {
  if ! bq --project_id="${PROJECT_ID}" show "${BQ_DATASET}" >/dev/null 2>&1; then
    echo "   -> Creating BigQuery dataset ${PROJECT_ID}:${BQ_DATASET} (${BQ_LOCATION})..."
    retry_cmd 4 5 bq --project_id="${PROJECT_ID}" mk --dataset --location="${BQ_LOCATION}" "${PROJECT_ID}:${BQ_DATASET}" >/dev/null
  fi
}

find_dashboard_info() {
  local raw
  raw="$(gcloud monitoring dashboards list --project="${PROJECT_ID}" --format=json 2>/dev/null || true)"
  printf '%s' "${raw}" | python3 -c '
import json, sys
target = sys.argv[1]
body = sys.stdin.read().strip()
items = json.loads(body) if body else []
for d in items:
    if d.get("displayName") == target:
        print(d.get("name", ""))
        print(d.get("etag", ""))
        break
' "${DASHBOARD_DISPLAY_NAME}"
}

stage_governance() {
  echo "==> [governance] Checking Vertex AI governance settings..."
  local apis=(aiplatform.googleapis.com bigquery.googleapis.com)
  if [ "${APPLY_ORG_POLICY}" = "true" ]; then
    apis+=(orgpolicy.googleapis.com)
  fi
  gcloud services enable "${apis[@]}" --project="${PROJECT_ID}"

  if [ "${APPLY_ORG_POLICY}" = "true" ]; then
    echo "   -> Applying Org Policy constraints/vertexai.allowedModels on ${PROJECT_ID}..."
    local policy_file
    policy_file="$(mktemp /tmp/vertexai_allowed_models.XXXXXX.yaml)"
    {
      echo "name: projects/${PROJECT_ID}/policies/vertexai.allowedModels"
      echo "spec:"
      echo "  rules:"
      echo "    - values:"
      echo "        allowedValues:"
      for model in "${ALLOWED_MODELS[@]}"; do
        echo "          - is:publishers/google/models/${model}:predict"
      done
    } > "${policy_file}"
    retry_cmd 4 5 gcloud org-policies set-policy "${policy_file}" --project="${PROJECT_ID}"
    rm -f "${policy_file}"
  else
    echo "   -> Skipping Org Policy (APPLY_ORG_POLICY=false)."
  fi

  ensure_bq_dataset

  if [ "${ENABLE_VERTEX_LOGGING}" = "true" ]; then
    echo "   -> Enabling Vertex AI Request-Response Logging (${VERTEX_LOCATION}) -> ${BQ_DATASET}.${BQ_TABLE}..."
    local access_token endpoint bq_uri
    access_token="$(gcloud auth print-access-token)"
    if [ "${VERTEX_LOCATION}" = "global" ]; then
      endpoint="https://aiplatform.googleapis.com"
    else
      endpoint="https://${VERTEX_LOCATION}-aiplatform.googleapis.com"
    fi
    bq_uri="bq://${PROJECT_ID}.${BQ_DATASET}.${BQ_TABLE}"
    for model in "${ALLOWED_MODELS[@]}"; do
      echo "      * ${model}"
      curl -fsS -X POST \
        -H "Authorization: Bearer ${access_token}" \
        -H "Content-Type: application/json" \
        "${endpoint}/v1beta1/projects/${PROJECT_ID}/locations/${VERTEX_LOCATION}/publishers/google/models/${model}:setPublisherModelConfig" \
        -d "{\"publisherModelConfig\":{\"loggingConfig\":{\"enabled\":true,\"samplingRate\":1.0,\"bigqueryDestination\":{\"outputUri\":\"${bq_uri}\"},\"enableOtelLogging\":true}}}" >/dev/null
    done
  else
    echo "   -> Skipping Vertex Request-Response Logging (ENABLE_VERTEX_LOGGING=false)."
  fi
}

stage_analytics() {
  echo "==> [analytics] Configuring Log Analytics & BigQuery views..."
  gcloud services enable bigquery.googleapis.com logging.googleapis.com --project="${PROJECT_ID}"
  ensure_bq_dataset

  if [ "${ENABLE_GE_LOG_ANALYTICS}" = "true" ]; then
    local analytics_enabled
    analytics_enabled="$(gcloud logging buckets describe _Default --location=global --project="${PROJECT_ID}" --format='value(analyticsEnabled)' 2>/dev/null || true)"
    if [ "${analytics_enabled,,}" != "true" ]; then
      echo "   -> Upgrading _Default log bucket to Log Analytics (global)..."
      gcloud logging buckets update _Default --location=global --enable-analytics --project="${PROJECT_ID}"
    fi
    if ! gcloud logging links describe "${LINKED_DATASET}" --bucket=_Default --location=global --project="${PROJECT_ID}" >/dev/null 2>&1; then
      echo "   -> Creating linked BigQuery dataset ${LINKED_DATASET}..."
      gcloud logging links create "${LINKED_DATASET}" \
        --bucket=_Default \
        --location=global \
        --project="${PROJECT_ID}" \
        --description="Linked BQ dataset for Gemini Enterprise (BAIC) Observability Analytics"
    else
      echo "   -> Linked BigQuery dataset ${LINKED_DATASET} already exists."
    fi

    echo "   -> Waiting for linked view ${LINKED_DATASET}._Default in BigQuery..."
    local attempt=1
    while [ "${attempt}" -le 12 ]; do
      if bq --project_id="${PROJECT_ID}" show "${PROJECT_ID}:${LINKED_DATASET}._Default" >/dev/null 2>&1; then
        break
      fi
      sleep 5
      attempt=$((attempt + 1))
    done
  fi

  local has_vertex="false"
  local has_baic="false"
  bq --project_id="${PROJECT_ID}" show "${PROJECT_ID}:${BQ_DATASET}.${BQ_TABLE}" >/dev/null 2>&1 && has_vertex="true"
  bq --project_id="${PROJECT_ID}" show "${PROJECT_ID}:${LINKED_DATASET}._Default" >/dev/null 2>&1 && has_baic="true"

  if [ "${has_vertex}" = "true" ] && [ "${has_baic}" = "true" ]; then
    echo "   -> Creating/updating unified view ${BQ_DATASET}.v_unified_token_usage (GE BAIC + Direct Vertex)..."
    local unified_sql
    unified_sql="$(python3 - "${SCRIPT_DIR}/sql/v_unified_token_usage.sql" "${PROJECT_ID}" "${BQ_DATASET}" "${BQ_TABLE}" "${LINKED_DATASET}" "${VERTEX_CLIENT_PREFIX}" <<'PY'
import sys
path, pid, ds, tbl, linked, prefix = sys.argv[1:7]
with open(path, "r", encoding="utf-8") as fh:
    sql = fh.read()
sql = (
    sql.replace("[PROJECT_ID]", pid)
       .replace(".antigravity_logs.gemini_req_resp_logs", f".{ds}.{tbl}")
       .replace(".antigravity_logs.v_unified_token_usage", f".{ds}.v_unified_token_usage")
       .replace(".agy_log_analytics._Default", f".{linked}._Default")
       .replace("), 'antigravity')", f"), '{prefix.lower()}')")
)
print(sql)
PY
)"
    retry_cmd 4 5 bash -c 'printf "%s" "$1" | bq query --project_id="$2" --use_legacy_sql=false' _ "${unified_sql}" "${PROJECT_ID}"
  elif [ "${has_baic}" = "true" ]; then
    echo "   -> Direct Vertex table ${BQ_DATASET}.${BQ_TABLE} not created yet (appears after first Vertex logged call)."
    echo "   -> Creating GE-only ${BQ_DATASET}.v_unified_token_usage so BigQuery queries work immediately..."
    local ge_only_sql
    ge_only_sql="CREATE OR REPLACE VIEW \`${PROJECT_ID}.${BQ_DATASET}.v_unified_token_usage\` AS
SELECT
  timestamp AS log_time,
  DATE(timestamp) AS log_date,
  'GE_BAIC' AS source_track,
  COALESCE(JSON_VALUE(json_payload.metadata.quotaType), 'UNKNOWN') AS quota_type,
  REGEXP_REPLACE(JSON_VALUE(labels.user_id), r'^[a-zA-Z]+:', '') AS user_email,
  COALESCE(JSON_VALUE(labels.client_name), 'antigravity') AS client_name,
  COALESCE(JSON_VALUE(labels.model_provider), 'Google') AS model_provider,
  JSON_VALUE(labels.model) AS model,
  TRUE AS is_antigravity_labeled,
  SAFE_CAST(JSON_VALUE(json_payload.metadata.promptTokenCount) AS INT64) AS input_tokens,
  SAFE_CAST(JSON_VALUE(json_payload.metadata.candidatesTokenCount) AS INT64) AS output_tokens,
  IFNULL(SAFE_CAST(JSON_VALUE(json_payload.metadata.thoughtsTokenCount) AS INT64), 0) AS thoughts_tokens,
  IFNULL(SAFE_CAST(JSON_VALUE(json_payload.metadata.cachedContentTokenCount) AS INT64), 0) AS cached_tokens,
  SAFE_CAST(JSON_VALUE(json_payload.metadata.totalTokenCount) AS INT64) AS total_tokens,
  IF(JSON_VALUE(json_payload.metadata.quotaType) = 'OVERAGE_QUOTA',
     SAFE_CAST(JSON_VALUE(json_payload.metadata.totalTokenCount) AS INT64), 0) AS billable_payg_tokens,
  SAFE_CAST(JSON_VALUE(json_payload.metadata.quotaUnitsConsumedWtu) AS INT64) AS wtu,
  SAFE_CAST(JSON_VALUE(json_payload.metadata.estimatedPaygCostUsd) AS FLOAT64) AS est_payg_usd,
  SAFE_CAST(JSON_VALUE(json_payload.metadata.actualOverageChargeUsd) AS FLOAT64) AS actual_overage_usd
FROM \`${PROJECT_ID}.${LINKED_DATASET}._Default\`
WHERE log_id = 'businessaicode.googleapis.com/inference_response';"
    retry_cmd 4 5 bash -c 'printf "%s" "$1" | bq query --project_id="$2" --use_legacy_sql=false' _ "${ge_only_sql}" "${PROJECT_ID}"
  else
    echo "   -> Warning: Neither ${LINKED_DATASET}._Default nor ${BQ_DATASET}.${BQ_TABLE} is present yet; skipping v_unified_token_usage."
  fi
}

stage_monitoring() {
  echo "==> [monitoring] Deploying native Cloud Monitoring dashboard..."
  gcloud services enable monitoring.googleapis.com --project="${PROJECT_ID}"

  local match_info existing_name existing_etag tmp_json dash_id
  match_info="$(find_dashboard_info)"
  existing_name="$(echo "${match_info}" | sed -n '1p')"
  existing_etag="$(echo "${match_info}" | sed -n '2p')"

  if [ -n "${existing_name}" ]; then
    tmp_json="$(mktemp /tmp/monitoring_dashboard.XXXXXX.json)"
    python3 - "${SCRIPT_DIR}/monitoring/dashboard.json" "${existing_etag}" "${tmp_json}" <<'PY'
import json, sys
src, etag, dst = sys.argv[1:4]
with open(src, "r", encoding="utf-8") as fh:
    data = json.load(fh)
if etag:
    data["etag"] = etag
with open(dst, "w", encoding="utf-8") as fh:
    json.dump(data, fh, indent=2)
PY
    gcloud monitoring dashboards update "${existing_name}" \
      --project="${PROJECT_ID}" \
      --config-from-file="${tmp_json}" >/dev/null
    rm -f "${tmp_json}"
    dash_id="${existing_name##*/}"
    echo "   -> Updated dashboard: https://console.cloud.google.com/monitoring/dashboards/builder/${dash_id}?project=${PROJECT_ID}"
  else
    existing_name="$(gcloud monitoring dashboards create \
      --project="${PROJECT_ID}" \
      --config-from-file="${SCRIPT_DIR}/monitoring/dashboard.json" \
      --format='value(name)')"
    dash_id="${existing_name##*/}"
    echo "   -> Created dashboard: https://console.cloud.google.com/monitoring/dashboards/builder/${dash_id}?project=${PROJECT_ID}"
  fi
}

stage_dashboard() {
  if [ "${AUTH_MODE}" != "iap" ] && [ "${AUTH_MODE}" != "iam" ]; then
    echo "Error: Unsupported AUTH_MODE='${AUTH_MODE}'. Use 'iap' or 'iam'." >&2
    exit 1
  fi

  echo "==> [dashboard] Enabling APIs & provisioning Cloud Run UI (AUTH_MODE=${AUTH_MODE})..."
  local apis=(
    run.googleapis.com
    cloudbuild.googleapis.com
    artifactregistry.googleapis.com
    storage.googleapis.com
    monitoring.googleapis.com
    bigquery.googleapis.com
    logging.googleapis.com
    serviceusage.googleapis.com
  )
  if [ "${AUTH_MODE}" = "iap" ]; then
    apis+=(iap.googleapis.com cloudresourcemanager.googleapis.com)
  fi
  gcloud services enable "${apis[@]}" --project="${PROJECT_ID}"

  if ! gcloud iam service-accounts describe "${SA_EMAIL}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
    echo "   -> Creating read-only UI service account ${SA_EMAIL}..."
    gcloud iam service-accounts create "${SA_NAME}" \
      --project="${PROJECT_ID}" \
      --display-name="Antigravity & GE Governance Dashboard UI"
  fi

  echo "   -> Ensuring least-privilege read-only IAM bindings for ${SA_EMAIL}..."
  for role in \
    roles/bigquery.jobUser \
    roles/bigquery.dataViewer \
    roles/monitoring.viewer \
    roles/logging.viewer \
    roles/discoveryengine.viewer \
    roles/serviceusage.serviceUsageConsumer; do
    retry_cmd 5 5 gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
      --member="serviceAccount:${SA_EMAIL}" \
      --role="${role}" \
      --condition=None \
      --quiet >/dev/null
  done

  local build_sa_created="false"
  if ! gcloud iam service-accounts describe "${BUILD_SA_EMAIL}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
    echo "   -> Creating dedicated Cloud Build service account ${BUILD_SA_EMAIL}..."
    gcloud iam service-accounts create "${BUILD_SA_NAME}" \
      --project="${PROJECT_ID}" \
      --display-name="Antigravity & GE Governance Builder"
    build_sa_created="true"
  fi

  echo "   -> Ensuring minimal build IAM bindings for ${BUILD_SA_EMAIL}..."
  for role in \
    roles/logging.logWriter \
    roles/artifactregistry.writer \
    roles/storage.admin; do
    retry_cmd 5 5 gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
      --member="serviceAccount:${BUILD_SA_EMAIL}" \
      --role="${role}" \
      --condition=None \
      --quiet >/dev/null
  done
  if [ "${build_sa_created}" = "true" ]; then
    echo "   -> Waiting 15s for Cloud Build service account IAM propagation..."
    sleep 15
  fi

  if ! gcloud artifacts repositories describe "${AR_REPO}" --location="${REGION}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
    echo "   -> Creating Artifact Registry repo ${AR_REPO} in ${REGION}..."
    gcloud artifacts repositories create "${AR_REPO}" \
      --repository-format=docker \
      --location="${REGION}" \
      --project="${PROJECT_ID}" \
      --description="Antigravity & GE Governance Dashboard container images"
  fi

  local image="${REGION}-docker.pkg.dev/${PROJECT_ID}/${AR_REPO}/${SERVICE_NAME}:latest"
  echo "   -> Building container image via Cloud Build: ${image}"
  retry_cmd 2 20 gcloud builds submit "${SCRIPT_DIR}/dashboard" \
    --project="${PROJECT_ID}" \
    --region="${REGION}" \
    --service-account="projects/${PROJECT_ID}/serviceAccounts/${BUILD_SA_EMAIL}" \
    --default-buckets-behavior=regional-user-owned-bucket \
    --tag="${image}" \
    --quiet

  local env_vars="PROJECT_ID=${PROJECT_ID},BQ_VERTEX_TABLE=${PROJECT_ID}.${BQ_DATASET}.${BQ_TABLE},BQ_BAIC_VIEW=${PROJECT_ID}.${LINKED_DATASET}._Default,BQ_UNIFIED_VIEW=${PROJECT_ID}.${BQ_DATASET}.v_unified_token_usage,VERTEX_CLIENT_PREFIX=${VERTEX_CLIENT_PREFIX}"

  if [ "${AUTH_MODE}" = "iap" ]; then
    echo "   -> Deploying Cloud Run service ${SERVICE_NAME} behind IAP..."
    retry_cmd 3 10 gcloud beta run deploy "${SERVICE_NAME}" \
      --project="${PROJECT_ID}" \
      --region="${REGION}" \
      --image="${image}" \
      --service-account="${SA_EMAIL}" \
      --no-allow-unauthenticated \
      --iap \
      --cpu=1 --memory=512Mi --min-instances=0 --max-instances=3 \
      --set-env-vars="${env_vars}" \
      --quiet

    gcloud beta services identity create --service=iap.googleapis.com --project="${PROJECT_ID}" >/dev/null 2>&1 || true
    retry_cmd 6 5 gcloud run services add-iam-policy-binding "${SERVICE_NAME}" \
      --project="${PROJECT_ID}" \
      --region="${REGION}" \
      --member="serviceAccount:service-${PROJECT_NUMBER}@gcp-sa-iap.iam.gserviceaccount.com" \
      --role="roles/run.invoker" \
      --quiet >/dev/null

    local accessors="${IAP_ACCESSORS}"
    if [ -z "${accessors}" ]; then
      local active_account
      active_account="$(gcloud config get-value account 2>/dev/null || true)"
      if [[ "${active_account}" == *"@"* ]] && [[ "${active_account}" != *".gserviceaccount.com" ]]; then
        accessors="user:${active_account}"
      fi
    fi

    if [ -n "${accessors}" ] && [ "${accessors}" != "none" ]; then
      IFS=',' read -ra members <<< "${accessors}"
      for member in "${members[@]}"; do
        member="$(echo "${member}" | xargs)"
        [ -z "${member}" ] && continue
        echo "   -> Granting IAP access to ${member}..."
        retry_cmd 4 5 gcloud beta iap web add-iam-policy-binding \
          --resource-type=cloud-run \
          --service="${SERVICE_NAME}" \
          --region="${REGION}" \
          --project="${PROJECT_ID}" \
          --member="${member}" \
          --role="roles/iap.httpsResourceAccessor" \
          --quiet >/dev/null
      done
    else
      echo "   -> Note: No IAP accessors granted (--iap-accessors is empty/none). Grant access in Cloud Console IAP or set IAP_ACCESSORS."
    fi
  else
    echo "   -> Deploying Cloud Run service ${SERVICE_NAME} with IAM authentication..."
    retry_cmd 3 10 gcloud run deploy "${SERVICE_NAME}" \
      --project="${PROJECT_ID}" \
      --region="${REGION}" \
      --image="${image}" \
      --service-account="${SA_EMAIL}" \
      --no-allow-unauthenticated \
      --cpu=1 --memory=512Mi --min-instances=0 --max-instances=3 \
      --set-env-vars="${env_vars}" \
      --quiet
  fi

  local service_url
  service_url="$(gcloud run services describe "${SERVICE_NAME}" --project="${PROJECT_ID}" --region="${REGION}" --format='value(status.url)')"
  echo "   -> Dashboard URL: ${service_url}"
  if [ "${AUTH_MODE}" = "iam" ]; then
    echo "   -> Open locally via proxy:"
    echo "      gcloud run services proxy ${SERVICE_NAME} --region=${REGION} --project=${PROJECT_ID}"
  fi
  echo "   -> Enable per-user GE logs (1-click in Console):"
  echo "      https://console.cloud.google.com/gemini-enterprise/settings/ai-developer-tools?project=${PROJECT_ID}"
}

stage_verify() {
  echo "==> [verify] Checking governance & monitoring readiness for ${PROJECT_ID}..."

  if gcloud logging links describe "${LINKED_DATASET}" --bucket=_Default --location=global --project="${PROJECT_ID}" >/dev/null 2>&1; then
    echo "   [OK] Linked Log Analytics dataset: ${PROJECT_ID}.${LINKED_DATASET}._Default"
  else
    echo "   [MISSING] Linked Log Analytics dataset: ${LINKED_DATASET}"
  fi

  if bq --project_id="${PROJECT_ID}" show "${PROJECT_ID}:${BQ_DATASET}.v_unified_token_usage" >/dev/null 2>&1; then
    echo "   [OK] Unified BigQuery view: ${PROJECT_ID}.${BQ_DATASET}.v_unified_token_usage"
  else
    echo "   [PENDING] Unified view not created yet (${BQ_DATASET}.v_unified_token_usage)"
  fi

  if bq --project_id="${PROJECT_ID}" show "${PROJECT_ID}:${BQ_DATASET}.${BQ_TABLE}" >/dev/null 2>&1; then
    echo "   [OK] Direct Vertex logs table: ${PROJECT_ID}.${BQ_DATASET}.${BQ_TABLE}"
  else
    echo "   [PENDING] Direct Vertex table not populated yet (${BQ_DATASET}.${BQ_TABLE})"
  fi

  local token dev_resp meta_state
  token="$(gcloud auth print-access-token 2>/dev/null || true)"
  if [ -n "${token}" ]; then
    dev_resp="$(curl -sS -H "Authorization: Bearer ${token}" -H "X-Goog-User-Project: ${PROJECT_ID}" \
      "https://discoveryengine.googleapis.com/v1alpha/projects/${PROJECT_ID}/locations/global/devToolsConfig" 2>/dev/null || true)"
    meta_state="$(printf '%s' "${dev_resp}" | python3 -c '
import json, sys
try:
    raw = sys.stdin.read().strip()
    d = json.loads(raw) if raw else {}
    if not d or "error" in d:
        print("check_in_console")
    else:
        cfg = d.get("loggingConfig") or {}
        print("enabled" if cfg.get("metadataLoggingEnabled") else "disabled")
except Exception:
    print("check_in_console")
')"
    echo "   [INFO] GE Metadata Logging: ${meta_state} (https://console.cloud.google.com/gemini-enterprise/settings/ai-developer-tools?project=${PROJECT_ID})"
  fi

  local dash_name dash_id
  dash_name="$(find_dashboard_info | sed -n '1p')"
  if [ -n "${dash_name}" ]; then
    dash_id="${dash_name##*/}"
    echo "   [OK] Cloud Monitoring dashboard: https://console.cloud.google.com/monitoring/dashboards/builder/${dash_id}?project=${PROJECT_ID}"
  else
    echo "   [MISSING] Cloud Monitoring dashboard"
  fi

  local service_url
  service_url="$(gcloud run services describe "${SERVICE_NAME}" --project="${PROJECT_ID}" --region="${REGION}" --format='value(status.url)' 2>/dev/null || true)"
  if [ -n "${service_url}" ]; then
    echo "   [OK] Cloud Run UI (${AUTH_MODE}): ${service_url}"
  else
    echo "   [MISSING] Cloud Run service ${SERVICE_NAME} in ${REGION}"
  fi
}

stage_teardown() {
  if [ "${AUTO_YES}" != "true" ]; then
    read -r -p "Delete Cloud Run service '${SERVICE_NAME}', dashboard '${DASHBOARD_DISPLAY_NAME}', and SAs '${SA_EMAIL}', '${BUILD_SA_EMAIL}' in project '${PROJECT_ID}'? [y/N] " confirm
    case "${confirm}" in
      [yY]|[yY][eE][sS]) ;;
      *)
        echo "Aborted."
        exit 0
        ;;
    esac
  fi

  echo "==> [teardown] Removing UI, build SA, & dashboard resources from ${PROJECT_ID}..."
  if gcloud run services describe "${SERVICE_NAME}" --project="${PROJECT_ID}" --region="${REGION}" >/dev/null 2>&1; then
    gcloud run services delete "${SERVICE_NAME}" --project="${PROJECT_ID}" --region="${REGION}" --quiet
  fi

  local dash_name
  dash_name="$(find_dashboard_info | sed -n '1p')"
  if [ -n "${dash_name}" ]; then
    gcloud monitoring dashboards delete "${dash_name}" --project="${PROJECT_ID}" --quiet
  fi

  if gcloud iam service-accounts describe "${SA_EMAIL}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
    gcloud iam service-accounts delete "${SA_EMAIL}" --project="${PROJECT_ID}" --quiet
  fi

  if gcloud iam service-accounts describe "${BUILD_SA_EMAIL}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
    gcloud iam service-accounts delete "${BUILD_SA_EMAIL}" --project="${PROJECT_ID}" --quiet
  fi

  echo "==> Preserved BigQuery datasets (${BQ_DATASET}, ${LINKED_DATASET}), Artifact Registry (${AR_REPO}), and Org Policies."
  echo "    To delete datasets manually:"
  echo "      gcloud logging links delete ${LINKED_DATASET} --bucket=_Default --location=global --project=${PROJECT_ID}"
  echo "      bq rm -r -f -d ${PROJECT_ID}:${BQ_DATASET}"
}

require_tools
check_project

case "${COMMAND}" in
  all)
    if [ "${APPLY_ORG_POLICY}" = "true" ] || [ "${ENABLE_VERTEX_LOGGING}" = "true" ]; then
      stage_governance
    else
      echo "==> [governance] Skipped (APPLY_ORG_POLICY=false, ENABLE_VERTEX_LOGGING=false)."
    fi
    stage_analytics
    if [ "${DEPLOY_MONITORING_DASHBOARD}" = "true" ]; then
      stage_monitoring
    fi
    if [ "${DEPLOY_UI}" = "true" ]; then
      stage_dashboard
    fi
    stage_verify
    ;;
  governance)
    stage_governance
    ;;
  analytics)
    stage_analytics
    ;;
  monitoring)
    stage_monitoring
    ;;
  dashboard)
    stage_dashboard
    ;;
  verify)
    stage_verify
    ;;
  teardown)
    stage_teardown
    ;;
esac
