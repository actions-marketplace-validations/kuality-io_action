#!/usr/bin/env bash
set -euo pipefail

API="${KUALITY_URL}/api/v1"
AUTH="Authorization: Bearer ${KUALITY_API_KEY}"
TIMEOUT="${INPUT_TIMEOUT:-300}"

IFS=',' read -ra TYPES <<< "${INPUT_TYPES}"

echo "::group::Kuality — Triggering tests"
echo "Target: ${INPUT_URL}"
echo "Types:  ${INPUT_TYPES}"
echo "::endgroup::"

SCAN_IDS=()
for TYPE in "${TYPES[@]}"; do
  TYPE=$(echo "$TYPE" | xargs)
  RESPONSE=$(curl -sf -X POST "${API}/scans" \
    -H "${AUTH}" \
    -H "Content-Type: application/json" \
    -d "{\"target\": \"${INPUT_URL}\", \"scan_type\": \"${TYPE}\"}" 2>&1) || {
    echo "::error::Failed to trigger ${TYPE} test: ${RESPONSE}"
    exit 1
  }
  SCAN_ID=$(echo "$RESPONSE" | jq -r '.scan_id')
  echo "Triggered ${TYPE} test: ${SCAN_ID}"
  SCAN_IDS+=("${SCAN_ID}")
done

echo "::group::Kuality — Waiting for results"
ELAPSED=0
POLL_INTERVAL=5
ALL_DONE=false

while [ "$ELAPSED" -lt "$TIMEOUT" ]; do
  ALL_DONE=true
  for SCAN_ID in "${SCAN_IDS[@]}"; do
    STATUS=$(curl -sf -H "${AUTH}" "${API}/scans/${SCAN_ID}" | jq -r '.status')
    if [ "$STATUS" = "completed" ] || [ "$STATUS" = "failed" ] || [ "$STATUS" = "timeout" ]; then
      continue
    fi
    ALL_DONE=false
  done

  if [ "$ALL_DONE" = true ]; then
    break
  fi

  sleep "$POLL_INTERVAL"
  ELAPSED=$((ELAPSED + POLL_INTERVAL))
  echo "Waiting... ${ELAPSED}s / ${TIMEOUT}s"
done
echo "::endgroup::"

if [ "$ALL_DONE" = false ]; then
  echo "::error::Tests did not complete within ${TIMEOUT}s"
  exit 1
fi

echo "::group::Kuality — Results"

TOTAL_HIGH=0
TOTAL_MEDIUM=0
TOTAL_LOW=0
TOTAL_SCORE=0
SCORE_COUNT=0
GATE_FAILED=false
FIRST_REPORT_URL=""

for SCAN_ID in "${SCAN_IDS[@]}"; do
  RESULT=$(curl -sf -H "${AUTH}" "${API}/scans/${SCAN_ID}")

  STATUS=$(echo "$RESULT" | jq -r '.status')
  SCAN_TYPE=$(echo "$RESULT" | jq -r '.scan_type')
  SCORE=$(echo "$RESULT" | jq -r '.score // empty')
  HIGH=$(echo "$RESULT" | jq -r '.high // 0')
  MEDIUM=$(echo "$RESULT" | jq -r '.medium // 0')
  LOW=$(echo "$RESULT" | jq -r '.low // 0')
  REPORT_URL=$(echo "$RESULT" | jq -r '.report_url // empty')

  if [ -z "$FIRST_REPORT_URL" ] && [ -n "$REPORT_URL" ]; then
    FIRST_REPORT_URL="$REPORT_URL"
  fi

  if [ "$STATUS" = "failed" ] || [ "$STATUS" = "timeout" ]; then
    echo "::warning::${SCAN_TYPE} test ${STATUS}"
    continue
  fi

  TOTAL_HIGH=$((TOTAL_HIGH + HIGH))
  TOTAL_MEDIUM=$((TOTAL_MEDIUM + MEDIUM))
  TOTAL_LOW=$((TOTAL_LOW + LOW))

  if [ -n "$SCORE" ] && [ "$SCORE" != "null" ]; then
    TOTAL_SCORE=$(echo "$TOTAL_SCORE + $SCORE" | bc)
    SCORE_COUNT=$((SCORE_COUNT + 1))
  fi

  echo "${SCAN_TYPE}: score=${SCORE:-n/a} high=${HIGH} medium=${MEDIUM} low=${LOW}"

  # Check fail-on severity
  case "${INPUT_FAIL_ON}" in
    high)
      [ "$HIGH" -gt 0 ] && GATE_FAILED=true && echo "::error::${SCAN_TYPE}: ${HIGH} high-severity findings" ;;
    medium)
      [ "$HIGH" -gt 0 ] && GATE_FAILED=true && echo "::error::${SCAN_TYPE}: ${HIGH} high-severity findings"
      [ "$MEDIUM" -gt 0 ] && GATE_FAILED=true && echo "::error::${SCAN_TYPE}: ${MEDIUM} medium-severity findings" ;;
    low)
      [ "$HIGH" -gt 0 ] && GATE_FAILED=true && echo "::error::${SCAN_TYPE}: ${HIGH} high-severity findings"
      [ "$MEDIUM" -gt 0 ] && GATE_FAILED=true && echo "::error::${SCAN_TYPE}: ${MEDIUM} medium-severity findings"
      [ "$LOW" -gt 0 ] && GATE_FAILED=true && echo "::error::${SCAN_TYPE}: ${LOW} low-severity findings" ;;
    none) ;;
  esac

  # Check score threshold
  if [ -n "$SCORE" ] && [ "$SCORE" != "null" ] && [ "${INPUT_SCORE_THRESHOLD}" -gt 0 ]; then
    BELOW=$(echo "$SCORE < ${INPUT_SCORE_THRESHOLD}" | bc)
    if [ "$BELOW" -eq 1 ]; then
      GATE_FAILED=true
      echo "::error::${SCAN_TYPE}: score ${SCORE} below threshold ${INPUT_SCORE_THRESHOLD}"
    fi
  fi

  # Check max-high
  if [ -n "${INPUT_MAX_HIGH}" ] && [ "$HIGH" -gt "${INPUT_MAX_HIGH}" ]; then
    GATE_FAILED=true
    echo "::error::${SCAN_TYPE}: ${HIGH} high findings exceeds max ${INPUT_MAX_HIGH}"
  fi

  # Check max-medium
  if [ -n "${INPUT_MAX_MEDIUM}" ] && [ "$MEDIUM" -gt "${INPUT_MAX_MEDIUM}" ]; then
    GATE_FAILED=true
    echo "::error::${SCAN_TYPE}: ${MEDIUM} medium findings exceeds max ${INPUT_MAX_MEDIUM}"
  fi
done

AVG_SCORE=0
if [ "$SCORE_COUNT" -gt 0 ]; then
  AVG_SCORE=$(echo "scale=1; $TOTAL_SCORE / $SCORE_COUNT" | bc)
fi

if [ "$GATE_FAILED" = true ]; then
  GATE_STATUS="fail"
else
  GATE_STATUS="pass"
fi

echo ""
echo "=========================="
echo "Gate:   ${GATE_STATUS}"
echo "Score:  ${AVG_SCORE}"
echo "High:   ${TOTAL_HIGH}"
echo "Medium: ${TOTAL_MEDIUM}"
echo "Low:    ${TOTAL_LOW}"
echo "=========================="

echo "::endgroup::"

echo "status=${GATE_STATUS}" >> "$GITHUB_OUTPUT"
echo "score=${AVG_SCORE}" >> "$GITHUB_OUTPUT"
echo "high=${TOTAL_HIGH}" >> "$GITHUB_OUTPUT"
echo "medium=${TOTAL_MEDIUM}" >> "$GITHUB_OUTPUT"
echo "low=${TOTAL_LOW}" >> "$GITHUB_OUTPUT"
echo "report_url=${FIRST_REPORT_URL}" >> "$GITHUB_OUTPUT"

if [ "$GATE_STATUS" = "fail" ]; then
  exit 1
fi
