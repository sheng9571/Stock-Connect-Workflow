#!/usr/bin/env bash

set -euo pipefail

if [ "$#" -ne 5 ]; then
  echo "usage: $0 REPO BASE_BRANCH HEAD_BRANCH TITLE BODY" >&2
  exit 2
fi

repo="$1"
base_branch="$2"
head_branch="$3"
title="$4"
body="$5"
max_attempts="${PR_RETRY_MAX_ATTEMPTS:-5}"
base_delay="${PR_RETRY_BASE_SECONDS:-5}"
jitter_range="${PR_RETRY_JITTER_SECONDS:-3}"

is_retryable_error() {
  printf '%s' "$1" | grep -Eiq \
    'status code: 5[0-9]{2}|HTTP[^0-9]*5[0-9]{2}|502 Bad Gateway|503 Service Unavailable|504 Gateway Timeout|connection reset|timed out|timeout|unexpected EOF|TLS handshake|stream error'
}

sleep_before_retry() {
  local attempt="$1"
  local delay=$((base_delay * (2 ** (attempt - 1))))
  local jitter=0
  if [ "$delay" -gt 60 ]; then
    delay=60
  fi
  if [ "$jitter_range" -gt 0 ]; then
    jitter=$((RANDOM % jitter_range))
  fi
  delay=$((delay + jitter))
  echo "[stock-db] retrying GitHub PR operation in ${delay}s"
  sleep "$delay"
}

find_existing_pr() {
  gh pr list \
    --repo "$repo" \
    --base "$base_branch" \
    --head "$head_branch" \
    --state open \
    --limit 1 \
    --json url \
    --jq '.[0].url // ""'
}

pr_url=""
for ((attempt = 1; attempt <= max_attempts; attempt++)); do
  echo "[stock-db] create PR attempt=${attempt}/${max_attempts} base=${base_branch} head=${head_branch}"
  if create_output="$(gh pr create \
    --repo "$repo" \
    --base "$base_branch" \
    --head "$head_branch" \
    --title "$title" \
    --body "$body" 2>&1)"; then
    printf '%s\n' "$create_output"
    pr_url="$(printf '%s\n' "$create_output" | grep -Eo 'https://github.com/[^[:space:]]+/pull/[0-9]+' | tail -n 1 || true)"
    if [ -n "$pr_url" ]; then
      break
    fi
    echo "[stock-db] PR create succeeded without a parseable URL; checking by branch"
  else
    printf '%s\n' "$create_output" >&2
  fi

  if existing_url="$(find_existing_pr 2>/dev/null)" && [ -n "$existing_url" ]; then
    pr_url="$existing_url"
    echo "[stock-db] found existing PR after create response failure: ${pr_url}"
    break
  fi

  if ! is_retryable_error "$create_output" || [ "$attempt" -eq "$max_attempts" ]; then
    echo "[stock-db] failed to create or recover PR" >&2
    exit 1
  fi
  sleep_before_retry "$attempt"
done

if [ -z "$pr_url" ]; then
  echo "[stock-db] failed to resolve PR URL" >&2
  exit 1
fi

echo "[stock-db] created or recovered PR: ${pr_url}"
for ((attempt = 1; attempt <= max_attempts; attempt++)); do
  echo "[stock-db] merge PR attempt=${attempt}/${max_attempts} url=${pr_url}"
  if merge_output="$(gh pr merge "$pr_url" \
    --repo "$repo" \
    --squash \
    --delete-branch 2>&1)"; then
    printf '%s\n' "$merge_output"
    echo "[stock-db] merged PR: ${pr_url}"
    exit 0
  fi
  printf '%s\n' "$merge_output" >&2

  pr_state=""
  merged_at=""
  if state_output="$(gh pr view "$pr_url" \
    --repo "$repo" \
    --json state,mergedAt \
    --jq '[.state, (.mergedAt // "")] | @tsv' 2>/dev/null)"; then
    IFS=$'\t' read -r pr_state merged_at <<< "$state_output"
  fi

  if [ -n "$merged_at" ] || [ "$pr_state" = "MERGED" ]; then
    echo "[stock-db] merge confirmed after client error: ${pr_url}"
    exit 0
  fi
  if [ "$pr_state" = "CLOSED" ]; then
    echo "[stock-db] PR closed without merge: ${pr_url}" >&2
    exit 1
  fi
  if ! is_retryable_error "$merge_output" || [ "$attempt" -eq "$max_attempts" ]; then
    echo "[stock-db] PR merge failed and was not confirmed as merged: ${pr_url}" >&2
    exit 1
  fi
  sleep_before_retry "$attempt"
done

exit 1
