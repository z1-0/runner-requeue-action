#!/usr/bin/env bash
# Offline test suite for scripts/requeue.sh using a mock gh CLI in a temp PATH.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${ROOT_DIR}/scripts/requeue.sh"

REPO_TMP="$(mktemp -d)"
trap 'rm -rf "${REPO_TMP}"' EXIT

MOCK_BIN="${REPO_TMP}/bin"
MOCK_DATA="${REPO_TMP}/data"
mkdir -p "${MOCK_BIN}" "${MOCK_DATA}"

cat >"${MOCK_BIN}/gh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail

DATA="${MOCK_GH_DATA_DIR:?MOCK_GH_DATA_DIR is required}"

# Log every invocation for assertions: tab-separated arguments per call.
{
  printf 'gh'
  for arg in "$@"; do
    printf '\t%s' "${arg}"
  done
  printf '\n'
} >>"${DATA}/calls.log"

if [[ "${1:-}" == "run" && "${2:-}" == "rerun" ]]; then
  run_id="${3:-}"
  rc=0
  if [[ -f "${DATA}/rerun_rc" ]]; then
    rc="$(cat "${DATA}/rerun_rc")"
  fi
  if [[ "${rc}" != "0" ]]; then
    printf 'HTTP 403: Resource not accessible by integration or run cannot be re-run now\n' >&2
    exit "${rc}"
  fi
  printf '%s\n' "${run_id}" >>"${DATA}/reruns.log"
  exit 0
fi

if [[ "${1:-}" != "api" ]]; then
  printf 'mock gh: unexpected command: %s\n' "$*" >&2
  exit 99
fi

shift
slurp=0
paginate=0
endpoint=""
while (( $# > 0 )); do
  case "$1" in
    --slurp) slurp=1 ;;
    --paginate) paginate=1 ;;
    -H|--header|--method|-X) shift ;;
    -*) ;;
    *) endpoint="$1" ;;
  esac
  shift
done

if [[ "${endpoint}" == repos/* ]]; then
  endpoint="${endpoint#repos/}"
fi

path_no_query="${endpoint%%\?*}"
query_string=""
if [[ "${endpoint}" == *\?* ]]; then
  query_string="${endpoint#*\?}"
fi

# 1) Workflow jobs for an attempt
if [[ "${path_no_query}" =~ ^[^/]+/[^/]+/actions/runs/([0-9]+)/attempts/([0-9]+)/jobs$ ]]; then
  run_id="${BASH_REMATCH[1]}"
  attempt="${BASH_REMATCH[2]}"
  page=1
  [[ "${query_string}" =~ (^|&)page=([0-9]+) ]] && page="${BASH_REMATCH[2]}"
  jobs_file="${DATA}/jobs_${run_id}_attempt_${attempt}.json"
  if [[ ! -f "${jobs_file}" ]]; then
    printf 'mock gh: missing fixture %s\n' "${jobs_file}" >&2
    exit 44
  fi
  if (( paginate )); then
    total="$(jq '.total_count' "${jobs_file}")"
    offset=$(( (page - 1) * 100 ))
    if (( slurp )); then
      # Collect every page into a single JSON array of {total_count, jobs} pages.
      all='[]'
      cur_page="${page}"
      while :; do
        cur_off=$(( (cur_page - 1) * 100 ))
        chunk="$(jq -c --argjson off "${cur_off}" '.jobs | .[($off):($off + 100)]' "${jobs_file}")"
        page_obj="$(jq -cn --argjson total "${total}" --argjson jobs "${chunk}" '{total_count: $total, jobs: $jobs}')"
        all="$(jq -cn --argjson all "${all}" --argjson p "${page_obj}" '$all + [$p]')"
        if (( cur_off + 100 >= total )); then
          break
        fi
        cur_page=$(( cur_page + 1 ))
      done
      printf '%s\n' "${all}"
    else
      batch="$(jq -c --argjson off "${offset}" '.jobs | .[($off):($off + 100)]' "${jobs_file}")"
      jq -cn --argjson total "${total}" --argjson jobs "${batch}" '{total_count: $total, jobs: $jobs}'
    fi
  else
    cat "${jobs_file}"
  fi
  exit 0
fi

# 2) Check-run annotations
if [[ "${path_no_query}" =~ ^[^/]+/[^/]+/check-runs/([0-9]+)/annotations$ ]]; then
  check_id="${BASH_REMATCH[1]}"
  ann_file="${DATA}/annotations_${check_id}.json"
  if [[ ! -f "${ann_file}" ]]; then
    printf 'mock gh: missing fixture %s\n' "${ann_file}" >&2
    exit 45
  fi
  page=1
  [[ "${query_string}" =~ (^|&)page=([0-9]+) ]] && page="${BASH_REMATCH[2]}"
  if (( paginate && slurp )); then
    total="$(jq 'length' "${ann_file}")"
    all='[]'
    cur_page="${page}"
    while :; do
      cur_off=$(( (cur_page - 1) * 100 ))
      chunk="$(jq -c --argjson off "${cur_off}" '.[($off):($off + 100)]' "${ann_file}")"
      all="$(jq -cn --argjson all "${all}" --argjson c "${chunk}" '$all + [$c]')"
      if (( cur_off + 100 >= total )); then
        break
      fi
      cur_page=$(( cur_page + 1 ))
    done
    printf '%s\n' "${all}"
  else
    cat "${ann_file}"
  fi
  exit 0
fi

# 3) Single workflow run status and attempt for guard
if [[ "${path_no_query}" =~ ^[^/]+/[^/]+/actions/runs/([0-9]+)$ ]]; then
  run_id="${BASH_REMATCH[1]}"
  state_file="${DATA}/run_state_${run_id}"
  if [[ -f "${state_file}" ]]; then
    cat "${state_file}"
  else
    jq -cn '{status: "completed", run_attempt: 1}'
  fi
  exit 0
fi

# 4) Workflow runs filtered by branch for latest-run guard
if [[ "${path_no_query}" =~ ^[^/]+/[^/]+/actions/workflows/([^/]+)/runs$ ]]; then
  branch_q=""
  [[ "${query_string}" =~ (^|&)branch=([^&]*) ]] && branch_q="${BASH_REMATCH[2]}"

  state_file="${DATA}/workflow_latest"
  if [[ "${MOCK_GH_LATEST_STATE_FILE:-}" != "" ]]; then
    state_file="${MOCK_GH_LATEST_STATE_FILE}"
  fi
  # Optional per-state latest map: latest_runs file has lines "branch_encoded id"
  latest_map="${DATA}/latest_runs"
  if [[ -f "${latest_map}" ]]; then
    latest_id="$(awk -v b="${branch_q}" '$1 == b { print $2 }' "${latest_map}" | tail -n 1)"
    if [[ -z "${latest_id}" ]]; then
      latest_id=""
    fi
  elif [[ -f "${state_file}" ]]; then
    latest_id="$(cat "${state_file}")"
  else
    latest_id=""
  fi

  jq -cn --arg id "${latest_id}" \
    '{total_count: (if $id == "" then 0 else 1 end), workflow_runs: (if $id == "" then [] else [{id: ($id | tonumber)}] end)}'
  exit 0
fi

printf 'mock gh: unhandled endpoint: %s (raw: %s)\n' "${path_no_query}" "${endpoint}" >&2
exit 99
MOCK
chmod +x "${MOCK_BIN}/gh"

# Helper that mutates the mock's latest workflow run during backoff (simulates a new push).
cat >"${MOCK_BIN}/mock-sleep" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$1" >>"${MOCK_GH_DATA_DIR}/sleep_calls.log"
if [[ -n "${MOCK_GH_NEW_RUN_ON_SLEEP:-}" ]]; then
  printf '%s\n' "${MOCK_GH_NEW_RUN_ON_SLEEP}" >"${MOCK_GH_DATA_DIR}/workflow_latest"
fi
EOF
chmod +x "${MOCK_BIN}/mock-sleep"

export PATH="${MOCK_BIN}:${PATH}"
export REPO="example-org/example-repo"
export RUN_ID="1001"
export RUN_ATTEMPT="1"
export WORKFLOW_ID="42"
export HEAD_BRANCH="feature/test-branch"
export MAX_ATTEMPTS="4"
export BACKOFF_SECONDS="5"
export LABEL_PATTERN=""
export SLEEP_CMD="${MOCK_BIN}/mock-sleep"
export GITHUB_OUTPUT=""
export MOCK_GH_DATA_DIR="${MOCK_DATA}"
export GH_TOKEN="dummy-token"

make_job() {
  local id="$1" name="$2" conclusion="$3" labels_csv="$4" steps_count="$5"
  jq -cn \
    --argjson id "${id}" \
    --arg name "${name}" \
    --arg conclusion "${conclusion}" \
    --arg labels "${labels_csv}" \
    --argjson steps_count "${steps_count}" \
    '{
      id: $id,
      check_run_url: ("https://api.github.com/repos/example-org/example-repo/check-runs/" + ($id | tostring)),
      name: $name,
      conclusion: $conclusion,
      labels: (if $labels == "" then [] else ($labels | split(",")) end),
      steps: (if $steps_count == 0 then [] else [range(0; $steps_count) | {name: ("step-" + (.|tostring)), conclusion: "success"}] end)
    }'
}

write_jobs() {
  local run_id="$1" attempt="$2"
  shift 2
  mkdir -p "${MOCK_GH_DATA_DIR}"
  if (( $# == 0 )); then
    jq -n '{total_count: 0, jobs: []}' >"${MOCK_GH_DATA_DIR}/jobs_${run_id}_attempt_${attempt}.json"
  else
    printf '%s\n' "$@" | jq -s --argjson n "$#" '{total_count: $n, jobs: .}' >"${MOCK_GH_DATA_DIR}/jobs_${run_id}_attempt_${attempt}.json"
  fi
}

write_annotations() {
  local check_id="$1"
  shift
  if (( $# == 0 )); then
    printf '[]\n' >"${MOCK_GH_DATA_DIR}/annotations_${check_id}.json"
  else
    printf '%s\n' "$@" | jq -s 'add // []' >"${MOCK_GH_DATA_DIR}/annotations_${check_id}.json"
  fi
}

ann_message() {
  jq -cn --arg msg "$1" '[{path: ".github/workflows/build.yml", start_line: 1, end_line: 1, annotation_level: "failure", message: $msg, title: ""}]'
}

reset_case() {
  local case_dir="${REPO_TMP}/case_$1"
  mkdir -p "${case_dir}"
  export MOCK_GH_DATA_DIR="${case_dir}"
  export RUN_ID="1001"
  export RUN_ATTEMPT="1"
  export WORKFLOW_ID="42"
  export HEAD_BRANCH="feature/test-branch"
  export MAX_ATTEMPTS="4"
  export BACKOFF_SECONDS="5"
  export LABEL_PATTERN=""
  export SLEEP_CMD="${MOCK_BIN}/mock-sleep"
  export GITHUB_OUTPUT="${case_dir}/github_output"
  : >"${GITHUB_OUTPUT}"
  unset WATCHER_RUN_ID WATCHER_WORKFLOW_REF TRIGGER_WORKFLOW_PATH TRIGGER_CONCLUSION TRIGGER_EVENT
  unset MOCK_GH_NEW_RUN_ON_SLEEP
  printf '1001\n' >"${MOCK_GH_DATA_DIR}/workflow_latest"
  : >"${MOCK_GH_DATA_DIR}/calls.log"
  : >"${MOCK_GH_DATA_DIR}/reruns.log"
  : >"${MOCK_GH_DATA_DIR}/last_output.log"
}

PASS_COUNT=0
FAIL_COUNT=0
FAILED_NAMES=()

fail() {
  printf '  ASSERTION FAILED: %s\n' "$*" >&2
  if [[ -s "${MOCK_GH_DATA_DIR}/last_output.log" ]]; then
    printf '  --- script output ---\n' >&2
    sed 's/^/  /' "${MOCK_GH_DATA_DIR}/last_output.log" >&2
  fi
  return 1
}

assert_rerun() {
  local expected="$1" count
  count="$(wc -l <"${MOCK_GH_DATA_DIR}/reruns.log" | tr -d '[:space:]')"
  if [[ "${count}" != "${expected}" ]]; then
    fail "expected ${expected} rerun call(s), got ${count}: $(cat "${MOCK_GH_DATA_DIR}/reruns.log")"
  fi
}

assert_log_contains() {
  local needle="$1"
  grep -Fq -- "${needle}" "${MOCK_GH_DATA_DIR}/last_output.log" || fail "expected log to contain '${needle}'"
}

assert_log_not_contains() {
  local needle="$1"
  if grep -Fq -- "${needle}" "${MOCK_GH_DATA_DIR}/last_output.log"; then
    fail "expected log NOT to contain '${needle}'"
  fi
}

assert_calls_contain() {
  local needle="$1"
  grep -Fq -- "${needle}" "${MOCK_GH_DATA_DIR}/calls.log" || fail "expected '${needle}' in gh api calls"
}

assert_branch_encoded_in_calls() {
  assert_calls_contain "branch=$1&per_page=1"
}

assert_output() {
  local expected="$1"
  grep -Fqx -- "requeued=${expected}" "${GITHUB_OUTPUT}" || fail "expected GITHUB_OUTPUT to contain requeued=${expected}, got: $(cat "${GITHUB_OUTPUT}")"
}

run_case() {
  local name="$1" fn="$2"
  printf 'TEST: %s\n' "${name}"
  if ( set -euo pipefail; trap 'printf "  test body exited at line %d (status %d)\n" "${LINENO}" "$?" >&2' ERR; "${fn}" ); then
    printf 'PASS: %s\n' "${name}"
    PASS_COUNT=$(( PASS_COUNT + 1 ))
  else
    printf 'FAIL: %s\n' "${name}" >&2
    if [[ -f "${MOCK_GH_DATA_DIR}/last_output.log" ]]; then
      sed 's/^/    /' "${MOCK_GH_DATA_DIR}/last_output.log" >&2
    fi
    FAIL_COUNT=$(( FAIL_COUNT + 1 ))
    FAILED_NAMES+=("${name}")
  fi
}

TIMEOUT_MSG="The job was not acquired by Runner of type hosted even after multiple attempts"
CAPACITY_NOTICE="Due to capacity constraints, the job was not assigned to a runner"
CONCURRENCY_MSG="Canceling since a higher priority waiting request for concurrency-123 exists"

case_01_macos_timeout_requeues() {
  reset_case 1
  write_jobs 1001 1 \
    "$(make_job 101 "macOS build" "cancelled" "self-hosted,macos-latest,arm64" 0)" \
    "$(make_job 102 "linux build" "success" "ubuntu-latest" 5)"
  write_annotations 101 "$(ann_message "${CAPACITY_NOTICE}")" "$(ann_message "${TIMEOUT_MSG}")"
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 1
  assert_log_contains "AUDIT: requeueing workflow run 1001"
  assert_log_contains "attempt 1 -> 2"
  assert_log_contains "macOS build (id=101, conclusion=cancelled): ${TIMEOUT_MSG}"
  assert_output true
  assert_branch_encoded_in_calls "feature%2Ftest-branch"
  [[ "$(cat "${MOCK_GH_DATA_DIR}/sleep_calls.log")" == "5" ]] || fail "sleep must be called once with 5"
}

case_02_concurrency_cancel_skips() {
  reset_case 2
  write_jobs 1001 1 "$(make_job 201 "macOS build" "cancelled" "macos-latest" 0)"
  write_annotations 201 "$(ann_message "${CONCURRENCY_MSG}")"
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 0
  assert_output false
  assert_log_contains "Skipping requeue conservatively"
}

case_14_trigger_conclusion_filter_skips_without_api_calls() {
  reset_case 14
  write_jobs 1001 1 "$(make_job 1401 "macOS build" "cancelled" "macos-latest" 0)"
  write_annotations 1401 "$(ann_message "${TIMEOUT_MSG}")"

  for conclusion in success neutral skipped; do
    export TRIGGER_CONCLUSION="${conclusion}"
    bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
    assert_rerun 0
    assert_output false
    assert_log_contains "Triggering run conclusion is '${conclusion}'"
  done
  [[ ! -s "${MOCK_GH_DATA_DIR}/calls.log" ]] || fail "non-failure conclusions must not call gh api"

  export TRIGGER_CONCLUSION="cancelled"
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 1
  assert_output true
}

case_15_self_exclusion_blocks_watcher_run_and_workflow() {
  reset_case 15
  write_jobs 1001 1 "$(make_job 1501 "macOS build" "cancelled" "macos-latest" 0)"
  write_annotations 1501 "$(ann_message "${TIMEOUT_MSG}")"
  export BACKOFF_SECONDS="0"

  export WATCHER_RUN_ID="1001"
  export WATCHER_WORKFLOW_REF="example-org/example-repo/.github/workflows/watcher.yml@refs/heads/main"
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 0
  assert_output false
  assert_log_contains "is this watcher run itself"
  [[ ! -s "${MOCK_GH_DATA_DIR}/calls.log" ]] || fail "self run-id must not call gh api"

  # Numeric workflow_id differs from filename; path comparison must still catch it.
  export WATCHER_RUN_ID="9999"
  export WORKFLOW_ID="987654"
  export TRIGGER_WORKFLOW_PATH=".github/workflows/watcher.yml"
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 0
  assert_output false
  assert_log_contains "Triggering workflow is this watcher workflow"
  [[ ! -s "${MOCK_GH_DATA_DIR}/calls.log" ]] || fail "self workflow path must not call gh api"

  # A different workflow's failed run must still be processed normally.
  export TRIGGER_WORKFLOW_PATH=".github/workflows/build.yml"
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 1
  assert_output true
}

case_03_real_build_failure_skips() {
  reset_case 3
  write_jobs 1001 1 "$(make_job 301 "build" "failure" "macos-latest" 4)"
  write_annotations 301
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 0
  assert_log_contains "Skipping requeue conservatively"
}

case_04_label_pattern_real_failure_blocks() {
  reset_case 4
  export LABEL_PATTERN="macos"
  write_jobs 1001 1 \
    "$(make_job 401 "macOS build" "cancelled" "macos-latest" 0)" \
    "$(make_job 402 "linux tests" "failure" "ubuntu-latest" 3)"
  write_annotations 401 "$(ann_message "${TIMEOUT_MSG}")"
  write_annotations 402
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 0
  assert_log_contains "Non-target failed/cancelled job(s)"
  assert_log_contains "linux tests"
}

case_04b_label_pattern_ignores_linux_timeout() {
  reset_case 4b
  export LABEL_PATTERN="macos"
  write_jobs 1001 1 \
    "$(make_job 411 "macOS build" "cancelled" "macos-latest" 0)" \
    "$(make_job 412 "linux build" "cancelled" "ubuntu-latest" 0)"
  write_annotations 411 "$(ann_message "${TIMEOUT_MSG}")"
  write_annotations 412 "$(ann_message "${TIMEOUT_MSG}")"
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 1
  assert_log_contains "macOS build"
  assert_log_not_contains "linux build"
}

case_04c_label_pattern_other_mac_job_blocks() {
  reset_case 4c
  export LABEL_PATTERN="macos"
  write_jobs 1001 1 \
    "$(make_job 421 "macOS build" "cancelled" "macos-latest" 0)" \
    "$(make_job 422 "macOS sign" "failure" "macos-15" 2)" \
    "$(make_job 423 "linux build" "cancelled" "ubuntu-latest" 0)"
  write_annotations 421 "$(ann_message "${TIMEOUT_MSG}")"
  write_annotations 422
  write_annotations 423
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 0
  assert_log_contains "Only 1/2 target bad job(s)"
}

case_05_attempt_limit_and_disabled() {
  reset_case 5
  export RUN_ATTEMPT="4"
  export MAX_ATTEMPTS="4"
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 0
  assert_log_contains "Attempt limit reached"

  : >"${MOCK_GH_DATA_DIR}/calls.log"
  export RUN_ATTEMPT="1"
  export MAX_ATTEMPTS="1"
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 0
  assert_log_contains "automatic requeue is disabled"
  [[ ! -s "${MOCK_GH_DATA_DIR}/calls.log" ]] || fail "max-attempts<=1 must not call gh api"
}

case_06_superseded_pre_backoff() {
  reset_case 6
  write_jobs 1001 1 "$(make_job 601 "macOS build" "cancelled" "macos-latest" 0)"
  write_annotations 601 "$(ann_message "${TIMEOUT_MSG}")"
  printf '2002\n' >"${MOCK_GH_DATA_DIR}/workflow_latest"
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 0
  assert_log_contains "[guard:pre-backoff]"
  assert_log_contains "superseded by a newer run"
  [[ ! -f "${MOCK_GH_DATA_DIR}/sleep_calls.log" ]] || fail "pre-backoff guard failed: must not sleep"
}

case_07_superseded_during_backoff() {
  reset_case 7
  write_jobs 1001 1 "$(make_job 701 "macOS build" "cancelled" "macos-latest" 0)"
  write_annotations 701 "$(ann_message "${TIMEOUT_MSG}")"
  export MOCK_GH_NEW_RUN_ON_SLEEP="3003"
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 0
  assert_log_contains "[guard:pre-backoff] Run 1001 is still the latest"
  assert_log_contains "[guard:post-backoff]"
  assert_log_contains "3003, not 1001"
  [[ "$(cat "${MOCK_GH_DATA_DIR}/sleep_calls.log")" == "5" ]] || fail "sleep must have run once"
}

case_08_pagination_over_100_jobs() {
  reset_case 8
  local jobs=() i id
  for i in $(seq 1 205); do
    id=$(( 10000 + i ))
    if (( i <= 203 )); then
      jobs+=("$(make_job "${id}" "pass-${i}" "success" "ubuntu-latest" 2)")
    else
      jobs+=("$(make_job "${id}" "macOS timeout ${i}" "cancelled" "macos-latest" 0)")
    fi
  done
  write_jobs 1001 1 "${jobs[@]}"
  write_annotations 10204 "$(ann_message "${TIMEOUT_MSG}")"
  write_annotations 10205 "$(ann_message "${TIMEOUT_MSG}")"
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 1
  assert_log_contains "confirmed 2 job(s)"
  grep -Fq $'\t--paginate\t--slurp\t' "${MOCK_GH_DATA_DIR}/calls.log" || fail "script must invoke gh api --paginate --slurp"
}

case_09_no_bad_jobs() {
  reset_case 9
  write_jobs 1001 1 \
    "$(make_job 901 "build" "success" "macos-latest" 3)" \
    "$(make_job 902 "skipped" "skipped" "macos-latest" 0)"
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 0
  assert_log_contains "No failed or cancelled jobs"
}

case_10_rerun_cli_failure_propagates() {
  reset_case 10
  write_jobs 1001 1 "$(make_job 1001 "macOS build" "cancelled" "macos-latest" 0)"
  write_annotations 1001 "$(ann_message "${TIMEOUT_MSG}")"
  printf '1\n' >"${MOCK_GH_DATA_DIR}/rerun_rc"
  export BACKOFF_SECONDS="0"
  local rc=0
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1 || rc=$?
  assert_rerun 0
  [[ "${rc}" == "1" ]] || fail "expected requeue.sh exit code 1 when gh run rerun fails, got ${rc}"
  assert_log_contains "Not retrying or masking this failure"
  [[ ! -s "${MOCK_GH_DATA_DIR}/sleep_calls.log" ]] || fail "backoff=0 must not sleep"
  assert_output false
}

case_11_input_validation() {
  reset_case 11
  local env_pair key val rc
  for env_pair in "MAX_ATTEMPTS=abc" "RUN_ATTEMPT=0" "BACKOFF_SECONDS=-5" "LABEL_PATTERN=["; do
    key="${env_pair%%=*}"
    val="${env_pair#*=}"
    rc=0
    env "${key}=${val}" bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1 || rc=$?
    [[ "${rc}" == "2" ]] || fail "expected exit code 2 for ${env_pair}, got ${rc}"
  done
  assert_rerun 0
}

case_12_human_cancel_with_steps_empty_and_other_cancel_labels() {
  reset_case 12
  # User-cancelled run: cancelled conclusion with zero annotations and steps=[].
  write_jobs 1001 1 \
    "$(make_job 1201 "macOS manual cancel" "cancelled" "macos-latest" 0)" \
    "$(make_job 1202 "macOS timeout" "cancelled" "macos-latest" 0)"
  write_annotations 1201
  write_annotations 1202 "$(ann_message "${TIMEOUT_MSG}")"
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 0
  assert_log_contains "(no annotations)"
}

case_13_pagination_job_in_second_page_mismatched_blocks() {
  reset_case 13
  local jobs=() i id
  for i in $(seq 1 101); do
    id=$(( 20000 + i ))
    if (( i == 1 )); then
      jobs+=("$(make_job "${id}" "macOS timeout page1" "cancelled" "macos-latest" 0)")
    elif (( i == 101 )); then
      # Fails on page 2 (>100 jobs) with steps -> must block requeue.
      jobs+=("$(make_job "${id}" "compile on page2" "failure" "ubuntu-latest" 2)")
    else
      jobs+=("$(make_job "${id}" "ok-${i}" "success" "ubuntu-latest" 1)")
    fi
  done
  write_jobs 1001 1 "${jobs[@]}"
  write_annotations 20001 "$(ann_message "${TIMEOUT_MSG}")"
  write_annotations 20101
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 0
  assert_log_contains "compile on page2"
}

case_16_attempt_advanced_pre_backoff_skips() {
  reset_case 16
  write_jobs 1001 1 "$(make_job 1601 "macOS build" "cancelled" "macos-latest" 0)"
  write_annotations 1601 "$(ann_message "${TIMEOUT_MSG}")"
  printf '{"status":"completed","run_attempt":2}\n' >"${MOCK_GH_DATA_DIR}/run_state_1001"
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 0
  assert_output false
  assert_log_contains "now at attempt 2, not 1"
  [[ ! -f "${MOCK_GH_DATA_DIR}/sleep_calls.log" ]] || fail "attempt already advanced: must not sleep"
}

case_17_rerun_starts_during_backoff_skips() {
  reset_case 17
  write_jobs 1001 1 "$(make_job 1701 "macOS build" "cancelled" "macos-latest" 0)"
  write_annotations 1701 "$(ann_message "${TIMEOUT_MSG}")"
  cat >"${MOCK_GH_DATA_DIR}/sleep-start-rerun" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$1" >>"${MOCK_GH_DATA_DIR}/sleep_calls.log"
printf '{"status":"in_progress","run_attempt":2}\n' >"${MOCK_GH_DATA_DIR}/run_state_${RUN_ID}"
EOF
  chmod +x "${MOCK_GH_DATA_DIR}/sleep-start-rerun"
  export SLEEP_CMD="${MOCK_GH_DATA_DIR}/sleep-start-rerun"
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 0
  assert_output false
  assert_log_contains "[guard:post-backoff]"
  assert_log_contains "status is 'in_progress', not completed"
  [[ "$(cat "${MOCK_GH_DATA_DIR}/sleep_calls.log")" == "5" ]] || fail "sleep must have run once"
}

case_18_trigger_event_scopes_latest_run_query() {
  reset_case 18
  write_jobs 1001 1 "$(make_job 1801 "macOS build" "cancelled" "macos-latest" 0)"
  write_annotations 1801 "$(ann_message "${TIMEOUT_MSG}")"
  export TRIGGER_EVENT="pull_request"
  export BACKOFF_SECONDS="0"
  bash "${SCRIPT}" >"${MOCK_GH_DATA_DIR}/last_output.log" 2>&1
  assert_rerun 1
  assert_output true
  assert_branch_encoded_in_calls "feature%2Ftest-branch"
  assert_calls_contain "event=pull_request"
}

run_case "1. macOS runner acquisition timeout triggers re-run with branch URL encoding" case_01_macos_timeout_requeues
run_case "2. concurrency cancellation (higher priority, no runner timeout annotation) does NOT requeue" case_02_concurrency_cancel_skips
run_case "3. real build failure (steps ran, no acquisition annotation) does NOT requeue" case_03_real_build_failure_skips
run_case "4. mixed macOS timeout + real failure blocks requeue even with label-pattern=macos" case_04_label_pattern_real_failure_blocks
run_case "4b. label-pattern=macos ignores non-target linux timeout (steps=0) and requeues macOS timeout" case_04b_label_pattern_ignores_linux_timeout
run_case "4c. label-pattern=macos only matches timeout among target mac jobs; non-timeout mac target blocks" case_04c_label_pattern_other_mac_job_blocks
run_case "5. run-attempt at max-attempts does NOT requeue (and max-attempts<=1 disables)" case_05_attempt_limit_and_disabled
run_case "6. newer run on branch already superseded run before backoff -> NO requeue" case_06_superseded_pre_backoff
run_case "7. newer run pushed DURING backoff -> post-backoff guard blocks requeue" case_07_superseded_during_backoff
run_case "8. pagination merges >100 jobs across pages and requeues" case_08_pagination_over_100_jobs
run_case "9. no bad jobs -> exits 0 without touching annotations or rerunning" case_09_no_bad_jobs
run_case "10. gh run rerun --failed failure propagates non-zero exit code (no silent swallow)" case_10_rerun_cli_failure_propagates
run_case "11. input validation rejects invalid integers, negative backoff, invalid regex" case_11_input_validation
run_case "12. human/manual cancel (empty annotations) mixed with timeout blocks requeue" case_12_human_cancel_with_steps_empty_and_other_cancel_labels
run_case "13. real failure on page 2 (>100 jobs) is found and blocks requeue" case_13_pagination_job_in_second_page_mismatched_blocks
run_case "14. non-failure/cancelled trigger conclusion is filtered out without API calls" case_14_trigger_conclusion_filter_skips_without_api_calls
run_case "15. self-exclusion skips watcher's own run and workflow by run_id and path" case_15_self_exclusion_blocks_watcher_run_and_workflow
run_case "16. run_attempt advanced before backoff (manual rerun) skips cleanly without sleeping" case_16_attempt_advanced_pre_backoff_skips
run_case "17. rerun starts during backoff (status in_progress) skips cleanly post-backoff" case_17_rerun_starts_during_backoff_skips
run_case "18. TRIGGER_EVENT scopes latest-run supersession query by event" case_18_trigger_event_scopes_latest_run_query

printf '\nSummary: %d passed, %d failed (total %d)\n' "${PASS_COUNT}" "${FAIL_COUNT}" "$(( PASS_COUNT + FAIL_COUNT ))"
if (( FAIL_COUNT > 0 )); then
  printf 'Failed tests:\n' >&2
  for failed_name in "${FAILED_NAMES[@]}"; do
    printf '  - %s\n' "${failed_name}" >&2
  done
  exit 1
fi
