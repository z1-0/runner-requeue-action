# Runner Requeue

Re-run GitHub Actions jobs that never got a runner, without retrying real failures.

[![CI](https://github.com/z1-0/runner-requeue-action/actions/workflows/ci.yml/badge.svg)](https://github.com/z1-0/runner-requeue-action/actions/workflows/ci.yml)
[![Tag](https://img.shields.io/github/v/tag/z1-0/runner-requeue-action?style=flat-square)](https://github.com/z1-0/runner-requeue-action/tags)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow?style=flat-square)](LICENSE)

GitHub Actions has no built-in automatic retry for jobs. On GitHub-hosted runner pools with capacity shortages, notably `macos-latest` arm64, jobs can queue until GitHub cancels them before any step runs.

This composite action re-runs failed jobs only when check-run annotations confirm GitHub never assigned a runner. Real test failures and unrelated cancellations do not trigger a re-run.

## Usage

Add this workflow on the repository's **default branch**, e.g. `.github/workflows/runner-requeue.yml`:

```yaml
name: Runner Requeue
on:
  workflow_run:
    # Workflow `name:` values, not file paths. Avoid "*": each completion creates a watcher run.
    workflows: ["CI"]
    types: [completed]
    # Optional: only watch these branches.
    # branches: [main]

jobs:
  requeue:
    runs-on: ubuntu-latest
    permissions:
      actions: write
      checks: read
    steps:
      - uses: z1-0/runner-requeue-action@v1
```

- **Permissions:** `actions: write` re-runs jobs; `checks: read` reads annotations (`actions: write` alone is not enough on private repos). Put them on the job, not the action step. No checkout needed.
- **Built-in filters:** skip conclusions other than `failure`/`cancelled` and skip the watcher's own run ID and workflow file path (matched by path even when `workflow-id` is numeric), without calling the GitHub API. No job `if:` is needed for correctness.
- **Fewer watcher runs in the Actions list:** use explicit names in `workflows:` instead of `["*"]`, and add `branches:` if you only care about certain branches. `workflow_run` has no conclusion filter; every matching completion creates a run record even when the job is skipped or exits in milliseconds.
- **Watcher history (optional):** the action already refuses to requeue its own run or workflow. If you keep `workflows: ["*"]` and also want to exclude the watcher from trigger matching, use `workflows: ["*", "!Runner Requeue"]` (matching the workflow `name:`).
- **Skip successful runs before runner startup (optional):** add `if: ${{ github.event.workflow_run.conclusion == 'failure' || github.event.workflow_run.conclusion == 'cancelled' }}` to the job. Without it, successful runs still start a runner for a few seconds (billed as 1 minute on private repos). A skipped job still leaves a run record in the Actions list.

> [!IMPORTANT]
> `workflow_run` only triggers from the **default branch**. Adding this file in a PR does nothing until it is merged into the default branch.

## Configuration

| Input             | Default                                        | Description                                                                                                  |
| ----------------- | ---------------------------------------------- | ------------------------------------------------------------------------------------------------------------ |
| `token`           | `${{ github.token }}`                          | Token passed to `gh` (`GH_TOKEN`). Needs `actions: write` and `checks: read`.                                |
| `run-id`          | `${{ github.event.workflow_run.id }}`          | Numeric workflow run ID to inspect.                                                                          |
| `run-attempt`     | `${{ github.event.workflow_run.run_attempt }}` | Attempt to inspect. Falls back to `1` when empty.                                                            |
| `workflow-id`     | `${{ github.event.workflow_run.workflow_id }}` | Numeric workflow ID or filename for the latest-run guard. `""` disables only the latest-run check.           |
| `head-branch`     | `${{ github.event.workflow_run.head_branch }}` | Branch for the guard (URL-encoded automatically). If empty, checks newest run overall without branch filter. |
| `max-attempts`    | `'4'`                                          | Total attempts including the original (`4` = up to 3 requeues). Integer `<= 1` disables without API calls.   |
| `backoff-seconds` | `'120'`                                        | Seconds to wait after the first guard check, followed by a second guard check. `0` skips sleeping.           |
| `label-pattern`   | `''`                                           | Case-sensitive regex on runner labels (e.g. `macos`). Empty targets all failed/cancelled jobs.               |

The guard also checks `run_id` directly and skips the re-run if the run is no longer `completed` or `run_attempt` has advanced. Under `workflow_run`, the latest-run query is also filtered by the triggering `event`, so `push` and `pull_request` runs on the same branch do not supersede each other.

Output: `requeued` is `'true'` only when GitHub accepted the re-run request in this invocation (not that the re-run passed), else `'false'`. Read via `steps.<id>.outputs.requeued`.

- **`label-pattern` rules:** every target failed/cancelled job must have the `"not acquired by Runner"` annotation. A target job without it (for example a `concurrency` or manual cancellation with `steps: []`) blocks the re-run. A non-matching failed/cancelled job that already ran steps (`steps` length > 0) also blocks it; non-matching jobs with `steps: []` do not.
- **Outside `workflow_run`:** `run-id` defaults to empty, so pass `run-id` explicitly, plus `workflow-id` and `head-branch` if you want the latest-run guard. The conclusion filter only applies when the trigger event reports a conclusion.
- **Exit codes & errors:** `0` = requeued or skipped, `2` = invalid input (no API calls), `1` = API/tool error. A failed `gh run rerun` propagates its exit code and prints `::error::`. Requeues print an `AUDIT:` block with job IDs and matched annotations.

## Limits

- **Re-run scope:** `gh run rerun --failed` re-runs **all** failed jobs in the run, including non-matching jobs that never started. `label-pattern` controls _whether_ to requeue, not _which_ jobs GitHub re-runs.
- **`workflow_run` chaining:** GitHub caps `workflow_run` chains at three levels, so multi-attempt cascades are best-effort. For guaranteed follow-ups across attempts, trigger from a scheduled workflow with explicit `run-id` and `run-attempt`.
- **Fork PRs:** the action runs with the base repository's token and never checks out fork code. It only asks GitHub to re-run the existing job graph.

## Tests

Tests run offline against a mock `gh` on `PATH` and need Bash 4+, `jq`, and the `gh` binary installed. The 20 scenarios cover pagination past 100 jobs (205-job fixtures and page-2 failures), concurrency and manual cancels, `label-pattern` blocking, event-scoped and pre/post-backoff supersession, and in-progress attempt guards:

```bash
bash tests/test_requeue.sh
```
