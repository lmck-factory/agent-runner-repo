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
timeout, a stall, a cancellation. None of that work is lost anymore; three
layers cooperate so the next run of the same stage **continues instead of
starting over**:

1. **In-job credit retry** — `run-stage.sh` recognises provider credit/quota
   errors in the stage log — including OpenCode's own `provider.free-limit`
   («Free usage limit reached…») — and, instead of failing outright, backs off
   (`CREDIT_BACKOFF_MIN`, doubling; `CREDIT_RETRY_MAX` retries, default 2)
   within the remaining time budget and re-invokes `opencode run` with the same
   session and clone. When the budget or the retry cap runs out it exits with
   code **75** (`EX_TEMPFAIL`) and the job checkpoints below.
2. **Runner checkpoint (cache + artifact)** — a `Checkpoint run state` step
   runs `if: always()` after every stage run. When the target's default branch
   did **not** advance, `scripts/resume-state.sh finish` packs
   - the target clone `$AGENT_DIR/.work` (dirty *and* untracked files — build
     outputs such as `build/`, `node_modules/`, `.gradle/` are pruned), and
   - the OpenCode data directory (`$RESUME_ROOT/xdg/opencode` — session
     history, snapshots; `log/`, `tool-output/`, `shell/`, `repos/` pruned),

   into `$RESUME_ROOT` (`.factory/resume/<stage>-<target-slug>/`) and stores it
   both in **actions/cache** (key
   `factory-resume-<stage>-<slug>-<run_id>-<attempt>`, restored via the
   `factory-resume-<stage>-<slug>-` restore-keys prefix) and as the workflow
   artifact **`resume-<stage>-<target>`** (90-day retention — the fallback for
   cache eviction: GitHub drops caches after 7 unused days or when the repo's
   10 GB cache quota is hit). On the next run the state is restored before the
   agent starts, `run-stage.sh` sees the restored session and re-invokes
   `opencode run --continue` with a "this is a resumed run" note, and the
   agent's Phase 1 rules continue the dirty clone it finds.
3. **WIP branch on the target** — independent of any runner state, each agent
   pushes checkpoint commits to **`factory/<stage>-wip`**
   (`requirements`/`design`/`backend`/`web`) at its phase boundaries (before
   the critic loop; the implementation stages also after their tests). The
   branch never touches the default branch — `assert stage delivered` stays
   honest — and Phase 1 of the next run resumes from it when present. A
   successful delivery deletes it.

   When a run fails or is cancelled (never after a real delivery), the job
   adds one more push of its own
   (`scripts/push-wip.sh`, *Push WIP checkpoint to target*): the clone's
   uncommitted work — committed as `wip: uncommitted <stage> checkpoint from
   failed run <run_id>` — goes to the same `factory/<stage>-wip`, so the work
   survives on the target even if every cache and artifact is evicted. It runs
   after the checkpoint upload (a slow push can never delay it), never
   force-pushes (a diverged branch falls back to
   `factory/<stage>-wip-run<run_id>`), and never re-reds an already-failed run.

After a **successful** delivery the checkpoint step purges every cache and
artifact of that stage+target (and writes a `state=delivered` marker), so later
runs start clean instead of resuming already-delivered work.

**Forcing a clean start** for one stage+target — delete the remote checkpoints
and the WIP branch:

```sh
gh api -X DELETE "repos/<runner-repo>/actions/caches?key=factory-resume-<stage>-<slug>-"
gh api "repos/<runner-repo>/actions/artifacts?name=resume-<stage>-<slug>" \
  --jq '.artifacts[].id' | while read id; do
    gh api -X DELETE "repos/<runner-repo>/actions/artifacts/$id"; done
git -C .work/<clone> push origin --delete factory/<stage>-wip   # from a clone, if it exists
```

`FACTORY_PUSH_TOKEN` is used for the artifact/cache bookkeeping and the
delivery check: a classic PAT with `repo` scope covers it; a fine-grained PAT
needs **Actions: read** (restore/purge) and **Contents: write**
(`push-wip.sh`'s failure-time WIP push) — the same secret the stage already
uses for `gh api`.

## Troubleshooting

| Symptom | Likely cause / fix |
| --- | --- |
| Stage fails instantly on `opencode: command not found` | The OpenCode installer failed (network/`opencode.ai` outage), `OPENCODE_VERSION` is not a real v2 release, or `~/.opencode/bin` never reached `$GITHUB_PATH`. |
| Agent asks a question and stops | The agent only ever asks for the repo URL — if the prompt reached it malformed, check the stage log. |
| `No requirements found …` / `No solution design found …` in a stage | The upstream stage did not push its deliverables to the target's default branch. The job's preflight catches this first and fails in seconds with «run the … stage first»; if the preflight passed but the agent still reports it, the folder exists but is empty/stale — check the target repo, fix it and re-run that stage. |
| `stage <X> delivered no commits` (assert step) | The agent exited 0 without pushing — most likely it ended on one of its own gates (no design / no requirements / missing concept material); the agent's stated reason is in the stage log. Fix the input and re-run. |
| `stage <X> stalled — no output for 40m` (exit 137) | A subagent or provider stream hung. The run's state is checkpointed (clone + session + the stage's `factory/<stage>-wip` branch), so a re-run resumes from where it stopped. Repeated stalls point at the OpenCode version pin — see *Stage timeouts*. |
| Exit **75** on the Run stage step, «ran out of model credit (or hit the free-usage limit)» | The provider cut the run off for lack of credit/ quota — or OpenCode's own `provider.free-limit` tripped («Free usage limit reached»). `run-stage.sh` already retried in-job with backoff; the state is checkpointed — top the credit up (or connect a provider / subscribe) and re-run the same stage (or the whole pipeline) to continue. See *Resuming an interrupted stage*. |
| `Cancelled a request for input this run cannot answer: Web Search` followed by `stage <X> exit=1` | The agent called `websearch` with no provider pre-selected: OpenCode raised an interactive provider-chooser form, which non-interactive `opencode run` cancels fatally. Fix: add the `OPENCODE_WEBSEARCH_API_KEY` secret (run-stage.sh fails fast without it) and check `websearch.provider` in the stage workspace's `.opencode/opencode.json` matches `WEBSEARCH_PROVIDER` (see *setup.md*). |
| Push rejected on the target | The agent handles `pull --rebase` + retry itself; repeated failures usually mean branch protection — allow the `FACTORY_PUSH_TOKEN` identity or run the target on a writable branch policy. |

## Costs & capacity notes

- Agent stages are long (up to ~6 h on hosted runners). For heavy use,
  self-hosted runners with larger disks are a drop-in change (add
  `runs-on:` per job).
