-- Gemini Enterprise (businessaicode.googleapis.com) per-user regular, seat overage,
-- and non-seat GE Pay-As-You-Go usage from the Linked Log Analytics dataset.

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
FROM `[PROJECT_ID].agy_log_analytics._Default`
WHERE log_id = 'businessaicode.googleapis.com/inference_response'
  AND timestamp >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 30 DAY)
GROUP BY log_date, user_email, client_name, model, model_provider, quota_type
ORDER BY log_date DESC, total_tokens DESC;
