# Gantry

> **Contract-driven AI build engine (Dart CLI, library & `gantry serve`, 887 tests) paired with a React 19 / TypeScript Command Room (`ohlhof_software_gantry_web`, 285 tests).**
>
> 📖 **Project Overview & Architecture Site (GitHub Pages):** _See `site/index.html` (auto-deployed via `.github/workflows/pages.yml`)_

Gantry is Ohlhof Software's Gen-2 run-file driven AI build engine. It builds and evolves multi-repository software projects by running **bounded loops under a human-authored contract**:

- a `*.run.yaml` names fixed steps from a closed vocabulary,
- every loop has a budget, explicit stop conditions (`noProgressRounds`, `sameErrorTwice`, `costFuse`), and a complete written trail (`events.jsonl`, `run.log`, `calls/`, `gates/`, and a pasteable `REPORT.md`),
- review findings are verified against real files and line numbers (`CitationValidator`) so reviewer models cannot hallucinate citations,
- secrets named in machine config plus `Bearer`/`x-api-key` headers are scrubbed from trails (`RoomRedactor`),
- decisions Gantry is not entitled to make are **escalated**, never decided silently (contract changes, manifests, CI config, security rules, unmeasured external behavior, environment failures, cost fuse, merge conflicts).

The thesis: *context-assembled multi-call instead of context-complete single call*. Retrieval is an explicit, logged step (`investigate`), gates are baseline-aware and honest (*gates inform, never mislead*), and everything is config-as-code that both humans and coding agents can read and audit.

> **Historical Context:** Gantry was hardened directly against real multi-repo modernization work (such as the 5-repo `efh` workspace referenced in the examples below) and also self-hosted 8 Gantry-on-Gantry build runs. Real measured multi-model benchmarks across Claude Opus, DeepSeek V4 Flash, Kimi K3, and Qwen 3.8 (via Lyceum) are documented in [`GANTRY.md`](./GANTRY.md#9-models-measured-efh-benchmark--gantry-builds).

---

## The five file layers

All config lives in a private repo (`gantry_workspaces`), the **config root**
(`--config-root` or `GANTRY_CONFIG_ROOT`). Every file declares `gantry: 0`.
JSON Schemas for editor and AI-writer support are in `schemas/`.

```
<config-root>/
  machine/machine.yaml                 1. what this machine has
  stacks/<stack>.stack.yaml            2. optional overrides of the built-in stacks
  workspaces/<name>/workspace.yaml     3. the repositories a run may touch
  workspaces/<name>/plans/*.plan.json  4. Shaper work plans (optional)
  workspaces/<name>/runs/*.run.yaml    5. run contracts
  workspaces/<name>/findings.jsonl     (written by Gantry: the findings ledger)
```

### 1. machine.yaml (`schemas/machine.schema.json`)

```yaml
gantry: 0
name: dev-mac
home: /Users/<you>/gantry-home       # runs/ and repos/ live here
pathDirs: [/opt/homebrew/bin]         # PATH is NEVER inherited by children
providers:
  claude: {kind: anthropic, keyEnv: CLAUDE_API_KEY}
  lyceum: {kind: openai_compatible, baseUrl: https://api.lyceum.technology/openai/v1, keyEnv: LYCEUM_API_KEY}
toolchains:
  dart: {cmd: fvm dart, versionCmd: fvm dart --version}
  flutter: fvm flutter
runners:
  local: {kind: local}
  mac: {kind: codemagic, tokenEnv: CODEMAGIC_API_TOKEN}
limits: {maxConcurrentRuns: 1, maxRunWallTime: 6h, commandTimeout: 20m}
mail: {hostEnv: SMTP_HOST, portEnv: SMTP_PORT, userEnv: SMTP_USER, passEnv: SMTP_PASS, to: frank@example.dk}
```

Every `*Env` key is an environment variable **name**. Secrets are never
written into config files and never into the trail (the redactor masks every
secret value the machine names plus `Bearer`/`x-api-key` headers).

### 2. Stack profiles (`schemas/stack.schema.json`)

Four stacks are built in (`flutter`, `dart`, `vite-react`, `node-lab`). A file
`<config-root>/stacks/<stack>.stack.yaml` replaces a built-in entirely:

```yaml
gantry: 0
stack: dart
detect: [pubspec.yaml]
toolchain: dart
manifest: pubspec.yaml
importCheck: dart
surface: dart
writeExtensions: [.dart]
gates:
  static: "{dart} pub get && {dart} analyze --fatal-infos"
  unit: "{dart} pub get && {dart} test"
envPatterns: ["version solving failed", "command not found"]
```

Gate templates are the **only** source of gate commands; `{name}` expands to
the machine toolchain.

### 3. workspace.yaml (`schemas/workspace.schema.json`)

```yaml
gantry: 0
workspace: efh
projects:
  - name: efh_campus_core
    repo: git@github.com:Ohlhof-Software-ApS/efh_campus_core.git
    stack: dart
    scopes: {write: [lib, test]}
  - name: efh_ai_campus_app
    repo: git@github.com:Ohlhof-Software-ApS/efh_ai_campus_app.git
    # branch: develop       # optional; omit to use the remote HEAD
    stack: flutter
    scopes: {write: [lib, test, integration_test]}
    runners: {integration: mac}                 # gate level -> runner
    codemagic: {appId: <codemagic app id>, workflow: gantry-gate}
edges:
  - {from: efh_campus_web, to: efh_campus_server, kind: http_contract, files: [efh_campus_web/src/api/types.ts]}
seams:
  - [efh_campus_web/src/lib/chatText.ts, efh_campus_core/lib/src/chat/chat_threads.dart]
manualFiles: [pubspec.yaml, pubspec.lock, package.json, package-lock.json]
```

### 4. Plans (`schemas/plan.schema.json`)

Shaper work plans (JSON). Paths are project-prefixed and must lie inside the
write scopes. Acceptance `kind: test` names a **gate level**, never a command:

```json
{"gantry": 0, "name": "Hello greeting", "workPackages": [
  {"index": 1, "title": "Greeting function",
   "files": ["hello_pkg/lib/src/greeting.dart", "hello_pkg/test/greeting_test.dart"],
   "hubFiles": ["hello_pkg/lib/hello_pkg.dart"],
   "details": "...",
   "acceptance": [{"kind": "test", "project": "hello_pkg", "command": "unit"}]}
]}
```

### 5. Run files (`schemas/run.schema.json`)

```yaml
gantry: 0
run: hello
intent: Add a greeting function to hello_pkg with a unit test.
workspace: hello
plan: ../plans/hello.plan.json
knowledge:
  - file: hello_pkg/README.md
    sections: ["Conventions"]
routing:
  default: "claude:claude-opus-5-5"
  investigate: "lyceum:moonshotai/kimi-k3"
merge: manual                 # or auto (all-or-nothing, see below)
notify: [done, failed, needs_you]
stopRules: {noProgressRounds: 2, sameErrorTwice: stop, envFailure: escalate_once, costFuse: 3x_estimate}
steps:
  - implement: {perWpGates: [static], fixAttempts: 1}
  - gate: {levels: [static, unit]}
  - report: {}
```

---

## The step vocabulary

Steps are an engine concept; a run file can only use these seven names.

| step | what it does |
|---|---|
| `investigate` | Read-only, provider-agnostic tool loop (list/read/grep/surface/refs) over a scope; answers one question with a dossier (`dossier.md`). Facts are graded measured/assumed; unmeasured external behaviour escalates. |
| `capture` | Runs ONE consented command from the run file after human approval and copies its outputs into `captures/`. |
| `implement` | Executes the plan's work packages (or derives them from intent + dossier): budgeted context, whole files through the write guard, per-WP gates, fix loop under the stop rules, one commit per WP. |
| `gate` | Baseline-aware gates on touched projects plus their blast radius; import-vs-manifest check, seam check, red-first for new tests. |
| `triage` | Only when something is red: root causes with validated `path:line` evidence; mechanical ones are fixed, semantic ones escalate. |
| `review` | Map-reduce review (one mapper per touched project, a reducer without code); a red final gate always means NOT PASSED. |
| `report` | Writes `REPORT.md` for the next sparring conversation. |

---

## Branches and merging

- Every run works in Gantry's own clones (`<home>/repos/<project>`) in
  sibling worktrees `runs/<id>/ws/<project>` on branch `gantry/<runId>`.
- The **target branch is the remote HEAD** (`git symbolic-ref
  refs/remotes/origin/HEAD`), never an assumed `master` or `main`. A project
  `branch:` in workspace.yaml overrides it.
- `merge: manual` pushes the run branches for review.
- `merge: auto` on a succeeded run is **all-or-nothing** across repos: a
  dry-run merge in ALL touched repos first; only if every one is clean,
  merge (ff-only, else no-ff) and push each. Otherwise nothing is merged, the
  run branches are pushed and a `merge_conflict` finding is reported.
- Tags and production deploys stay human.

---

## CLI reference

Global options: `--config-root` (env `GANTRY_CONFIG_ROOT`), `--home` (env
`GANTRY_HOME`, overrides `machine.home`), `--machine` (env `GANTRY_MACHINE`).

```
gantry validate <run.yaml> [--accept-commands]   validate run + workspace + plan + stacks + machine
gantry doctor [--workspace w] [--gates]          machine, keys (names only), toolchains, repos, manifests
gantry run <run.yaml> [--accept-commands]        foreground run (Ctrl-C cancels)
gantry run --server-mode <runId>                 execute a queued/interrupted run folder (supervisor)
gantry status [runId]                            list runs; dead running runs become interrupted
gantry logs <runId> [-f]                         print / follow run.log
gantry cancel <runId>                            write cancel.request
gantry resume <runId> [--accept-commands]        resume at the first unfinished step
gantry answer <escalationId> [--option id] [--text ...]   answer an escalation
gantry submit <run.yaml> --server <url>          queue a run on the server (GANTRY_SERVER_TOKEN)
```

Commands in `capture` steps and `commands:` are not part of any stack profile
and need `--accept-commands`. Gantry never runs commands from model output.

---

## Server

`bin/server.dart` (or `/app/bin/server` in the image) serves on `PORT`
(default 8080). Environment: `GANTRY_SERVER_TOKEN` (at least 32 chars,
required), `GANTRY_CONFIG_ROOT`, `GANTRY_HOME`, `GANTRY_MACHINE`,
`GANTRY_PUBLIC_URL` (enables Codemagic callbacks and mail links), `GANTRY_BIN`.

| method | path | purpose |
|---|---|---|
| POST | `/runs` | `{runFile, acceptCommands}` (path relative to the config root) -> queued run folder |
| GET | `/runs` | list runs |
| GET | `/runs/<id>` | state, escalations, supervisor info |
| GET | `/runs/<id>/log` | run.log |
| POST | `/runs/<id>/cancel` | cancel (cancel.request, then process-tree kill) |
| POST | `/runs/<id>/resume` | resume an interrupted/failed run |
| POST | `/escalations/<id>/answer` | `{option, text}` |
| POST | `/callbacks/codemagic/<jobId>` | Codemagic callback; header `X-Gantry-Callback-Token` (no bearer) |
| GET | `/ui`, `/ui/runs/<id>` | tiny read-only HTML view; open `/ui?token=...` once for a cookie |

All endpoints except the callback require `Authorization: Bearer <token>`.
The server runs `git pull --ff-only` on the config root before it spawns a run.

## Local mode vs. server

- **Local** (`gantry run`): the run executes in the foreground process;
  Ctrl-C or `gantry cancel` cancels cooperatively.
- **Server**: one OS process per run (`gantry run --server-mode <id>`),
  `maxConcurrentRuns` respected, boot recovery marks dead runs interrupted.
  Hard cancel = cancel.request, then a **process-tree kill** via recursive
  `pgrep -P` + kill (SIGTERM deepest-first, SIGKILL after a grace). `setsid`
  is never required; it is only used as an extra when detected on Linux.

## Permission tiers

1. **Read**: investigate, triage and review read the worktrees (dot files never).
2. **Write**: model output reaches disk only through the scoped write guard:
   project write scopes, stack extensions, manifests and `manualFiles` read-only.
3. **Execute**: stack gate commands always; capture/run commands only with
   consent; never model output.
4. **Commit/push**: Gantry commits on `gantry/<runId>` and pushes run branches.
5. **Merge**: only with `merge: auto`, all-or-nothing, after a succeeded run.
6. **Human only**: manifests, CI config, tags, production deploys, escalations.

## Run folder anatomy

```
<home>/runs/<yyyy-mm-dd_hhmm>_<workspace>_<run>/
  run.yaml, plan.json, workspace.yaml   frozen inputs
  origin.json                           where the run file came from
  state.json                            resumable state (status, step results, cost, active time)
  events.jsonl                          every event (append-only, AI-readable)
  run.log                               one line per event
  env.json                              toolchains, versions, target branches
  calls/                                every AI call (redacted)
  gates/                                baselines, gate reports, codemagic artifacts (gates/<jobId>/)
  wps/                                  every work-package attempt
  investigate/, dossier.json, dossier.md
  triage/, review.json, review.md
  escalations/, answers/                questions and answers (files - any process can answer)
  captures/, callbacks/
  artifacts.json                        the step blackboard
  ws/<project>                          worktrees on gantry/<runId>
  baseline/<project>                    detached worktrees at the base commit
  REPORT.md                             paste this into the next sparring conversation
```

## Codemagic runner (macOS gates)

A machine runner `kind: codemagic` (`tokenEnv` names the API token) runs gate
levels that a project maps to it (`runners: {integration: mac}`) on the
project's `codemagic: {appId, workflow}`. Per job Gantry pushes
`gantry/<runId>` from its cached clone, triggers the workflow with
`GANTRY_RUN_ID`, `GANTRY_JOB`, and in server mode `GANTRY_CALLBACK_URL` +
`GANTRY_CALLBACK_TOKEN`, waits (callback file every 5 s, build status every
60 s; local mode polls only), downloads artifacts into `gates/<jobId>/` and
deletes the remote run branch afterwards - also on failure, timeout and
cancel. A timeout is an environment failure. The workflow template is
`templates/codemagic.gantry-gate.template.yaml`. Only work that is committed on
the run branch reaches Codemagic. Codemagic API fields are kept in
`lib/src/runners/codemagic_client.dart` and must be verified against the
current docs.

## Writing a run file in sparring

1. Name the intent in one sentence: what Frank can see when it worked.
2. Pick the workspace; check `branch:` only if the target is not the remote HEAD.
3. Unknown territory or a cross-repo change? Start with `investigate` (a
   sharp question, a narrow scope, `maxRounds` 4-8) - optionally a run with
   only `investigate` + `report` first.
4. A plan exists? `plan:` + `implement` (mode plan). Otherwise `implement:
   {mode: derive}` after investigate.
5. Gates: `perWpGates: [static]` in implement, `gate: {levels: [static, unit]}`
   at the end. Add `triage` when red gates should be worked on, `review` for
   multi-project changes.
6. Always end with `report`.
7. Route expensive roles deliberately (`routing.investigate` can be a cheaper
   non-Claude model).
8. `gantry validate` before `gantry run`; fix every error it names (file and
   key path are in the message).

## The hello example

`examples/hello` is a complete config root for the value moment on the Mac
(see `examples/hello/README.md`):

```bash
fvm dart run bin/gantry.dart --config-root examples/hello doctor
fvm dart run bin/gantry.dart --config-root examples/hello run examples/hello/workspaces/hello/runs/hello.run.yaml
```

It clones a tiny Dart package from a local bare repo, implements one work
package on `gantry/<runId>`, shows static/unit gates as baseline vs. now and
leaves `REPORT.md`.

## Docker

```bash
docker build --secret id=gh_token,env=GH_TOKEN -t gantry .
```

The image contains `/app/bin/server` and `/app/bin/gantry` on a
Flutter/Dart/Node/git runtime. Mount the config root (`GANTRY_CONFIG_ROOT`)
and `/srv/gantry` (home), provide git credentials for the project repos and run
it behind a reverse proxy as its own container.

## Development

```bash
fvm dart analyze --fatal-infos && fvm dart test
```

The core package is a git dependency pinned to a tag; local development uses
the gitignored `pubspec_overrides.yaml`.
