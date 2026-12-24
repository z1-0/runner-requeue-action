# Runner Timeout Requeue

> Re-run GitHub Actions jobs that died waiting for a GitHub-hosted runner — and only those.

GitHub Actions has no native `retry` setting for jobs. On GitHub-hosted runner pools
(especially `macos-latest` arm64 / macOS 26 migration pools) jobs frequently sit in
the queue until GitHub cancels them after 15 minutes without assigning a runner.

This composite action runs after a workflow completes, inspects the **check-run
annotations** of failed/cancelled jobs, and calls `gh run rerun <run-id> --failed`
only when every targeted failure is proven to be a runner acquisition timeout —
never a real build/test failure, concurrency cancellation, or manual cancellation.

## The exact signal

A job cancelled because GitHub never assigned a hosted runner looks like this in the API:

- Job `conclusion`: `cancelled` (sometimes `failure`)
- Job `steps`: `[]` (the job never started)
- Job logs: none — there is nothing to grep
- Check-run annotations (`GET /repos/{owner}/{repo}/check-runs/{job_id}/annotations`):
  - **failure**: `"The job was not acquired by Runner of type hosted even after multiple attempts"`
  - **notice**: `"Due to capacity constraints..."` (or similar capacity wording)

In real macOS arm64 pool incidents we observed attempts 1–4 all cancelled with that
exact annotation while attempt 5 compiled and passed in ~80 seconds.

## Why other retry approaches fail here

| Approach | Why it does not work for queue timeouts |
|---|---|
| `retry-failed-jobs`-style actions | Require an in-job step to emit `::error title=...` annotations (the job never ran) and explicitly skip `cancelled` jobs. |
| `k1LoW/rerun-action` and log-regex retryers | Match job **logs** or step output. Unacquired jobs have no logs. |
| Retry on `steps == []` alone | A `concurrency` `cancel-in-progress: true` cancellation also produces `steps == []`, but its annotation says `"Canceling since a higher priority waiting request ... exists"`, **not** `"not acquired by Runner"`. Manual cancellation also yields `steps == []` or partial steps. |

Therefore the single source of truth is the **check-run annotation message**
containing `"not acquired by Runner"`.

## How it works

```mermaid
flowchart TD
    A["workflow_run completed event"] --> B{"run-attempt >= max-attempts<br/>or max-attempts <= 1?"}
    B -- Yes --> Z["Exit 0: no requeue"]
    B -- No --> C["Fetch jobs for attempt via gh api<br/>--paginate --slurp (all pages merged)"]
    C --> D{"Any failure/cancelled jobs?"}
    D -- No --> Z
    D -- Yes --> E{"label-pattern set?"}
    E -- Yes --> F{"Non-target bad job<br/>has steps > 0?"}
    F -- Yes --> Z
    F -- No --> G{"Any target bad jobs?"}
    E -- No --> G
    G -- No --> Z
    G -- Yes --> H["Fetch check-run annotations<br/>for each target bad job"]
    H --> I{"EVERY target bad job has<br/>'not acquired by Runner'?"}
    I -- No --> Z
    I -- Yes --> J{"Latest run of workflow-id<br/>on head-branch == run-id?"}
    J -- No --> Z
    J -- Yes --> K{"backoff-seconds > 0?"}
    K -- Yes --> L["sleep backoff-seconds<br/>(via do_sleep)"]
    L --> M{"Re-check latest run guard<br/>after sleep"}
    M -- Changed --> Z
    M -- Unchanged --> N
    K -- No --> N["gh run rerun <run-id> --failed<br/>print audit log"]
    N --> O{"rerun exit code == 0?"}
    O -- No --> P["Print ::error and exit non-zero"]
    O -- Yes --> Q["Done"]
```

The guard against superseded runs matters when the target workflow uses
`concurrency` (for example `cancel-in-progress: true` on pull requests): re-running
an old run can requeue stale jobs and, depending on concurrency group resolution,
compete with or cancel the newer run. Checking the branch's latest run both before
and after the backoff window avoids requeueing superseded commits.

## Usage

Create a separate workflow in the **default branch** (for example
`.github/workflows/requeue-runner-timeouts.yml`):

```yaml
name: Requeue runner timeouts
on:
  workflow_run:
    workflows: ["Build"]
    types: [completed]
permissions:
  actions: write
  checks: read
jobs:
  requeue:
    if: ${{ github.event.workflow_run.conclusion != 'success' }}
    runs-on: ubuntu-latest
    steps:
      - uses: zion/runner-timeout-requeue@v1
        with: { label-pattern: "macos" }
```

Replace `zion/runner-timeout-requeue@v1` with the published repository and tag, and
`"Build"` with your workflow's `name:` (the exact `name:` of the workflow to watch).
Drop `label-pattern` to watch all runner labels.

### Permissions: what is actually required

We checked the GitHub REST API documentation for each endpoint used:

| Endpoint | Fine-grained / `GITHUB_TOKEN` permission |
|---|---|
| `GET /repos/{owner}/{repo}/actions/runs/{run_id}/attempts/{attempt}/jobs` | `Actions` **read** (included in `actions: write`) |
| `GET /repos/{owner}/{repo}/actions/workflows/{workflow_id}/runs` | `Actions` **read** (included in `actions: write`) |
| `GET /repos/{owner}/{repo}/check-runs/{check_run_id}/annotations` | `Checks` **read** (`checks: read`) — public repositories are also readable unauthenticated, but private/internal repos require `checks: read`. **`actions: write` alone is NOT enough.** |
| `POST /repos/{owner}/{repo}/actions/runs/{run_id}/rerun-failed-jobs` (via `gh run rerun --failed`) | `Actions` **write** (`actions: write`) |

If you omit the `permissions:` block in the caller workflow, the repository's default
`GITHUB_TOKEN` permissions apply (often read-only `contents: read`), and re-runs will
fail with HTTP 403. Explicitly set `permissions: actions: write, checks: read`.

### Important behavior notes

- **Default branch requirement**: `workflow_run` only triggers when the watching
  workflow file exists on the repository's **default branch**. Adding it in a PR does
  nothing until merged.
- **String inputs from `workflow_run`**: `run-id`, `run-attempt`, and `workflow-id`
  default to `${{ github.event.workflow_run.id }}` (etc.), which GitHub Actions
  evaluates in `action.yml`. Outside `workflow_run` triggers those context fields are
  empty, so pass `run-id` (and `workflow-id` if you want the supersession guard)
  explicitly. `run-attempt` falls back to `1` when empty.
- **Retry budget**: `max-attempts` is the **total** attempt count including the
  original run. The default `4` means attempt 1 may trigger attempt 2, attempt 2 may
  trigger attempt 3, attempt 3 may trigger attempt 4, and attempt 4 is the last
  attempt — up to **3 automatic requeues**. `max-attempts <= 1` disables the action
  immediately without calling any API.
- **`gh run rerun --failed` exit code**: we deliberately do **not** swallow errors
  from `gh run rerun`. If GitHub rejects the re-run because the run status changed,
  another re-run is already in flight, or the token lacks permission, the step exits
  non-zero and prints a `::error::` annotation with the exact reason. Rationale:
  silently exiting 0 would report a green "requeue succeeded" status when nothing
  was requeued, hiding misconfiguration or permission problems. Exit code `0` from
  this action therefore means "no requeue was warranted" or "GitHub accepted the
  requeue", never "the re-run API failed".
- **`workflow_run` chaining limits and token recursion rules**:
  - GitHub's documentation says events triggered by `GITHUB_TOKEN` normally do not
    create new workflow runs (with `workflow_dispatch` and `repository_dispatch`
    exceptions). `workflow_run` is a special downstream webhook event fired by
    GitHub's workflow engine on run completion, which is why this watcher pattern
    works — and why a job started by the watcher itself does not recursively re-run
    the target workflow.
  - `workflow_run` documentation also notes: *"You can't use workflow_run to chain
    together more than three levels of workflows."* Re-run completion emits
    `workflow_run` (`completed`), and GitHub's chain-depth enforcement can cap how
    many cascades occur along one workflow chain. Treat this action as a best-effort
    resilience layer: it reliably handles one requeue per invocation and enforces
    `max-attempts` strictly whenever it is invoked for a given attempt.
  - If you want guaranteed multi-attempt recovery even when GitHub suppresses a
    chained `workflow_run` event, add a periodic `schedule` trigger that finds timed-out
    runs and invokes this action with explicit `run-id` and `run-attempt` values.
- **`concurrency` interaction**:
  - Target workflow with `cancel-in-progress: true`: new commits cancel older
    in-progress runs. Those cancellations carry the higher-priority annotation, so
    they are ignored. The branch-latest-run guard additionally prevents re-running
    an older commit.
  - Watching workflow itself: consider adding `concurrency` on the watcher keyed by
    `${{ github.event.workflow_run.id }}` with `cancel-in-progress: false` if you
    combine it with a scheduled sweep, to avoid two watcher runs racing on the same run.
- **Fork pull requests**: `workflow_run` executes on the base repository's default
  branch with the base repository's `GITHUB_TOKEN` (it can read jobs/check-runs and
  re-run failed jobs for `pull_request` runs from forks). The action never checks out
  or executes code from the triggering run's branch — it only calls the GitHub API —
  which avoids the classic `pull_request_target` code-execution hazard. It only
  re-runs GitHub's own job graph for that exact `run_id` and needs `actions: write` +
  `checks: read` on the base repository.

## Inputs

| Input | Default | Description |
|---|---|---|
| `token` | `${{ github.token }}` | Token passed to `gh` (`GH_TOKEN`). Needs `actions: write` and `checks: read`. |
| `run-id` | `${{ github.event.workflow_run.id }}` | Workflow run ID to inspect and re-run. String or number. |
| `run-attempt` | `${{ github.event.workflow_run.run_attempt }}` | Attempt number whose jobs are inspected. Falls back to `1` when empty. |
| `workflow-id` | `${{ github.event.workflow_run.workflow_id }}` | Workflow ID (or filename) used to look up the latest run on `head-branch`. Pass explicitly outside `workflow_run`. Set to `""` to disable the latest-run guard. |
| `head-branch` | `${{ github.event.workflow_run.head_branch }}` | Branch used for the latest-run supersession guard. Slashes and spaces are URL-encoded automatically. If empty while `workflow-id` is set, the branch filter is omitted (still conservative: only requeues if this run is newest overall). |
| `max-attempts` | `'4'` | Total attempt cap (original + automatic requeues). Default `4` = max 3 automatic requeues. Integer `<= 1` disables. Must be an integer. |
| `backoff-seconds` | `'120'` | Non-negative integer seconds to sleep before requeueing (and after the first guard check). `0` skips sleeping. A second guard check always runs after sleeping. |
| `label-pattern` | `''` | Optional case-sensitive regex matched against job `labels` (for example `macos` or `^macos-`). Empty matches all failed/cancelled jobs. |

## `label-pattern` and the conservative policy

When `label-pattern` is **empty**, every `failure` or `cancelled` job in the attempt
is a target job. Every target job must have the `"not acquired by Runner"` check-run
annotation, or nothing is re-run.

When `label-pattern` is set (for example `macos`):

- **Target bad jobs**: jobs with `conclusion` `failure`/`cancelled` whose `labels`
  match the regex. Every target bad job must carry the `"not acquired by Runner"`
  annotation — not just one of them.
- **Non-target bad jobs that already ran steps**: if any failed/cancelled job does
  **not** match `label-pattern` and has `steps` with length `> 0`, the action refuses
  to requeue. Re-running failed jobs of a commit that genuinely failed on Linux while
  macOS timed out would mask or obscure real failures and waste CI capacity.
- **Non-target bad jobs that never ran steps**: for example, a Linux job also
  cancelled by a runner acquisition timeout (`steps == []`, label `ubuntu-latest`
  does not match `macos`). These **do not block** requeuing. They are outside the
  scope of `label-pattern` — the re-run uses `gh run rerun --failed`, which naturally
  requeues all failed/cancelled jobs (including that Linux job) while only macOS
  timeouts were *required* to trigger the decision. A non-target job that never ran
  steps for another reason (for example a human cancellation with `steps == []`)
  likewise does not block by itself. If you want proof across all failed jobs,
  leave `label-pattern` empty.

This trade-off is deliberate: **`label-pattern` narrows which pool's timeouts you
watch for, while preserving a hard veto on any non-target job that already executed
code.**

## Audit output and failure semantics

On a confirmed requeue, the script prints an `AUDIT:` block listing:

- the run URL, previous attempt and next attempt (`attempt 1 -> 2`, "automatic requeue 1 of 3");
- each job name, job ID, conclusion and the exact matching annotation message.

All skip paths exit `0` with a clear reason on stdout. Configuration errors
(non-integer `max-attempts`/`run-attempt`, negative `backoff-seconds`, invalid regex,
bad `run-id`) exit `2` without calling `gh`. API errors while reading jobs or
annotations exit `1` with a `::error::` message (never treated as "skip requeue",
because an unreadable annotation could hide a real failure). Re-run API failures
exit with the non-zero code from `gh run rerun`.

## Running tests locally

No GitHub account, token, or network is needed. Tests inject a mock `gh` executable
via `PATH` and replace real sleeping with an injectable `do_sleep()` / `SLEEP_CMD`
wrapper.

Requirements: `bash` (4+), `jq`, `gh` (present in `PATH` for the preflight check;
mocked during tests), and optionally `shellcheck` and `actionlint`.

```bash
shellcheck scripts/requeue.sh tests/test_requeue.sh
bash tests/test_requeue.sh
```

The suite covers 15 scenarios, including:

1. macOS hosted runner acquisition timeout triggers re-run + URL-encoded branch guard;
2. `concurrency` higher-priority cancellation (same `steps: []` shape, different annotation) is skipped;
3. real compile failure with steps run and no acquisition annotation is skipped;
4. macOS timeout mixed with a real Linux failure (with `label-pattern=macos`) is skipped;
5. `label-pattern=macos` ignores non-target Linux timeouts (`steps: []`) and requeues macOS;
6. `label-pattern=macos` still refuses requeue if another macOS job failed for a non-timeout reason;
7. attempt cap (`run-attempt >= max-attempts` and `max-attempts <= 1`);
8. superseded by a newer run before backoff;
9. new push arriving **during** backoff (post-backoff guard blocks re-run);
10. pagination with 205 jobs across multiple pages;
11. clean success (no failed/cancelled jobs) does nothing;
12. `gh run rerun` non-zero exit code propagates with an error message;
13. invalid input values rejected with exit code `2`;
14. manual cancellation (`steps: []`, zero annotations) mixed with a timeout blocks re-run;
15. a real failure hidden on page 2 of a >100-job run is still found and blocks re-run.

## Project layout

```text
action.yml                      # Composite action entry point
scripts/requeue.sh              # Standalone bash implementation (set -euo pipefail)
tests/test_requeue.sh           # Offline mock-based test suite
.github/workflows/ci.yml        # actionlint + shellcheck + tests (contents: read only)
LICENSE                         # MIT
```

## License

MIT — see [LICENSE](LICENSE).
