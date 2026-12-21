"""Unified Antigravity & Gemini Enterprise Governance Dashboard API."""

from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
import os
from pathlib import Path
import re
from typing import Any

from fastapi import FastAPI, Query
from fastapi.responses import FileResponse
from fastapi.staticfiles import StaticFiles
from google.api_core.exceptions import NotFound
import google.auth
import google.auth.transport.requests
from google.cloud import bigquery
from google.cloud import monitoring_v3
from google.protobuf.timestamp_pb2 import Timestamp
import requests

_BQ_ID_RE = re.compile(r"^[A-Za-z0-9_.-]+$")


def _resolve_project_id() -> str:
  env_pid = os.environ.get("PROJECT_ID") or os.environ.get("GOOGLE_CLOUD_PROJECT")
  if env_pid and env_pid.strip() != "YOUR_PROJECT_ID":
    return env_pid.strip()
  _, detected = google.auth.default()
  if detected:
    return detected
  raise RuntimeError("Set PROJECT_ID or GOOGLE_CLOUD_PROJECT environment variable.")


def _validate_bq_id(value: str, name: str) -> str:
  cleaned = value.strip()
  if not _BQ_ID_RE.match(cleaned):
    raise ValueError(f"Invalid BigQuery identifier for {name}: {value!r}")
  return cleaned


PROJECT_ID = _resolve_project_id()
BQ_VERTEX_TABLE = _validate_bq_id(
    os.environ.get(
        "BQ_VERTEX_TABLE", f"{PROJECT_ID}.antigravity_logs.gemini_req_resp_logs"
    ),
    "BQ_VERTEX_TABLE",
)
BQ_BAIC_VIEW = _validate_bq_id(
    os.environ.get("BQ_BAIC_VIEW", f"{PROJECT_ID}.agy_log_analytics._Default"),
    "BQ_BAIC_VIEW",
)
BQ_UNIFIED_VIEW = _validate_bq_id(
    os.environ.get(
        "BQ_UNIFIED_VIEW", f"{PROJECT_ID}.antigravity_logs.v_unified_token_usage"
    ),
    "BQ_UNIFIED_VIEW",
)
VERTEX_CLIENT_PREFIX = (
    os.environ.get("VERTEX_CLIENT_PREFIX", "antigravity").strip().lower()
    or "antigravity"
)

STATIC_DIR = Path(__file__).parent / "static"

app = FastAPI(title="Antigravity & GE Governance Dashboard")
app.mount("/static", StaticFiles(directory=str(STATIC_DIR)), name="static")


def _get_bq_client() -> bigquery.Client:
  return bigquery.Client(project=PROJECT_ID)


def _extract_point_value(point: Any) -> float:
  val = point.value
  kind = val._pb.WhichOneof("value")
  if kind == "double_value":
    return float(val.double_value)
  if kind == "int64_value":
    return float(val.int64_value)
  return 0.0


def _fetch_ge_readiness() -> dict[str, Any]:
  """Checks DevToolsConfig on global location for Metadata logging status."""
  console_url = (
      f"https://console.cloud.google.com/gemini-enterprise/settings/ai-developer-tools?project={PROJECT_ID}"
  )
  result: dict[str, Any] = {
      "projectId": PROJECT_ID,
      "consoleSettingsUrl": console_url,
      "devToolsEnabled": None,
      "metadataLoggingEnabled": None,
      "promptAndResponseLoggingEnabled": None,
      "status": "unknown",
  }
  try:
    creds, _ = google.auth.default(
        scopes=["https://www.googleapis.com/auth/cloud-platform"]
    )
    creds.refresh(google.auth.transport.requests.Request())
    resp = requests.get(
        f"https://discoveryengine.googleapis.com/v1alpha/projects/{PROJECT_ID}/locations/global/devToolsConfig",
        headers={
            "Authorization": f"Bearer {creds.token}",
            "X-Goog-User-Project": PROJECT_ID,
        },
        timeout=8,
    )
    if resp.status_code == 200:
      data = resp.json()
      logging_cfg = data.get("loggingConfig") or {}
      result["devToolsEnabled"] = bool(data.get("devToolsEnabled", False))
      result["metadataLoggingEnabled"] = bool(
          logging_cfg.get("metadataLoggingEnabled", False)
      )
      result["promptAndResponseLoggingEnabled"] = bool(
          logging_cfg.get("promptAndResponseLoggingEnabled", False)
      )
      result["status"] = (
          "ready" if result["metadataLoggingEnabled"] else "metadata_logging_off"
      )
    elif resp.status_code in (401, 403, 404):
      result["status"] = "check_in_console"
      result["note"] = f"HTTP {resp.status_code} reading devToolsConfig"
    else:
      result["status"] = "error"
      result["note"] = f"HTTP {resp.status_code}: {resp.text[:200]}"
  except Exception as exc:  # pylint: disable=broad-except
    result["status"] = "error"
    result["note"] = str(exc)
  return result


def _list_metric_series(
    client: monitoring_v3.MetricServiceClient,
    metric_type: str,
    days: int,
) -> list[Any]:
  now = datetime.now(timezone.utc)
  start = now - timedelta(days=days)
  start_ts = Timestamp()
  start_ts.FromDatetime(start)
  end_ts = Timestamp()
  end_ts.FromDatetime(now)

  interval = monitoring_v3.TimeInterval(start_time=start_ts, end_time=end_ts)
  aggregation = monitoring_v3.Aggregation(
      alignment_period={"seconds": 86400},
      per_series_aligner=monitoring_v3.Aggregation.Aligner.ALIGN_SUM,
  )
  req = monitoring_v3.ListTimeSeriesRequest(
      name=f"projects/{PROJECT_ID}",
      filter=f'metric.type = "{metric_type}"',
      interval=interval,
      aggregation=aggregation,
      view=monitoring_v3.ListTimeSeriesRequest.TimeSeriesView.FULL,
  )
  return list(client.list_time_series(request=req))


def _fetch_baic_monitoring(days: int) -> dict[str, Any]:
  """Reads businessaicode.googleapis.com metrics from Cloud Monitoring."""
  try:
    client = monitoring_v3.MetricServiceClient()
    metrics_to_fetch = {
        "tokens": "businessaicode.googleapis.com/ai_dev_tools/used_tokens_count",
        "breakdown": "businessaicode.googleapis.com/ai_dev_tools/used_tokens_breakdown_count",
        "calls": "businessaicode.googleapis.com/ai_dev_tools/api_calls_count",
        "wtu": "businessaicode.googleapis.com/ai_dev_tools/quota_units_consumed_wtu",
        "est_payg": "businessaicode.googleapis.com/ai_dev_tools/estimated_payg_cost_usd",
        "actual_overage": "businessaicode.googleapis.com/ai_dev_tools/actual_overage_charge_usd",
    }
    raw: dict[str, list[Any]] = {}
    for key, mtype in metrics_to_fetch.items():
      try:
        raw[key] = _list_metric_series(client, mtype, days)
      except Exception:  # pylint: disable=broad-except
        raw[key] = []

    daily_map: dict[str, dict[str, float]] = {}
    model_map: dict[tuple[str, str, str, str], dict[str, Any]] = {}
    summary = {
        "total_tokens": 0,
        "regular_tokens": 0,
        "overage_tokens": 0,
        "input_tokens": 0,
        "output_tokens": 0,
        "cached_tokens": 0,
        "thoughts_tokens": 0,
        "total_wtu": 0,
        "api_calls": 0,
        "est_payg_usd": 0.0,
        "actual_overage_usd": 0.0,
        "cache_hit_rate_pct": 0.0,
    }

    def _ensure_day(d: str) -> dict[str, float]:
      if d not in daily_map:
        daily_map[d] = {
            "regular_tokens": 0.0,
            "overage_tokens": 0.0,
            "total_tokens": 0.0,
            "api_calls": 0.0,
        }
      return daily_map[d]

    def _ensure_model(labels: dict[str, str]) -> dict[str, Any]:
      key = (
          labels.get("model", "unknown"),
          labels.get("model_provider", "Google"),
          labels.get("quota_type", "UNKNOWN"),
          labels.get("client_name", "antigravity"),
      )
      if key not in model_map:
        model_map[key] = {
            "model": key[0],
            "model_provider": key[1],
            "quota_type": key[2],
            "client_name": key[3],
            "tokens": 0,
            "api_calls": 0,
            "wtu": 0,
            "est_payg_usd": 0.0,
            "actual_overage_usd": 0.0,
        }
      return model_map[key]

    for ts in raw["tokens"]:
      labels = dict(ts.metric.labels)
      qtype = labels.get("quota_type", "UNKNOWN")
      entry = _ensure_model(labels)
      for pt in ts.points:
        val = int(round(_extract_point_value(pt)))
        day = pt.interval.end_time.strftime("%Y-%m-%d")
        d = _ensure_day(day)
        d["total_tokens"] += val
        summary["total_tokens"] += val
        entry["tokens"] += val
        if qtype == "OVERAGE_QUOTA":
          summary["overage_tokens"] += val
          d["overage_tokens"] += val
        else:
          summary["regular_tokens"] += val
          d["regular_tokens"] += val

    for ts in raw["breakdown"]:
      labels = dict(ts.metric.labels)
      ttype = labels.get("token_type", "")
      for pt in ts.points:
        val = int(round(_extract_point_value(pt)))
        if ttype == "INPUT":
          summary["input_tokens"] += val
        elif ttype == "OUTPUT":
          summary["output_tokens"] += val
        elif ttype == "CACHED":
          summary["cached_tokens"] += val
        elif ttype == "THOUGHTS":
          summary["thoughts_tokens"] += val

    for ts in raw["calls"]:
      labels = dict(ts.metric.labels)
      model_key_labels = {
          "model": labels.get("model", "unknown"),
          "model_provider": labels.get("model_provider", "Google"),
          "quota_type": "ALL",
          "client_name": labels.get("client_name", "antigravity"),
      }
      for pt in ts.points:
        val = int(round(_extract_point_value(pt)))
        day = pt.interval.end_time.strftime("%Y-%m-%d")
        _ensure_day(day)["api_calls"] += val
        summary["api_calls"] += val
        matched = False
        for k, m in model_map.items():
          if (
              k[0] == model_key_labels["model"]
              and k[1] == model_key_labels["model_provider"]
              and k[3] == model_key_labels["client_name"]
          ):
            m["api_calls"] += val
            matched = True
            break
        if not matched:
          _ensure_model(model_key_labels)["api_calls"] += val

    for ts in raw["wtu"]:
      labels = dict(ts.metric.labels)
      entry = _ensure_model(labels)
      for pt in ts.points:
        val = int(round(_extract_point_value(pt)))
        summary["total_wtu"] += val
        entry["wtu"] += val

    for ts in raw["est_payg"]:
      labels = dict(ts.metric.labels)
      entry = _ensure_model(labels)
      for pt in ts.points:
        val = _extract_point_value(pt)
        summary["est_payg_usd"] += val
        entry["est_payg_usd"] += val

    for ts in raw["actual_overage"]:
      labels = dict(ts.metric.labels)
      overage_labels = {
          "model": labels.get("model", "unknown"),
          "model_provider": labels.get("model_provider", "Google"),
          "quota_type": "OVERAGE_QUOTA",
          "client_name": labels.get("client_name", "antigravity"),
      }
      entry = _ensure_model(overage_labels)
      for pt in ts.points:
        val = _extract_point_value(pt)
        summary["actual_overage_usd"] += val
        entry["actual_overage_usd"] += val

    if summary["input_tokens"] > 0:
      summary["cache_hit_rate_pct"] = round(
          (summary["cached_tokens"] / summary["input_tokens"]) * 100.0, 1
      )
    summary["est_payg_usd"] = round(summary["est_payg_usd"], 6)
    summary["actual_overage_usd"] = round(summary["actual_overage_usd"], 6)

    models_list = sorted(
        [
            {
                **m,
                "est_payg_usd": round(m["est_payg_usd"], 6),
                "actual_overage_usd": round(m["actual_overage_usd"], 6),
            }
            for m in model_map.values()
        ],
        key=lambda x: x["tokens"],
        reverse=True,
    )
    daily_list = [
        {
            "date": d,
            "regular_tokens": int(v["regular_tokens"]),
            "overage_tokens": int(v["overage_tokens"]),
            "total_tokens": int(v["total_tokens"]),
            "api_calls": int(v["api_calls"]),
        }
        for d, v in sorted(daily_map.items())
    ]
    return {
        "status": "ok",
        "summary": summary,
        "models": models_list,
        "daily": daily_list,
    }
  except Exception as exc:  # pylint: disable=broad-except
    return {
        "status": "error",
        "error": str(exc),
        "summary": {},
        "models": [],
        "daily": [],
    }


def _run_bq_rows(
    sql: str,
    days: int,
    extra_params: list[bigquery.ScalarQueryParameter] | None = None,
) -> dict[str, Any]:
  try:
    client = _get_bq_client()
    params = [bigquery.ScalarQueryParameter("days", "INT64", days)]
    if extra_params:
      params.extend(extra_params)
    job_config = bigquery.QueryJobConfig(query_parameters=params)
    rows = []
    for row in client.query(sql, job_config=job_config).result():
      rec = {}
      for k, v in row.items():
        if hasattr(v, "isoformat"):
          rec[k] = v.isoformat()
        else:
          rec[k] = v
      rows.append(rec)
    return {"status": "ok", "rows": rows}
  except NotFound as exc:
    return {"status": "not_configured", "note": str(exc), "rows": []}
  except Exception as exc:  # pylint: disable=broad-except
    return {"status": "error", "error": str(exc), "rows": []}


def _fetch_baic_user_logs(days: int) -> dict[str, Any]:
  sql = f"""
  SELECT
    DATE(timestamp) AS log_date,
    REGEXP_REPLACE(JSON_VALUE(labels.user_id), r'^[a-zA-Z]+:', '') AS user_email,
    COALESCE(JSON_VALUE(labels.client_name), 'antigravity') AS client_name,
    JSON_VALUE(labels.model) AS model,
    COALESCE(JSON_VALUE(labels.model_provider), 'Google') AS model_provider,
    COALESCE(JSON_VALUE(json_payload.metadata.quotaType), 'UNKNOWN') AS quota_type,
    COUNT(*) AS total_requests,
    SUM(SAFE_CAST(JSON_VALUE(json_payload.metadata.promptTokenCount) AS INT64)) AS input_tokens,
    SUM(SAFE_CAST(JSON_VALUE(json_payload.metadata.candidatesTokenCount) AS INT64)) AS output_tokens,
    IFNULL(SUM(SAFE_CAST(JSON_VALUE(json_payload.metadata.cachedContentTokenCount) AS INT64)), 0) AS cached_tokens,
    IFNULL(SUM(SAFE_CAST(JSON_VALUE(json_payload.metadata.thoughtsTokenCount) AS INT64)), 0) AS thoughts_tokens,
    SUM(SAFE_CAST(JSON_VALUE(json_payload.metadata.totalTokenCount) AS INT64)) AS total_tokens,
    SUM(IF(JSON_VALUE(json_payload.metadata.quotaType) = 'OVERAGE_QUOTA',
      SAFE_CAST(JSON_VALUE(json_payload.metadata.totalTokenCount) AS INT64), 0)) AS overage_tokens,
    IFNULL(SUM(SAFE_CAST(JSON_VALUE(json_payload.metadata.quotaUnitsConsumedWtu) AS INT64)), 0) AS total_wtu,
    ROUND(IFNULL(SUM(SAFE_CAST(JSON_VALUE(json_payload.metadata.estimatedPaygCostUsd) AS FLOAT64)), 0), 6) AS est_payg_usd,
    ROUND(IFNULL(SUM(SAFE_CAST(JSON_VALUE(json_payload.metadata.actualOverageChargeUsd) AS FLOAT64)), 0), 6) AS actual_overage_usd
  FROM `{BQ_BAIC_VIEW}`
  WHERE log_id = 'businessaicode.googleapis.com/inference_response'
    AND timestamp >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL @days DAY)
  GROUP BY log_date, user_email, client_name, model, model_provider, quota_type
  ORDER BY log_date DESC, total_tokens DESC
  LIMIT 500
  """
  return _run_bq_rows(sql, days)


def _fetch_vertex_paygo(days: int, agy_only: bool) -> dict[str, Any]:
  agy_filter = (
      "AND STARTS_WITH(LOWER(COALESCE(JSON_VALUE(full_request, '$.labels.client'), '')), @client_prefix)"
      if agy_only
      else ""
  )
  sql = f"""
  SELECT
    DATE(logging_time) AS log_date,
    JSON_VALUE(metadata, '$.principal_email') AS user_email,
    COALESCE(JSON_VALUE(full_request, '$.labels.client'), 'vertex-direct') AS agy_client,
    CASE
      WHEN STARTS_WITH(model, 'publishers/anthropic/') THEN 'Anthropic'
      ELSE 'Google'
    END AS model_provider,
    REGEXP_REPLACE(model, r'^publishers/[^/]+/models/', '') AS model,
    COUNT(*) AS total_requests,
    SUM(SAFE_CAST(JSON_VALUE(full_response, '$.usageMetadata.promptTokenCount') AS INT64)) AS input_tokens,
    SUM(SAFE_CAST(JSON_VALUE(full_response, '$.usageMetadata.candidatesTokenCount') AS INT64)) AS output_tokens,
    IFNULL(SUM(SAFE_CAST(JSON_VALUE(full_response, '$.usageMetadata.thoughtsTokenCount') AS INT64)), 0) AS thoughts_tokens,
    IFNULL(SUM(SAFE_CAST(JSON_VALUE(full_response, '$.usageMetadata.cachedContentTokenCount') AS INT64)), 0) AS cached_tokens,
    SUM(SAFE_CAST(JSON_VALUE(full_response, '$.usageMetadata.totalTokenCount') AS INT64)) AS total_tokens
  FROM `{BQ_VERTEX_TABLE}`
  WHERE logging_time >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL @days DAY)
    {agy_filter}
  GROUP BY log_date, user_email, agy_client, model_provider, model
  ORDER BY log_date DESC, total_tokens DESC
  LIMIT 500
  """
  params = (
      [bigquery.ScalarQueryParameter("client_prefix", "STRING", VERTEX_CLIENT_PREFIX)]
      if agy_only
      else None
  )
  res = _run_bq_rows(sql, days, extra_params=params)
  rows = res.get("rows", [])
  summary = {
      "total_requests": sum(int(r.get("total_requests") or 0) for r in rows),
      "input_tokens": sum(int(r.get("input_tokens") or 0) for r in rows),
      "output_tokens": sum(int(r.get("output_tokens") or 0) for r in rows),
      "thoughts_tokens": sum(int(r.get("thoughts_tokens") or 0) for r in rows),
      "cached_tokens": sum(int(r.get("cached_tokens") or 0) for r in rows),
      "total_tokens": sum(int(r.get("total_tokens") or 0) for r in rows),
  }
  daily_map: dict[str, int] = {}
  for r in rows:
    d = str(r.get("log_date") or "")
    daily_map[d] = daily_map.get(d, 0) + int(r.get("total_tokens") or 0)
  res["summary"] = summary
  res["daily"] = [{"date": d, "total_tokens": t} for d, t in sorted(daily_map.items())]
  return res


def _fetch_unified_view(days: int, agy_only: bool) -> dict[str, Any]:
  agy_filter = "AND is_antigravity_labeled = TRUE" if agy_only else ""
  sql = f"""
  SELECT
    log_date,
    source_track,
    quota_type,
    user_email,
    client_name,
    model_provider,
    model,
    COUNT(*) AS total_requests,
    SUM(input_tokens) AS input_tokens,
    SUM(output_tokens) AS output_tokens,
    SUM(thoughts_tokens) AS thoughts_tokens,
    SUM(cached_tokens) AS cached_tokens,
    SUM(total_tokens) AS total_tokens,
    SUM(billable_payg_tokens) AS billable_payg_tokens,
    IFNULL(SUM(wtu), 0) AS total_wtu,
    ROUND(IFNULL(SUM(est_payg_usd), 0), 6) AS est_payg_usd,
    ROUND(IFNULL(SUM(actual_overage_usd), 0), 6) AS actual_overage_usd
  FROM `{BQ_UNIFIED_VIEW}`
  WHERE log_time >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL @days DAY)
    {agy_filter}
  GROUP BY log_date, source_track, quota_type, user_email, client_name, model_provider, model
  ORDER BY log_date DESC, total_tokens DESC
  LIMIT 500
  """
  return _run_bq_rows(sql, days)


def _merge_unified_fallback(
    baic_logs: dict[str, Any], vertex_paygo: dict[str, Any]
) -> dict[str, Any]:
  merged: list[dict[str, Any]] = []
  for r in baic_logs.get("rows", []):
    merged.append({
        "log_date": r.get("log_date"),
        "source_track": "GE_BAIC",
        "quota_type": r.get("quota_type", "UNKNOWN"),
        "user_email": r.get("user_email"),
        "client_name": r.get("client_name", "antigravity"),
        "model_provider": r.get("model_provider", "Google"),
        "model": r.get("model"),
        "total_requests": r.get("total_requests", 0),
        "input_tokens": r.get("input_tokens", 0),
        "output_tokens": r.get("output_tokens", 0),
        "thoughts_tokens": r.get("thoughts_tokens", 0),
        "cached_tokens": r.get("cached_tokens", 0),
        "total_tokens": r.get("total_tokens", 0),
        "billable_payg_tokens": r.get("overage_tokens", 0),
        "total_wtu": r.get("total_wtu", 0),
        "est_payg_usd": r.get("est_payg_usd", 0.0),
        "actual_overage_usd": r.get("actual_overage_usd", 0.0),
    })
  for r in vertex_paygo.get("rows", []):
    merged.append({
        "log_date": r.get("log_date"),
        "source_track": "DIRECT_VERTEX_PAYGO",
        "quota_type": "DIRECT_PAYGO",
        "user_email": r.get("user_email"),
        "client_name": r.get("agy_client", "vertex-direct"),
        "model_provider": r.get("model_provider", "Google"),
        "model": r.get("model"),
        "total_requests": r.get("total_requests", 0),
        "input_tokens": r.get("input_tokens", 0),
        "output_tokens": r.get("output_tokens", 0),
        "thoughts_tokens": r.get("thoughts_tokens", 0),
        "cached_tokens": r.get("cached_tokens", 0),
        "total_tokens": r.get("total_tokens", 0),
        "billable_payg_tokens": r.get("total_tokens", 0),
        "total_wtu": 0,
        "est_payg_usd": 0.0,
        "actual_overage_usd": 0.0,
    })
  merged.sort(
      key=lambda x: (str(x.get("log_date") or ""), int(x.get("total_tokens") or 0)),
      reverse=True,
  )
  return {"status": "ok", "source": "merged_fallback", "rows": merged[:500]}


@app.get("/healthz")
def healthz() -> dict[str, str]:
  return {"status": "ok", "project_id": PROJECT_ID}


@app.get("/api/overview")
def overview(
    days: int = Query(default=30, ge=1, le=365),
    agy_only: bool = Query(default=True),
) -> dict[str, Any]:
  with ThreadPoolExecutor(max_workers=5) as pool:
    fut_ready = pool.submit(_fetch_ge_readiness)
    fut_mon = pool.submit(_fetch_baic_monitoring, days)
    fut_baic = pool.submit(_fetch_baic_user_logs, days)
    fut_vtx = pool.submit(_fetch_vertex_paygo, days, agy_only)
    fut_uni = pool.submit(_fetch_unified_view, days, agy_only)

    readiness = fut_ready.result()
    baic_monitoring = fut_mon.result()
    baic_logs = fut_baic.result()
    vertex_paygo = fut_vtx.result()
    unified = fut_uni.result()

  if unified.get("status") == "not_configured":
    unified = _merge_unified_fallback(baic_logs, vertex_paygo)

  return {
      "project_id": PROJECT_ID,
      "days": days,
      "agy_only": agy_only,
      "generated_at": datetime.now(timezone.utc).isoformat(),
      "config": {
          "bq_vertex_table": BQ_VERTEX_TABLE,
          "bq_baic_view": BQ_BAIC_VIEW,
          "bq_unified_view": BQ_UNIFIED_VIEW,
          "vertex_client_prefix": VERTEX_CLIENT_PREFIX,
      },
      "readiness": readiness,
      "baic_monitoring": baic_monitoring,
      "baic_logs": baic_logs,
      "vertex_paygo": vertex_paygo,
      "unified": unified,
  }


@app.get("/")
def index() -> FileResponse:
  return FileResponse(str(STATIC_DIR / "index.html"))
