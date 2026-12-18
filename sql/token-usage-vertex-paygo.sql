-- Direct-to-Vertex PayGo consumption filtered to Antigravity client labels.

SELECT
  DATE(logging_time) AS log_date,
  JSON_VALUE(metadata, '$.principal_email') AS user_email,
  COALESCE(JSON_VALUE(full_request, '$.labels.client'), 'vertex-direct') AS agy_client,
  REGEXP_REPLACE(model, r'^publishers/[^/]+/models/', '') AS model,
  COUNT(*) AS total_requests,
  SUM(SAFE_CAST(JSON_VALUE(full_response, '$.usageMetadata.promptTokenCount') AS INT64)) AS input_tokens,
  SUM(SAFE_CAST(JSON_VALUE(full_response, '$.usageMetadata.candidatesTokenCount') AS INT64)) AS output_tokens,
  IFNULL(SUM(SAFE_CAST(JSON_VALUE(full_response, '$.usageMetadata.thoughtsTokenCount') AS INT64)), 0) AS thoughts_tokens,
  IFNULL(SUM(SAFE_CAST(JSON_VALUE(full_response, '$.usageMetadata.cachedContentTokenCount') AS INT64)), 0) AS cached_tokens,
  SUM(SAFE_CAST(JSON_VALUE(full_response, '$.usageMetadata.totalTokenCount') AS INT64)) AS total_tokens
FROM `[PROJECT_ID].antigravity_logs.gemini_req_resp_logs`
WHERE STARTS_WITH(LOWER(COALESCE(JSON_VALUE(full_request, '$.labels.client'), '')), 'antigravity')
GROUP BY log_date, user_email, agy_client, model
ORDER BY log_date DESC, total_tokens DESC;
