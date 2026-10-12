# GANTRY.md — Gantry: what it is, how to drive it, what we learned

> **Purpose.** Everything an AI sparring partner (or Frank after a break) needs to
> operate Gantry WITHOUT seeing its code: write workspace/run/plan files, give the
> exact CLI commands, read run results, and know the traps. CONCEPT.md is the design
> history (why); this file is the current truth (what and how). ROADMAP.md holds the
> next steps. Status: 2026-10-11, Gantry 0.1.0 on ohlhof_software_ai_core v0.1.2.

---

## 0. For the AI reading this

You help Frank run Gantry. Your output is (a) config files as complete file contents
with their exact path below `gantry_workspaces/`, and (b) copyable CLI blocks.

Rules:
1. Use only the keys and step types documented in §4-§5. Unknown keys are warnings,
   unknown step types are errors. Never invent a step type.
2. Never write secrets into any file. Config files hold env variable NAMES only.
3. Every command block starts with `gantry validate` (or `doctor`) before `run`.
4. Plans name files as `<project>/<path>` inside the project's write scopes, never
   manifests (`pubspec.yaml`, `package.json`). Packages become manual tasks.
5. For unknown or cross-repo changes, propose an investigate-only run first
   (`investigate` + `report`), then write the plan from its `dossier.md`.
6. When you need code to write plan details, ask for the files or a dossier. Never guess paths.
7. Commands in `capture` steps or `commands:` need `--accept-commands`. Gantry never
   executes commands from model output.
8. Merge is `manual` unless Frank says otherwise (see §7 on local repos).

---

## 1. What Gantry is

A run-file driven AI build engine: a Dart library + the `gantry` CLI + a small shelf
server. It runs **bounded loops under a human-authored contract**:

- A `*.run.yaml` lists steps from a fixed vocabulary.
- Every loop has a budget, a stop condition and a written trail (the run folder).
- Decisions Gantry may not make are **escalated** (the run pauses and asks), never
  decided silently.

Thesis: *context-assembled multi-call instead of context-complete single call*.
Retrieval is an explicit step (`investigate`). Gates compare against a baseline
("gates inform, never mislead"). Everything is config-as-code.

Stance: Iron Man suit, not droid army. Frank thinks, decides and is accountable;
Gantry executes, verifies, diagnoses, reports.

---

## 2. Repos and how they relate

| Repo | Role |
|---|---|
| `ohlhof_software_gantry` | The engine (CLI + server). Docs: GANTRY.md, ROADMAP.md, CONCEPT.md, README.md, `schemas/`, `examples/hello`. |
| `ohlhof_software_ai_core` | Shared pure-Dart AI core: providers (Claude, Gemini, OpenAI, OpenAI-compatible/Lyceum), retry, usage/prices, StageRunner, ScopedPathGuard, ShellRunner. Also used by the production draft API. |
| `gantry_workspaces` | **The config root** (private): machine, stacks, workspaces, plans, run files, findings ledger. |
| `ohlhof_software_project_draft_api` | Production API, runs on core since W0b (2026-10). Not part of Gantry. |
| `ai_project_shaper` | The old macOS tool (Mega Shaper). Untouched, still usable for greenfield bursts. |

Core is a git dependency pinned to a tag (`ref: v0.1.2`). Locally a gitignored
`pubspec_overrides.yaml` points to `../ohlhof_software_ai_core`. Any resolve outside
the Mac (Docker, CI) must be allowed to re-resolve core with credentials (see §11).

---

## 3. Two roots on Frank's Mac

| Root | Path | Versioned | Content |
|---|---|---|---|
| Config root | `/Users/frankohlhof/Development/ai_projects/gantry_workspaces` | yes (private repo) | what humans/AI write |
| Gantry home | `/Users/frankohlhof/gantry-home` | no | `runs/<runId>/` (every run's trail) and `repos/` (Gantry's own clones) |

Recommended invocation: compile once (recompile after Gantry updates) and alias:

```
(cd /Users/frankohlhof/Development/ai_projects/ohlhof_software_gantry && mkdir -p build && fvm dart compile exe bin/gantry.dart -o build/gantry)
```

```
echo "alias gantry='/Users/frankohlhof/Development/ai_projects/ohlhof_software_gantry/build/gantry --config-root /Users/frankohlhof/Development/ai_projects/gantry_workspaces'" >> ~/.zshrc && source ~/.zshrc
```

Without the alias, from `ohlhof_software_gantry/`:
`fvm dart run bin/gantry.dart --config-root ../gantry_workspaces <command>`.
All examples below use `gantry ...`.

---

## 4. The config files (all declare `gantry: 0`)

```
gantry_workspaces/
  machine/machine.yaml
  stacks/<stack>.stack.yaml            overrides of built-in stacks
  workspaces/<ws>/workspace.yaml
  workspaces/<ws>/plans/*.plan.json    optional
  workspaces/<ws>/runs/*.run.yaml
  workspaces/<ws>/findings.jsonl       written by Gantry (append-only, committed, merge=union)
```

JSON Schemas for all five live in `ohlhof_software_gantry/schemas/`.

### 4.1 machine.yaml (Frank's current file)

```yaml
gantry: 0
name: frank-mac
home: /Users/frankohlhof/gantry-home
pathDirs: [/opt/homebrew/bin, /Users/frankohlhof/.nvm/versions/node/v22.23.2/bin]
providers:
  claude: {kind: anthropic, keyEnv: CLAUDE_API_KEY}
  gemini: {kind: gemini, keyEnv: GEMINI_API_KEY}
  lyceum: {kind: openai_compatible, baseUrl: https://api.lyceum.technology/openai/v1, keyEnv: LYCEUM_API_KEY, streaming: true}
toolchains:
  npm: {cmd: npm, versionCmd: npm --version}
  flutter: {cmd: fvm flutter, versionCmd: fvm flutter --version}
  dart: {cmd: fvm dart, versionCmd: fvm dart --version}
  node: {cmd: node, versionCmd: node --version}
  npx: npx
runners:
  local: {kind: local}
limits: {maxConcurrentRuns: 1, commandTimeout: 20m}
mail: {hostEnv: SMTP_HOST, portEnv: SMTP_PORT, userEnv: SMTP_USERNAME, passEnv: SMTP_PASSWORD, to: frank.ohlhof@gmail.com, from: frank-ole@ohlhof-software.dk}
```

Keys:
- `name`, `home`: required.
- `pathDirs`: **folders** (not binaries). Child processes get ONLY these plus
  `/usr/local/bin:/usr/bin:/bin`. PATH is never inherited.
- `providers.<id>`: `kind` (anthropic | gemini | openai | openai_compatible), `keyEnv`
  (an env NAME), `baseUrl` (required for openai_compatible), `streaming`.
- `toolchains.<name>`: a command string or `{cmd, versionCmd}`. The name is the gate
  placeholder `{name}`.
- `runners.<id>`: `kind` local | codemagic (`tokenEnv` required), `labels`, `baseUrl`.
  `local` always exists.
- `limits`: `maxConcurrentRuns` (2), `maxRunWallTime` (6h), `commandTimeout` (20m).
- `mail`: every `*Env` is an env NAME. Mail is sent only for events listed in a run's `notify`.
- `prices`: `<model prefix>: {in, out}` in $ per million tokens (overrides core defaults).

Secrets live in the macOS Keychain and are exported in `~/.zshrc` via
`security find-generic-password -a "$USER" -s <NAME> -w`. Check a shell:

```
for v in CLAUDE_API_KEY GEMINI_API_KEY LYCEUM_API_KEY SMTP_PASSWORD; do [ -n "${(P)v}" ] && echo "$v set" || echo "$v missing"; done
```

### 4.2 Stack profiles

Built in: `flutter`, `dart`, `vite-react`, `node-lab` (no gates). An override file
replaces a built-in entirely; the file name stem must equal `stack:`. Frank's
overrides add `pub get` / `npm ci`, because fresh worktrees have no
`.dart_tool`/`node_modules`:

| stack | gates (Frank's overrides) |
|---|---|
| dart | `static: "{dart} pub get && {dart} analyze --fatal-infos"`, `unit: "{dart} pub get && {dart} test"` |
| flutter | `static: "{flutter} pub get && {flutter} analyze"`, `unit: "{flutter} pub get && {flutter} test"` |
| vite-react | `static: "{npm} ci && {npx} tsc -p tsconfig.app.json --noEmit"`, `build: "{npm} ci && {npm} run build"` |
| node-lab | none (built-in) |

Other keys: `detect`, `toolchain`, `manifest` (always read-only), `importCheck`
dart|ts|none, `surface` dart|ts|none, `writeExtensions`, `envPatterns` (output
fragments that classify a failure as an environment failure, never sent to a model).
Gate templates are the **only** source of gate commands.

### 4.3 workspace.yaml

```yaml
gantry: 0
workspace: efh
projects:
  - name: efh_campus_core              # = folder name (path deps resolve by it, see §7)
    repo: /Users/frankohlhof/Development/ai_projects/efh_campus_core   # git URL or absolute local path
    # branch: develop                  # optional; default = the remote HEAD, never assumed
    stack: dart
    scopes: {write: [lib, test]}
    # runners: {integration: mac}      # gate level -> machine runner
    # codemagic: {appId: <id>, workflow: gantry-gate}
edges:                                 # declared dependencies (path deps are auto-detected)
  - {from: efh_campus_web, to: efh_campus_server, kind: http_contract, files: [efh_campus_web/src/api/types.ts, efh_campus_core/lib/src/json/campus_json.dart]}
seams:                                 # files that must change together
  - [efh_campus_web/src/lib/chatText.ts, efh_campus_core/lib/src/chat/chat_threads.dart]
knowledge: []                          # attached to EVERY call; prefer per-run sections
manualFiles: [pubspec.yaml, pubspec.lock, package.json, package-lock.json, analysis_options.yaml, Info.plist, Podfile]
```

Existing workspaces: `efh` (app flutter, core dart, server dart, web vite-react, lab
node-lab; all local repo paths; knowledge in `efh_ai_campus_app/SHAPER.md`).

### 4.4 plan.json (Shaper work-plan shape)

```json
{
  "gantry": 0,
  "name": "Web delete/move",
  "goal": "markdown",
  "valueMoment": "what Frank sees when it worked",
  "coreRisk": "assumption a1",
  "assumptions": [{"id": "a1", "text": "...", "recommendation": "...", "status": "confirmed", "userNote": ""}],
  "workPackages": [{
    "index": 1,
    "title": "Core gateway methods",
    "goal": "one line",
    "deliverable": "verifiable",
    "files": ["efh_campus_core/lib/src/gateway/on_device_gateway.dart"],
    "hubFiles": ["efh_campus_core/lib/efh_campus_core.dart"],
    "details": "self-contained instructions: what to add, data flow, what to reuse, what NOT to touch",
    "manualTasks": [],
    "acceptance": [
      {"kind": "test", "project": "efh_campus_core", "command": "unit", "text": "..."},
      {"kind": "code", "text": "checkable by reading code"}
    ]
  }]
}
```

- `files` are owned exclusively by one WP. `hubFiles` are touched additively by several.
- `acceptance.kind: test` names a **gate level** of that project's stack, never a command.
- `validate` rejects paths outside write scopes and manual files.
- 3-8 files per WP; foundations/contracts first.

### 4.5 run.yaml

```yaml
gantry: 0
run: web-delete-move                   # becomes part of the run folder name
intent: >
  One paragraph: what this run achieves, what must stay unaffected.
workspace: efh
plan: ../plans/web-delete-move.plan.json   # relative to THIS file; optional
knowledge:
  - file: efh_ai_campus_app/SHAPER.md
    sections: ["6. Der Campus", "7. Gelernte Lektionen"]   # heading text, case-insensitive, prefix ok
  # - efh_campus_core/README.md        # plain string = whole file
routing:                               # <providerId>:<model>; default is required
  default: "claude:claude-opus-5-5"
  investigate: "claude:claude-opus-5-5"
  # implement / triage / review route separately (derive uses implement)
merge: manual                          # manual | auto
notify: [done, failed, needs_you]
stopRules: {noProgressRounds: 2, sameErrorTwice: stop, envFailure: escalate_once, costFuse: 3x_estimate}
steps:
  - investigate: {question: "...", scope: [efh_campus_core/lib, efh_campus_web/src], maxRounds: 8}
  - implement: {perWpGates: [static], fixAttempts: 2}
  - gate: {levels: [static, unit]}
  - triage: {escalate: [contract_change, shared_vs_split, security_rule]}
  - review: {}
  - report: {}
```

---

## 5. Step vocabulary (fixed)

| step | options (defaults) | what it does |
|---|---|---|
| `investigate` | `question` (req), `scope` (project-prefixed prefixes; empty = whole workspace), `maxRounds` (6), `stopIf` | Read-only tool loop (list/read/grep/surface/refs) → `dossier.md`/`dossier.json`. Facts graded measured/assumed. **Unmeasured external behaviour escalates** (capture / proceed / abort) unless a later `capture` step exists. Stops on done, maxRounds, token budget (6× implement context budget) or 2 rounds without a new file. |
| `capture` | `command` (req, consented), `runner` (local), `approve` human\|none, `outputs` (globs relative to `runs/<id>/ws`) | Asks approval, runs ONE command in `runs/<id>/ws` (all worktrees as siblings), copies outputs to `runs/<id>/captures/`. |
| `implement` | `mode` plan\|derive (plan when `plan:` set), `perWpGates` ([]), `fixAttempts` (2), `contextBudgetTokens` (150000) | Per WP: budgeted context (owned+hub+dossier+contract+imports full, rest as surface map), whole files through the write guard, per-WP gates, fix loop under stop rules, one commit per WP. Derive writes `derived.plan.json`. |
| `gate` | `levels`, `blastRadius` auto\|off, `extra` [{project, gate}] | Baseline-aware gates on touched projects + dependents (path deps + edges) + plan acceptance tests; import-vs-manifest check; seam check; red-first for new tests. |
| `triage` | `escalate` (classes Frank always decides) | Only when red. Root causes with validated `path:line` evidence; mechanical → fix WP; semantic → escalation; re-evaluates gates, max 2 cycles. |
| `review` | `mode` map_reduce, `autoFix` (false) | One mapper per touched project (that project in full), reducer checks seams. Red final gate = NOT PASSED. Follow-ups only for blocker/major. |
| `report` | — | `REPORT.md` (11 sections) for the next sparring conversation. Always last. |

Escalation classes: contract_change, shared_vs_split, unmeasured_external_behaviour,
security_rule, env_failure, manifest_change, ci_config_change, capture_approval,
cost_fuse, merge_conflict, other.

---

## 6. CLI

```
gantry validate <run.yaml> [--accept-commands]
gantry doctor [--workspace <ws>] [--gates]       # --gates runs pub get/npm ci + static gate in throwaway sibling worktrees
gantry run <run.yaml> [--accept-commands]        # foreground; tails run.log; Ctrl-C CANCELS
gantry status [runId]                            # list / step details; shows "waiting: <escalationId>"
gantry logs <runId> [--follow]                   # second terminal; Ctrl-C here only stops watching
gantry answer <escalationId> --option <id> [--text "..."]   # positional option id also works
gantry cancel <runId>
gantry resume <runId> [--accept-commands]        # restarts at the first unfinished step, reuses worktrees and stored answers
gantry submit <run.yaml> --server <url>          # server queue (GANTRY_SERVER_TOKEN)
```

Standard flow for a run:

```
gantry validate /Users/frankohlhof/Development/ai_projects/gantry_workspaces/workspaces/efh/runs/<name>.run.yaml
```

```
gantry run /Users/frankohlhof/Development/ai_projects/gantry_workspaces/workspaces/efh/runs/<name>.run.yaml
```

Second terminal while it runs: `gantry status <runId>`, read
`~/gantry-home/runs/<runId>/escalations/*.md`, then `gantry answer ...`.
The run terminal must have the API keys; the second terminal doesn't.

---

## 7. Behaviour and traps (all learned the hard way)

- **Only committed state exists for Gantry.** It clones your repos into `~/gantry-home/repos/`
  and works in worktrees `runs/<id>/ws/<project>` on branch `gantry/<runId>`. Commit
  (SHAPER.md, fixtures, code) before a run.
- **Local repo paths:** `merge: manual` pushes `gantry/<runId>` into your local repo as a
  branch (review/merge it there). `merge: auto` pushes into the target branch, which
  **fails for a non-bare local repo with that branch checked out**. Auto-merge needs GitHub
  remotes. Auto-merge is all-or-nothing across repos.
- **Project name = folder name.** Path deps (`path: ../efh_campus_core`) resolve through
  the sibling layout and feed blast radius.
- **Child environment is explicit:** PATH (from `pathDirs`), HOME, PUB_CACHE,
  FVM_CACHE_PATH, CI=true, LANG. Nothing else. A capture command that needs credentials
  must reference them explicitly (e.g. `LAB_ACCOUNTS=/abs/path/accounts.json npm run ...`
  in the consented command). Never put secret values into run files.
- **Gitignored files are absent in worktrees** (`.env`, `accounts.json`, `out/`).
- **Captured outputs land in `runs/<id>/captures/`** and are NOT readable by a later
  `investigate` (v1 gap). Durable route: commit sanitized fixtures + knowledge facts, then re-run.
- **Escalations pause the run** (status `waiting_human`, active time paused). There is no
  timeout auto-decision. With `notify: [needs_you]` a mail arrives.
- **Answer `capture` on an unmeasured-behaviour escalation = the run ends `failed`.** That
  is intended: it stopped instead of guessing.
- **Missing provider key** = a warning at validate; the run fails at the first AI call
  after preparing worktrees (cheap but annoying; fix on the roadmap).
- **Cost estimate** is a rough heuristic (investigate 40k in/round). Real runs often exceed
  it; the 3× fuse then escalates. `continue` is fine.
- **pathDirs with nvm** contains the Node version. A Node update breaks `doctor` until the
  path is edited.
- **Flutter**: only `static`/`unit` are gated. Integration, live contract and E2E are not
  gates (no Codemagic yet). The Codemagic runner is implemented but **never verified**.
- **findings.jsonl** is committed with `merge=union` (`.gitattributes`).

---

## 8. Reading a run

`~/gantry-home/runs/<yyyy-mm-dd_hhmm>_<ws>_<run>/`:
`REPORT.md` (paste into sparring), `run.log` (one line per event), `events.jsonl`,
`dossier.md`, `investigate/round_*.json` (what the model asked for and why),
`wps/` (every WP attempt), `gates/` (baselines and reports), `calls/` (every AI call,
redacted), `escalations/` + `answers/`, `review.md`, `triage/`, `env.json`, `ws/<project>`.

For AI debugging: paste `REPORT.md`; on errors add the tail of `run.log`.

---

## 9. Proven vs. unproven (2026-10-11)

| Proven live | Only unit-tested / never live |
|---|---|
| hello: implement → gate (baseline, fix loop) → report → run branch push | implement on a multi-repo workspace (EFH) |
| doctor + `--gates` on all 5 EFH projects | triage, review, capture in a real run |
| investigate on EFH with 6 models, escalation + answer flow | auto-merge; mail; server mode end to end; Codemagic |
| core in production (draft API, golden payload tests) | deepen/ensemble investigate (not built) |

---

## 10. Investigate benchmark (EFH delete/move, n = 1 per model)

| Model | Cost | Time | Verdict |
|---|---|---|---|
| Claude Opus 5.5 | $1.00 | 1.8 min | A−: best measurement plan and decision framing, fastest; skipped some files |
| DeepSeek v4.1 flash | $0.43 | 5.8 min | A: most implementation-ready; ghost-conversation find |
| Kimi k3 | $2.23 | 19.5 min | A: deepest mechanisms (cache resurrection, mirrors); slowest, most expensive |
| DeepSeek v4 pro | $1.05 | 2.3 min | A−: complete cited inventory |
| Qwen 3.8 | $0.98 | 4.4 min | A−: broad, strong cross-session reasoning |
| Gemini 3.8 flash | $0.37 | 2.4 min | B: correct but shallow (synthesis, not reading, is the gap) |

Learnings:
- Externalized retrieval makes investigate **correct** on any model and **deep** on
  good models. Depth tracked output volume, except for Claude.
- Strong models have different blind spots. Two dossiers contradicted each other
  with citations, so merging needs a verification step.
- Default routing for investigate: Claude; DeepSeek flash as the cheap vendor-independent option.

---

## 11. Lessons from building Gantry (keep)

1. Stream "done" must be captured at listen time (ShellRunner drain bug: 3 s per command).
2. fvm parses pubspec.yaml itself: one YAML indentation error kills every fvm command.
3. With `pubspec_overrides.yaml` the lock flips path↔git. Every resolve outside the Mac
   must re-resolve with credentials (Docker: secret on BOTH `pub get` steps, no `--offline`).
4. Environment differences produce false reds (doctor sibling layout, inherited PATH,
   global git config). Checks must reproduce the run's environment.
5. `pathDirs` entries are folders; `*Env` values are names. Both mistakes happened.
6. `export` lives per shell; keys belong in the Keychain + `~/.zshrc`.
7. Self-written tests can assert the wrong thing (flaky tail test). Red-first applies to tests too.
8. Never `<variable>` in Dart doc comments (`unintended_html_in_doc_comment`); use backticks.
9. Repo transfers to the org migrate Actions secrets with a delay. Wait before re-creating them.
