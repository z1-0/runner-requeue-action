#!/usr/bin/env bash
# Re-run failed jobs of a workflow run only when every target failure was caused
# by hosted runner acquisition failure, proven by check-run annotations.
set -euo pipefail

readonly NEEDLE="not acquired by Runner"

log() {
  printf '%s\n' "$*"
}

err() {
  printf '::error::%s\n' "$*" >&2
}

REPO="${REPO:-${GITHUB_REPOSITORY:-}}"
RUN_ID="${RUN_ID:-}"
RUN_ATTEMPT="${RUN_ATTEMPT:-}"
WORKFLOW_ID="${WORKFLOW_ID:-}"
HEAD_BRANCH="${HEAD_BRANCH:-}"
MAX_ATTEMPTS="${MAX_ATTEMPTS:-}"
BACKOFF_SECONDS="${BACKOFF_SECONDS:-}"
LABEL_PATTERN="${LABEL_PATTERN:-}"
SLEEP_CMD="${SLEEP_CMD:-sleep}"
WATCHER_RUN_ID="${WATCHER_RUN_ID:-}"
WATCHER_WORKFLOW_REF="${WATCHER_WORKFLOW_REF:-}"
TRIGGER_WORKFLOW_PATH="${TRIGGER_WORKFLOW_PATH:-}"
TRIGGER_CONCLUSION="${TRIGGER_CONCLUSION:-}"
TRIGGER_EVENT="${TRIGGER_EVENT:-}"

: "${RUN_ATTEMPT:=1}"
: "${MAX_ATTEMPTS:=4}"
: "${BACKOFF_SECONDS:=120}"

REQUEUED="false"
TMP_FILES=()

# shellcheck disable=SC2329 # Invoked indirectly via EXIT trap.
cleanup() {
  local rc=$?
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf 'requeued=%s\n' "${REQUEUED}" >>"${GITHUB_OUTPUT}" || true
  fi
  if (( ${#TMP_FILES[@]} > 0 )); then
    rm -f "${TMP_FILES[@]}"
  fi
  return "${rc}"
}
trap cleanup EXIT

do_sleep() {
  if [[ -n "${SLEEP_CMD}" ]]; then
    "${SLEEP_CMD}" "$1"
  else
    sleep "$1"
  fi
}

command -v jq >/dev/null 2>&1 || { err "jq is required but not found in PATH."; exit 1; }
command -v gh >/dev/null 2>&1 || { err "gh CLI is required but not found in PATH."; exit 1; }

[[ "${REPO}" =~ ^[^/]+/[^/]+$ ]] || { err "REPO must be in owner/repo format (got '${REPO}')."; exit 2; }
[[ "${RUN_ID}" =~ ^[0-9]+$ ]] || { err "run-id must be a numeric workflow run ID (got '${RUN_ID}')."; exit 2; }
if [[ ! "${RUN_ATTEMPT}" =~ ^[0-9]+$ ]] || (( 10#${RUN_ATTEMPT} < 1 )); then
  err "run-attempt must be a positive integer (got '${RUN_ATTEMPT}')."
  exit 2
fi

[[ "${MAX_ATTEMPTS}" =~ ^-?[0-9]+$ ]] || { err "max-attempts must be an integer (got '${MAX_ATTEMPTS}')."; exit 2; }
[[ "${BACKOFF_SECONDS}" =~ ^[0-9]+$ ]] || { err "backoff-seconds must be a non-negative integer (got '${BACKOFF_SECONDS}')."; exit 2; }

run_attempt_num=$(( 10#${RUN_ATTEMPT} ))
backoff_seconds_num=$(( 10#${BACKOFF_SECONDS} ))
if [[ "${MAX_ATTEMPTS}" == -* ]]; then
  max_attempts_num=$(( -10#${MAX_ATTEMPTS#-} ))
else
  max_attempts_num=$(( 10#${MAX_ATTEMPTS} ))
fi

if ! jq -n --arg pat "${LABEL_PATTERN}" '"" | test($pat)' >/dev/null 2>&1; then
  err "label-pattern is not a valid regular expression: '${LABEL_PATTERN}'"
  exit 2
fi

# Built-in filters so callers on workflow_run need no job-level if: or self-exclusion.
if [[ -n "${TRIGGER_CONCLUSION}" && "${TRIGGER_CONCLUSION}" != "failure" && "${TRIGGER_CONCLUSION}" != "cancelled" ]]; then
  log "Triggering run conclusion is '${TRIGGER_CONCLUSION}'; nothing to requeue."
  exit 0
fi
if [[ -n "${WATCHER_RUN_ID}" && "${RUN_ID}" == "${WATCHER_RUN_ID}" ]]; then
  log "Run ${RUN_ID} is this watcher run itself; skipping self-requeue."
  exit 0
fi
watcher_wf_file=""
if [[ -n "${WATCHER_WORKFLOW_REF}" && "${WATCHER_WORKFLOW_REF}" == */.github/workflows/* ]]; then
  watcher_wf_file=".github/workflows/${WATCHER_WORKFLOW_REF#*/.github/workflows/}"
  watcher_wf_file="${watcher_wf_file%%@*}"
fi
trigger_wf_file=""
if [[ -n "${TRIGGER_WORKFLOW_PATH}" && "${TRIGGER_WORKFLOW_PATH}" == *".github/workflows/"* ]]; then
  trigger_wf_file=".github/workflows/${TRIGGER_WORKFLOW_PATH#*.github/workflows/}"
  trigger_wf_file="${trigger_wf_file%%@*}"
fi
if [[ -n "${watcher_wf_file}" && ( "${trigger_wf_file}" == "${watcher_wf_file}" || "${WORKFLOW_ID}" == "${watcher_wf_file}" || "${WORKFLOW_ID}" == "*/${watcher_wf_file}" ) ]]; then
  log "Triggering workflow is this watcher workflow (${watcher_wf_file}); skipping self-requeue."
  exit 0
fi

if (( max_attempts_num <= 1 )); then
  log "max-attempts=${MAX_ATTEMPTS} <= 1: automatic requeue is disabled. Nothing to do."
  exit 0
fi

if (( run_attempt_num >= max_attempts_num )); then
  log "Run ${RUN_ID} is already at attempt ${RUN_ATTEMPT} (max-attempts=${MAX_ATTEMPTS}). Attempt limit reached; skipping requeue."
  exit 0
fi

jobs_endpoint="repos/${REPO}/actions/runs/${RUN_ID}/attempts/${RUN_ATTEMPT}/jobs?per_page=100"
if ! jobs_json="$(gh api --paginate --slurp "${jobs_endpoint}" | jq -c '[ .[] | (.jobs // [])[] ]')"; then
  err "Failed to list jobs for run ${RUN_ID} attempt ${RUN_ATTEMPT}. Check 'actions: read'/'actions: write' permission and run/attempt existence."
  exit 1
fi

if ! selection="$(jq -c --arg pat "${LABEL_PATTERN}" '
  ($pat != "") as $has_pat
  | def label_names: (.labels // []) | map(if type == "string" then . else (.name // "") end);
  def matches_labels: (label_names | any(test($pat)));
  map(select(.conclusion == "failure" or .conclusion == "cancelled")) as $bad
  | ($bad | map(select(if $has_pat then matches_labels else true end))) as $targets
  | ($bad | map(select(if $has_pat then (matches_labels | not) else false end))) as $non_targets
  | ($non_targets | map(select(((.steps // []) | length) > 0))) as $blocking_non_targets
  | {
      bad_count: ($bad | length),
      target_count: ($targets | length),
      blocking_non_targets: $blocking_non_targets,
      targets: $targets
    }
' <<<"${jobs_json}")"; then
  err "Failed to evaluate jobs JSON response."
  exit 1
fi

bad_count="$(jq -r '.bad_count' <<<"${selection}")"
target_count="$(jq -r '.target_count' <<<"${selection}")"

if (( bad_count == 0 )); then
  log "No failed or cancelled jobs in run ${RUN_ID} attempt ${RUN_ATTEMPT}. Nothing to requeue."
  exit 0
fi

blocking_non_target_count="$(jq -r '.blocking_non_targets | length' <<<"${selection}")"
if (( blocking_non_target_count > 0 )); then
  log "Non-target failed/cancelled job(s) outside label-pattern '${LABEL_PATTERN}' already executed steps; refusing to mask real failures:"
  while IFS= read -r line; do
    log "  - ${line}"
  done < <(jq -r '.blocking_non_targets[] | "\(.name) (id=\(.id), conclusion=\(.conclusion), steps=\((.steps // []) | length))"' <<<"${selection}")
  log "Skipping requeue."
  exit 0
fi

if (( target_count == 0 )); then
  log "${bad_count} bad job(s) found, but none match label-pattern '${LABEL_PATTERN}'. Skipping requeue."
  exit 0
fi

qualifying_file="$(mktemp)"
blocking_file="$(mktemp)"
TMP_FILES+=("${qualifying_file}" "${blocking_file}")

while IFS= read -r job; do
  job_id="$(jq -r '.id' <<<"${job}")"
  job_name="$(jq -r '.name' <<<"${job}")"
  job_conclusion="$(jq -r '.conclusion' <<<"${job}")"
  check_run_id="$(jq -r --arg fallback "${job_id}" '
    (.check_run_url // "") as $u
    | if ($u | test("/check-runs/[0-9]+")) then ($u | capture("/check-runs/(?<n>[0-9]+)").n) else $fallback end
  ' <<<"${job}")"

  annotations_endpoint="repos/${REPO}/check-runs/${check_run_id}/annotations?per_page=100"
  if ! annotations_json="$(gh api --paginate --slurp "${annotations_endpoint}" | jq -c 'add // []')"; then
    err "Failed to fetch check-run annotations for job '${job_name}' (check_run_id=${check_run_id}). Ensure the token has 'checks: read' permission."
    exit 1
  fi

  matched_message="$(jq -r --arg needle "${NEEDLE}" '[ .[] | (.message // "") | select(contains($needle)) ] | first // ""' <<<"${annotations_json}")"
  if [[ -n "${matched_message}" ]]; then
    jq -cn --arg name "${job_name}" --arg id "${job_id}" --arg conclusion "${job_conclusion}" --arg msg "${matched_message}" \
      '{name: $name, id: $id, conclusion: $conclusion, message: $msg}' >>"${qualifying_file}"
  else
    observed="$(jq -r '[ .[] | (.message // "") ] | if length == 0 then "(no annotations)" else (map(.[0:140]) | join(" | ")) end' <<<"${annotations_json}")"
    jq -cn --arg name "${job_name}" --arg id "${job_id}" --arg conclusion "${job_conclusion}" --arg observed "${observed}" \
      '{name: $name, id: $id, conclusion: $conclusion, observed: $observed}' >>"${blocking_file}"
  fi
done < <(jq -c '.targets[]' <<<"${selection}")

blocking_count="$(wc -l <"${blocking_file}" | tr -d '[:space:]')"
if (( blocking_count > 0 )); then
  log "Target bad job(s) lacking '${NEEDLE}' check-run annotation (not runner acquisition timeouts):"
  while IFS= read -r line; do
    log "  - ${line}"
  done < <(jq -r '"\(.name) (id=\(.id), conclusion=\(.conclusion)): \(.observed)"' "${blocking_file}")
  log "Only $(( target_count - blocking_count ))/${target_count} target bad job(s) confirmed as runner acquisition failures. Skipping requeue conservatively."
  exit 0
fi

check_guards() {
  local stage="$1"

  local run_info current_status current_attempt
  if ! run_info="$(gh api "repos/${REPO}/actions/runs/${RUN_ID}")"; then
    err "Failed to query workflow run ${RUN_ID} (guard stage: ${stage})."
    exit 1
  fi
  read -r current_status current_attempt < <(jq -r '[(.status // ""), ((.run_attempt // 0) | tostring)] | @tsv' <<<"${run_info}")
  if [[ "${current_status}" != "completed" ]]; then
    log "[guard:${stage}] Run ${RUN_ID} status is '${current_status}', not completed (a re-run may already be in progress). Skipping requeue."
    exit 0
  fi
  if [[ "${current_attempt}" != "${run_attempt_num}" ]]; then
    log "[guard:${stage}] Run ${RUN_ID} is now at attempt ${current_attempt}, not ${RUN_ATTEMPT} (already re-run). Skipping requeue."
    exit 0
  fi

  if [[ -z "${WORKFLOW_ID}" ]]; then
    if [[ "${stage}" == "pre-backoff" ]]; then
      log "workflow-id is empty; skipping latest-run supersession guard."
    fi
    return 0
  fi

  local wf_q endpoint runs_response latest_id
  wf_q="$(jq -rn --arg v "${WORKFLOW_ID}" '$v | @uri')"
  if [[ -n "${HEAD_BRANCH}" ]]; then
    local branch_q
    branch_q="$(jq -rn --arg v "${HEAD_BRANCH}" '$v | @uri')"
    endpoint="repos/${REPO}/actions/workflows/${wf_q}/runs?branch=${branch_q}&per_page=1"
  else
    endpoint="repos/${REPO}/actions/workflows/${wf_q}/runs?per_page=1"
  fi
  if [[ -n "${TRIGGER_EVENT}" ]]; then
    endpoint="${endpoint}&event=$(jq -rn --arg v "${TRIGGER_EVENT}" '$v | @uri')"
  fi

  if ! runs_response="$(gh api "${endpoint}")"; then
    err "Failed to query latest workflow runs (guard stage: ${stage})."
    exit 1
  fi

  latest_id="$(jq -r '(.workflow_runs // [])[0].id // empty | tostring' <<<"${runs_response}")"
  if [[ -z "${latest_id}" ]]; then
    log "[guard:${stage}] Latest-run query returned no runs for branch '${HEAD_BRANCH}'; skipping requeue conservatively."
    exit 0
  fi

  if [[ "${latest_id}" != "${RUN_ID}" ]]; then
    log "[guard:${stage}] Latest run of workflow ${WORKFLOW_ID} on branch '${HEAD_BRANCH}' is ${latest_id}, not ${RUN_ID}; superseded by a newer run. Skipping requeue."
    exit 0
  fi

  log "[guard:${stage}] Run ${RUN_ID} is still the latest run of workflow ${WORKFLOW_ID} on branch '${HEAD_BRANCH}'."
}

check_guards "pre-backoff"

if (( backoff_seconds_num > 0 )); then
  log "Waiting ${BACKOFF_SECONDS}s backoff before requeuing run ${RUN_ID}..."
  do_sleep "${backoff_seconds_num}"
  check_guards "post-backoff"
fi

next_attempt=$(( run_attempt_num + 1 ))
log "AUDIT: requeueing workflow run ${RUN_ID} (https://github.com/${REPO}/actions/runs/${RUN_ID})"
log "AUDIT: attempt ${RUN_ATTEMPT} -> ${next_attempt} (max-attempts=${MAX_ATTEMPTS}, automatic requeue ${run_attempt_num} of $(( max_attempts_num - 1 )))"
log "AUDIT: confirmed ${target_count} job(s) cancelled/failed by runner acquisition timeout via check-run annotation ('${NEEDLE}'):"
while IFS= read -r line; do
  log "  - ${line}"
done < <(jq -r '"\(.name) (id=\(.id), conclusion=\(.conclusion)): \(.message)"' "${qualifying_file}")

rerun_rc=0
gh run rerun "${RUN_ID}" --failed --repo "${REPO}" || rerun_rc=$?
if (( rerun_rc != 0 )); then
  err "gh run rerun ${RUN_ID} --failed failed with exit code ${rerun_rc}. The run may no longer be re-runnable (already re-run, still in progress, or status changed), or the token lacks 'actions: write'. Not retrying or masking this failure."
  exit "${rerun_rc}"
fi

log "AUDIT: requeue request accepted by GitHub for run ${RUN_ID} (failed jobs only)."
REQUEUED="true"
