# Agent Runner — factory orchestrator

This repository drives the four OpenCode agent workspaces as one autonomous
factory. Given a target repository holding a **concept**, it runs

1. **requirements** — `product-manager` writes `docs/requirements/`
2. **design** — `solution-architect` writes `docs/solution-design/`
3. **backend** — `backend-developer` writes `app/api/` + `ci-api.yml`/`deploy-api.yml`
4. **web** — `web-developer` writes `app/web/` + `ci-web.yml`/`deploy-web.yml`

against every repo in `vars.TARGET_REPOS`. One GitHub Actions run per target
repo, isolated from the others.

## Layout

```
.github/workflows/
├── factory-pipeline.yml   # entry point: matrix-dispatch one target-pipeline
│                          # per repo in vars.TARGET_REPOS
├── target-pipeline.yml    # reusable chain: four stage.yml calls, requirements
│                          # -> design -> backend -> web
├── stage.yml              # the reusable stage job (workflow_call only):
│                          # validate -> preflight -> run agent -> assert
├── stage-requirements.yml # manual entry points: one stage only, no
├── stage-design.yml       # upstream stage runs for you — dispatch either of
├── stage-backend.yml      # them with an optional target input (blank = every
│                          # repo in vars.TARGET_REPOS)
└── stage-web.yml
scripts/
├── lib.sh                 # shared helpers (stage<->agent mapping, git auth)
├── checkout-agents.sh     # clone/refresh one agent workspace repo
└── run-stage.sh           # opencode run under timeout
docs/
├── README.md              # this documentation
├── setup.md               # one-time manual setup
├── operations.md          # running and troubleshooting
└── factory-contract.md    # CANONICAL machine-verified contract between the
                           # agent workspaces and the orchestrator (copies ship
                           # in the backend-developer/web-developer workspaces)
```

## How a stage runs

One job definition — `stage.yml` — serves both entry points (the
`target-pipeline` chain and the `stage-<name>` manual workflows). It:

1. validates its inputs (`stage`, `target`);
2. checks out **this** repo and installs OpenCode v2 (official installer,
   version from `OPENCODE_VERSION`);
3. clones the stage's agent workspace repo (e.g. `lmck-factory/backend-developer`)
   into `.factory/agents/<name>/` — the agent runs inside its workspace, so its
   `AGENTS.md`, `.opencode/` config, permissions and bundled skills apply;
4. **preflights the stage's upstream folders on the target's default branch**
   (`docs/concept/` or `docs/concept.md` for requirements, `docs/requirements/`
   for design, plus `docs/solution-design/` for backend/web) and fails in
   seconds with «run the … stage first» when an input stage never delivered —
   rather than spending an agent run just to hit the agent's own hard gate;
5. snapshots the target's default-branch head;
6. runs `opencode run --agent <agent> -m "$PIPELINE_MODEL" "/<command> <target-url> …"`
   under an internal timeout (330 min; job limit 355 min);
7. the agent itself clones the target repo into its `.work/` and works on the
   stage's own **WIP branch** `factory/<stage>-wip` — created from the default
   branch when the remote has none, otherwise continued (with the latest
   default branch merged into it first); it commits there as it produces
   artifacts, runs its critic loop against that branch, and only when the
   critic is satisfied rebases + fast-forward-merges it into the default
   branch and deletes the remote WIP branch — authenticated via the
   `FACTORY_PUSH_TOKEN` git credential rewrite;
8. the job then **asserts the stage delivered**: the default branch must have
   advanced during the stage (a stage that ends on one of its own gates exits 0
   without pushing and is failed here with the agent's own stated reason in its
   log — except `requirements`, which only warns, since its input is the
   operator's to supply);
9. the job keeps **no checkpoint of its own**: run state lives solely on the
   target's `factory/<stage>-wip` branch, so a run that died before delivery
   (credit exhaustion, timeout, stall, cancellation) is continued by the next
   run's Phase 1 rules (details in
   [operations.md](operations.md#resuming-an-interrupted-stage)).

The model comes from the `PIPELINE_MODEL` variable (e.g.
`openrouter/anthropic/claude-sonnet-4.5`) and its provider key from the
`OPENCODE_MODEL_API_KEY` secret, exported under the env var named by
`PIPELINE_MODEL_ENVVAR` (default `OPENROUTER_API_KEY`). The agent workspaces
deliberately pin **no** model.

Web search works the same way: the key comes from the
`OPENCODE_WEBSEARCH_API_KEY` secret and is exported under the env var of the
provider named by `WEBSEARCH_PROVIDER` (default `exa` → `EXA_API_KEY`), which
must match `websearch.provider` in the workspace config — otherwise the
agent's `websearch` tool raises a provider-chooser form that non-interactive
`opencode run` cancels fatally.

See [setup.md](setup.md) for the one-time manual setup and
[operations.md](operations.md) for running and troubleshooting.

## Running one stage

`factory-pipeline` always runs all four stages in order. To run **exactly one**,
dispatch its entry point instead — `stage-requirements`, `stage-design`,
`stage-backend` or `stage-web` — with an optional `target` input (blank runs
every repo in `vars.TARGET_REPOS`). The stage runs alone: no upstream stage
runs for you, so the preflight gate reports in seconds when the input stage has
not delivered to that target yet. Details in
[operations.md](operations.md#running-a-single-stage).
