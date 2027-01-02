# Operations

## Running the factory

Actions → `factory-pipeline` → *Run workflow*, or:

```
gh workflow run factory-pipeline.yml
```

The run plans one `target-pipeline` chain per repo in `vars.TARGET_REPOS`
(isolated — one failing target does not affect the others):

```
requirements (product-manager) -> design (solution-architect)
-> backend (backend-developer) -> web (web-developer)
```

There are no inputs: every run covers every configured target, from the top.
To change the target set, edit the `TARGET_REPOS` repository variable.

To run one stage only — for a single target or for the whole set — see
[Running a single stage](#running-a-single-stage) below.

## Running a single stage

Four entry points run exactly one stage, on demand and independently of the
other stages:

| Workflow | Stage | Delivers |
| --- | --- | --- |
| `stage-requirements` | 1 | `docs/requirements/` |
| `stage-design` | 2 | `docs/solution-design/` |
| `stage-backend` | 3 | `app/api/` + `ci-api.yml`/`deploy-api.yml` |
| `stage-web` | 4 | `app/web/` + `ci-web.yml`/`deploy-web.yml` |

Actions → `stage-web` → *Run workflow* (the `target` input is optional), or:

```
gh workflow run stage-web.yml                          # every repo in vars.TARGET_REPOS
gh workflow run stage-web.yml -f target=owner/repo     # exactly one target
```

All four share one job definition (`stage.yml`), so a single-stage run behaves
exactly like the same stage inside `factory-pipeline`:

- **Nothing upstream runs for you.** The job preflights the stage's inputs on
  the target's default branch first — `docs/concept/` (or `docs/concept.md`)
  before `stage-requirements`, `docs/requirements/` before `stage-design`, and
  both `docs/requirements/` and `docs/solution-design/` before
  `stage-backend`/`stage-web` — and fails in seconds with «run the … stage
  first» when an input stage never delivered, instead of starting an agent that
  would only stop on its own hard gate.
- **The delivery assertion is the same**: the default branch must advance
  during the stage (`requirements` only warns; `design`/`backend`/`web` fail
  the job when nothing was pushed).
- **Runs queue per target**: stage runs share the `factory-<target>`
  concurrency group with `factory-pipeline`, so a manual run and a full
  pipeline never push to the same target at once. GitHub keeps at most 20 runs
  queued per group — beyond that the oldest queued run is cancelled, so dispatch
  sparingly while a long pipeline is in flight.
- `stage.yml` is `workflow_call`-only and does not appear in the Actions list;
  the four `stage-*` workflows are the entry points.

## Stage timeouts

Agent stages run with an internal 330-minute `timeout` inside a 355-minute job
— the gap lets the job still print the timeout error after an internal timeout.

Each stage is also **stall-guarded**: its streamed output is tee'd to a log a
watchdog watches, and `STALL_MIN` minutes without any output (default 40 — a
hung subagent or provider stream produces nothing at all) aborts the stage
with exit 137 and a `stage <X> stalled` error instead of silently burning the
rest of the budget. A healthy critic iteration has been observed silent for
~30 minutes; raise `STALL_MIN` in the job env if a legitimate phase stays
quiet longer.

OpenCode itself is pinned by the workflow's `OPENCODE_VERSION` default
(currently `2.6.7`, installed from `https://opencode.ai/install` — the v1 npm
package `opencode-ai` has no 2.x, so v2 arrives only as an installer binary).
Bump the pin only after a full pipeline run on the new version succeeds.

## Resuming an interrupted stage

A stage run can die before delivery — model credit exhaustion, the internal
timeout, a stall, a cancellation. Run state is tracked **solely by the agent**
on the target repository; the runner keeps no checkpoint of its own (no cache,
no artifact, no session resume). Two things carry the work across runs:

1. **In-job credit retry** — `run-stage.sh` recognises provider credit/quota
   errors in the stage log — including OpenCode's own `provider.free-limit`
   («Free usage limit reached…») — and, instead of failing outright, backs off
   (`CREDIT_BACKOFF_MIN`, doubling; `CREDIT_RETRY_MAX` retries, default 2)
   within the remaining time budget and re-invokes `opencode run` with the same
   session and clone. When the budget or the retry cap runs out it exits with
   code **75** (`EX_TEMPFAIL`); whatever the run committed to the WIP branch so
   far is already on the target.
2. **WIP branch on the target** — the one cross-run layer, owned entirely by
   the agent. Each stage has its own branch — **`factory/<stage>-wip`**
   (`requirements`/`design`/`backend`/`web`) — and the agent:
   - **starts every run on it**: Phase 1 fetches, checks whether the branch
     exists on the remote, merges the latest default branch into it when it
     does (or creates it from the default branch when it does not) and
     continues from there;
   - **commits frequently into it** as it produces artifacts (documents, code
     slices, README/status edits), pushing fast-forward — never force — so an
     interruption loses only the work done since the last commit;
   - **has its critic verify it**: everything is committed and pushed before
     each critic invocation, so the critic judges the branch's committed state;
   - **delivers from it**: only once the critic is satisfied does the agent
     rebase the WIP branch onto the default branch, fast-forward-merge it into
     the default branch, push, and delete the remote WIP branch.

   The branch never touches the default branch before that point, so
   `assert stage delivered` stays honest, and the branch survives on the
   target even when the runner job is gone.

**Forcing a clean start** for one stage+target — delete the WIP branch; the
next run recreates it from the default branch:

```sh
git -C .work/<clone> push origin --delete factory/<stage>-wip   # from a clone, if it exists
```

`FACTORY_PUSH_TOKEN` is used for the delivery check (`gh api`) and by the
agents for their target clones and pushes: a classic PAT with `repo` scope
covers it; a fine-grained PAT needs **Contents: write** — the same secret the
stage already uses for `gh api`.

## Troubleshooting

| Symptom | Likely cause / fix |
| --- | --- |
| Stage fails instantly on `opencode: command not found` | The OpenCode installer failed (network/`opencode.ai` outage), `OPENCODE_VERSION` is not a real v2 release, or `~/.opencode/bin` never reached `$GITHUB_PATH`. |
| Agent asks a question and stops | The agent only ever asks for the repo URL — if the prompt reached it malformed, check the stage log. |
| `No requirements found …` / `No solution design found …` in a stage | The upstream stage did not push its deliverables to the target's default branch. The job's preflight catches this first and fails in seconds with «run the … stage first»; if the preflight passed but the agent still reports it, the folder exists but is empty/stale — check the target repo, fix it and re-run that stage. |
| `stage <X> delivered no commits` (assert step) | The agent exited 0 without pushing — most likely it ended on one of its own gates (no design / no requirements / missing concept material); the agent's stated reason is in the stage log. Fix the input and re-run. |
| `stage <X> stalled — no output for 40m` (exit 137) | A subagent or provider stream hung. Whatever the run committed is on the stage's `factory/<stage>-wip` branch, so a re-run continues from it (work since the last commit is lost — the agent commits frequently for exactly this reason). Repeated stalls point at the OpenCode version pin — see *Stage timeouts*. |
| Exit **75** on the Run stage step, «ran out of model credit (or hit the free-usage limit)» | The provider cut the run off for lack of credit/ quota — or OpenCode's own `provider.free-limit` tripped («Free usage limit reached»). `run-stage.sh` already retried in-job with backoff; the committed work is on the stage's `factory/<stage>-wip` branch — top the credit up (or connect a provider / subscribe) and re-run the same stage (or the whole pipeline) to continue. See *Resuming an interrupted stage*. |
| `Cancelled a request for input this run cannot answer: Web Search` followed by `stage <X> exit=1` | The agent called `websearch` with no provider pre-selected: OpenCode raised an interactive provider-chooser form, which non-interactive `opencode run` cancels fatally. Fix: add the `OPENCODE_WEBSEARCH_API_KEY` secret (run-stage.sh fails fast without it) and check `websearch.provider` in the stage workspace's `.opencode/opencode.json` matches `WEBSEARCH_PROVIDER` (see *setup.md*). |
| Push rejected on the target | The agent handles the retry itself — `fetch --all`, then merge or reset its own WIP branch with a stated decision, then push again (never force-push); repeated failures usually mean branch protection — allow the `FACTORY_PUSH_TOKEN` identity or run the target on a writable branch policy. |

## Costs & capacity notes

- Agent stages are long (up to ~6 h on hosted runners). For heavy use,
  self-hosted runners with larger disks are a drop-in change (add
  `runs-on:` per job).
