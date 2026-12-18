-- Unified BigQuery view normalizing Direct-to-Vertex PayGo and Gemini Enterprise (BAIC) telemetry.

CREATE OR REPLACE VIEW `[PROJECT_ID].antigravity_logs.v_unified_token_usage` AS
SELECT
  logging_time AS log_time,
  DATE(logging_time) AS log_date,
  'DIRECT_VERTEX_PAYGO' AS source_track,
  'DIRECT_PAYGO' AS quota_type,
  JSON_VALUE(metadata, '$.principal_email') AS user_email,
  COALESCE(JSON_VALUE(full_request, '$.labels.client'), 'vertex-direct') AS client_name,
  CASE
    WHEN STARTS_WITH(model, 'publishers/anthropic/') THEN 'Anthropic'
    ELSE 'Google'
  END AS model_provider,
  REGEXP_REPLACE(model, r'^publishers/[^/]+/models/', '') AS model,
  STARTS_WITH(LOWER(COALESCE(JSON_VALUE(full_request, '$.labels.client'), '')), 'antigravity') AS is_antigravity_labeled,
  SAFE_CAST(JSON_VALUE(full_response, '$.usageMetadata.promptTokenCount') AS INT64) AS input_tokens,
  SAFE_CAST(JSON_VALUE(full_response, '$.usageMetadata.candidatesTokenCount') AS INT64) AS output_tokens,
  IFNULL(SAFE_CAST(JSON_VALUE(full_response, '$.usageMetadata.thoughtsTokenCount') AS INT64), 0) AS thoughts_tokens,
  IFNULL(SAFE_CAST(JSON_VALUE(full_response, '$.usageMetadata.cachedContentTokenCount') AS INT64), 0) AS cached_tokens,
  SAFE_CAST(JSON_VALUE(full_response, '$.usageMetadata.totalTokenCount') AS INT64) AS total_tokens,
  SAFE_CAST(JSON_VALUE(full_response, '$.usageMetadata.totalTokenCount') AS INT64) AS billable_payg_tokens,
  CAST(NULL AS INT64) AS wtu,
  CAST(NULL AS FLOAT64) AS est_payg_usd,
  CAST(NULL AS FLOAT64) AS actual_overage_usd
FROM `[PROJECT_ID].antigravity_logs.gemini_req_resp_logs`

UNION ALL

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
FROM `[PROJECT_ID].agy_log_analytics._Default`
WHERE log_id = 'businessaicode.googleapis.com/inference_response';
