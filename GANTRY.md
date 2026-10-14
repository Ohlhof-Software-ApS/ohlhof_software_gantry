# GANTRY.md — Gantry: what it is, how to drive it, what we learned

> **Purpose.** Everything an AI sparring partner (or Frank after a break) needs to
> operate Gantry WITHOUT seeing its code: write workspace/run/plan files, give exact
> CLI commands, answer escalations, read results, know the traps. CONCEPT.md = design
> history (why); this file = current truth (what and how); ROADMAP.md = next steps;
> gantry_workspaces/EXPERIMENT-LOG.md = measured runs.
> Status: 2026-10-14 · Gantry v1.3 (builds 0, 1, 1b, 2a, 2b-1 merged) on
> ohlhof_software_ai_core v0.1.5.

---

## 0. For the AI reading this

You help Frank run Gantry. Output: (a) complete config files with their path below
`gantry_workspaces/`, (b) copyable CLI blocks, (c) concrete escalation answers.

Rules:
1. Only keys and step types documented here. Unknown keys warn, unknown steps error.
2. Never write secrets. Config files hold env variable NAMES only.
3. Every command block for a run starts with `gantry validate`.
4. Plans name files as `<project>/<path>` inside write scopes, never manual files
   (manifests, locks, analysis_options). Packages become manual tasks.
5. Unknown or cross-repo change: investigate-only run first, or let derive plan it.
6. Never guess paths or APIs. Ask for files, a dossier, or a grep.
7. Decisions: one testable rule per `deliverable` decision; run-wide guardrails are
   `kind: constraint`. Resolve known trade-offs IN the decisions (open trade-offs make
   flash models spiral).
8. A decision that changes existing behaviour must name (own) the tests that assert
   the old behaviour; WPs must own the test helpers their tests need.
9. Merge is `manual`. Gantry is driven from Frank's Mac.
10. Pragmatism: never plan abstractions, interfaces, DI layers, config options or test
    layers "for later". Structure only when a measurement demands it.

---

## 1. What Gantry is, and its principles

A run-file driven AI build engine: Dart library + `gantry` CLI + small shelf server.
Bounded loops under a human-authored contract, every loop with budget, stop rule and
written trail; decisions Gantry may not make are escalated, never decided silently.

**Iron Man suit, not droid army.** Frank picks targets (intent + decisions) and answers
escalations; Gantry executes, verifies, diagnoses, reports.

Design principles (all measured in this project):
1. **Optimise reliability per human hour.** Cost and speed are recorded, not optimised,
   until runs are reliable. A $100 run that does a day's work reliably is a win.
2. **Bounded calls.** Every AI call is planned to need at most about a quarter of the
   model's output cap (reasoning included). The cap is a fuse, never the plan.
   Workspace growth increases the number of calls, never the size of one call.
3. **Decisions before calls.** A call must not have to resolve an open trade-off.
   Gantry surfaces open questions before implementing.
4. **Judged by gates + decision coverage + a constant reviewer**, never by run status.
5. **Measured triggers only.** Structure (splits, module boundaries, new mechanisms) is
   proposed when a measurement crosses a threshold, as an escalation. MonolithFirst.
6. **Model independence.** Any role can run on any provider; per-model profiles adapt
   budgets. Today: building runs fully on Lyceum (DeepSeek flash + Kimi fallback);
   review still needs Claude (see §9).

---

## 2. Repos

| Repo | Role |
|---|---|
| `ohlhof_software_gantry` | Engine. Docs: GANTRY.md, ROADMAP.md, CONCEPT.md, README.md, `schemas/` |
| `ohlhof_software_ai_core` | Shared core: providers (Claude, Gemini, OpenAI, openai-compatible/Lyceum), retry, usage/prices, StageRunner, StreamWatchdog, ScopedPathGuard, ShellRunner. Also used by the production draft API (pinned v0.1.2). |
| `gantry_workspaces` | Config root (private): machine, stacks, workspaces, plans, runs, findings, EXPERIMENT-LOG |
| `ai_project_shaper` | The old Mega Shaper. Untouched. |

**Core pinning.** Gantry depends on core via git `ref: v0.1.5`. Locally a gitignored
`pubspec_overrides.yaml` points to `../ohlhof_software_ai_core`. The **committed
`pubspec.lock` is the git-resolved one** (so Gantry worktrees do not drift); the local
path flip is hidden with `git update-index --skip-worktree pubspec.lock`. To change
dependencies: `--no-skip-worktree`, move the override aside, `pub get`, commit, restore.

Core release routine: merge → bump `version` + CHANGELOG → `git tag vX && git push
origin main vX` → bump Gantry `ref:` → re-resolve lock in git mode → test → compile.

---

## 3. Two roots and setup

| Root | Path | Content |
|---|---|---|
| Config root | `/Users/frankohlhof/Development/ai_projects/gantry_workspaces` (versioned) | what humans/AI write |
| Gantry home | `/Users/frankohlhof/gantry-home` (not versioned) | `runs/<runId>/`, `repos/` (Gantry's clones) |

First-time setup (the alias does not exist until you create it):

```
cd /Users/frankohlhof/Development/ai_projects/ohlhof_software_gantry && fvm dart pub get && mkdir -p build && fvm dart compile exe bin/gantry.dart -o build/gantry
```

```
grep -q "alias gantry=" ~/.zshrc || echo "alias gantry='/Users/frankohlhof/Development/ai_projects/ohlhof_software_gantry/build/gantry --config-root /Users/frankohlhof/Development/ai_projects/gantry_workspaces'" >> ~/.zshrc
```

**The binary is a snapshot: recompile after every merge into Gantry.** `build/` is
gitignored. API keys live in the Keychain and are exported in `~/.zshrc`; the run
terminal needs them (`source ~/.zshrc`).

---

## 4. Config files (all declare `gantry: 0`)

```
gantry_workspaces/
  machine/machine.yaml
  stacks/<stack>.stack.yaml
  workspaces/<ws>/workspace.yaml
  workspaces/<ws>/plans/*.plan.json
  workspaces/<ws>/runs/*.run.yaml
  workspaces/<ws>/findings.jsonl        (written by Gantry, merge=union)
  EXPERIMENT-LOG.md
```

### 4.1 machine.yaml

```yaml
gantry: 0
name: frank-mac
home: /Users/frankohlhof/gantry-home
pathDirs: [/opt/homebrew/bin, /Users/frankohlhof/.nvm/versions/node/v22.23.2/bin]
providers:
  claude: {kind: anthropic, keyEnv: CLAUDE_API_KEY}
  gemini: {kind: gemini, keyEnv: GEMINI_API_KEY}
  lyceum: {kind: openai_compatible, baseUrl: https://api.lyceum.technology/openai/v1, keyEnv: LYCEUM_API_KEY, streaming: true}
models:
  lyceum:
    maxOutputTokens: 65536
    watchdog: {enabled: true}
  claude:
    maxOutputTokens: 128000
    budgets: {investigate: 24000, derive_skeleton: 12000, derive_details: 12000, implement: 48000, triage: 16000, review: 24000}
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

- `pathDirs`: folders, not binaries. PATH is never inherited.
- `models.<key>`: key = `<providerId>:<model>` (exact route) or `<providerId>`
  (provider default). Lookup: exact route → provider default → built-ins. Keys:
  `maxOutputTokens` (the fuse sent as max_tokens), `budgets` (planned output per role
  incl. reasoning; roles investigate, derive_skeleton, derive_details, implement,
  triage, review; built-in defaults 16k/8k/8k/20k/12k/12k; clamped to
  maxOutputTokens), `watchdog` (`{enabled, ...thresholds}`, openai-compatible only),
  `extraBody` (`{default: {...}, <role>: {...}}`, merged into openai-compatible payloads;
  reserved keys are never overridden).
- Measured: Lyceum caps output at ~65k incl. reasoning; DeepSeek flash ignores
  `reasoning_effort` (do not send it).
- Profiles are read at run start.

### 4.2 Stacks (Frank's overrides replace built-ins entirely)

| stack | gates | writeExtensions |
|---|---|---|
| dart | `static: "{dart} pub get && {dart} analyze --fatal-infos"`, `unit: "{dart} pub get && {dart} test"` | `[.dart, .json]` |
| flutter | `static: "{flutter} pub get && {flutter} analyze"`, `unit: "{flutter} pub get && {flutter} test"` | `[.dart]` |
| vite-react | `static: "{npm} ci && {npx} tsc -p tsconfig.app.json --noEmit"`, `build: "{npm} ci && {npm} run build"` | built-in |
| node-lab | none | built-in |

A file type a plan names must be in `writeExtensions`, otherwise its change silently
becomes a manual task. The flutter override drops the built-in `integration` level.

### 4.3 workspace.yaml

```yaml
gantry: 0
workspace: efh
projects:
  - name: efh_campus_server            # = folder name (path deps resolve by it)
    repo: /Users/frankohlhof/Development/ai_projects/efh_campus_server
    # branch: bench-base               # optional; default = remote HEAD
    stack: dart
    scopes: {write: [bin, lib, test, migrations]}
edges:
  - {from: efh_campus_web, to: efh_campus_server, kind: http_contract, files: [efh_campus_web/src/api/types.ts, efh_campus_core/lib/src/json/campus_json.dart, efh_campus_core/lib/src/json/heft_json.dart]}
seams:                                 # pairs; all-or-nothing per entry
  - [efh_campus_web/src/lib/chatText.ts, efh_campus_core/lib/src/chat/chat_threads.dart]
manualFiles: [pubspec.yaml, pubspec.lock, package.json, package-lock.json, analysis_options.yaml, Info.plist, Podfile]
```

Workspaces today: `efh` (5 projects, live branches), `efh-bench` (same, all pinned to
`branch: bench-base` = pre-A3 state: core 98e74cb, server 354b8c1), `gantry` (Gantry +
core). Write scopes double as read scopes; removing a project removes it from blast
radius too.

### 4.4 plan.json

```json
{
  "gantry": 0, "name": "...", "goal": "...", "valueMoment": "...", "coreRisk": "a1: ...",
  "assumptions": [{"id": "a1", "text": "...", "recommendation": "...", "status": "confirmed", "userNote": ""}],
  "decisions": [],
  "workPackages": [{
    "index": 1, "title": "...", "goal": "...", "deliverable": "...",
    "files": ["<project>/<path>"], "hubFiles": ["<project>/<path>"],
    "covers": ["decisionId"],
    "details": "self-contained instructions incl. evidence and what NOT to touch",
    "manualTasks": [],
    "acceptance": [{"kind": "test", "project": "<project>", "command": "unit", "text": "..."}]
  }]
}
```

- `files` exclusive per WP; `hubFiles` additive. New files allowed; deletion via
  implement output `deleteFiles`.
- Every deliverable decision must be covered by some WP (`validate` warns, implement
  escalates). Constraints are exempt.
- `acceptance.command` names a gate level of that project's stack.
- WP sizing: Gantry estimates output locally (owned files written whole + 30% of hub
  files + overhead) and escalates WPs over the implement budget. Whole-file writes
  make big files expensive: a 75k-char file costs ~19k output tokens per touch.

### 4.5 run.yaml

```yaml
gantry: 0
run: bench-bff-deepseek
intent: >
  What the run achieves, what must stay unaffected.
workspace: efh-bench
# plan: ../plans/x.plan.json          # omit for derive mode
decisions:
  - {id: debugoff, text: "One testable rule."}
  - {id: stable, kind: constraint, text: "Run-wide guardrail."}
knowledge:
  - file: efh_ai_campus_app/SHAPER.md
    sections: ["12. Web-Frontend-PoC"]  # any heading level, prefix ok, includes sub-sections
routing:
  default: "lyceum:deepseek/deepseek-v4.1-flash"
  review: "claude:claude-opus-5-5"
merge: manual
notify: [done, failed, needs_you]
stopRules: {noProgressRounds: 2, sameErrorTwice: stop, envFailure: escalate_once, costFuse: 10x_estimate}
steps:
  - investigate: {question: "...", scope: [<project>/<prefix>], maxRounds: 8}
  - implement: {mode: derive, perWpGates: [static, unit], fixAttempts: 2, rescue: auto}
  - gate: {levels: [static, unit, build]}
  - triage: {escalate: [contract_change, security_rule, shared_vs_split]}
  - review: {}                          # failOn: [blocker, major] (default), fixRounds: 1
  - report: {}
```

- `costFuse`: `<n>x_estimate` (default 10x) or `<n>usd`.
- Routable roles: default, investigate, implement, triage, review (derive and rescue
  run on implement).
- `rescue`: `ask | auto | off` (default ask).
- Escalation answers with text are recorded as constraint decisions (`a<n>`) and reach
  every later prompt.

---

## 5. Steps

| step | what it does |
|---|---|
| `investigate` | Read-only tool loop (list/read/grep/surface/refs), capped surface → `dossier.md/json`. Unmeasured items carry `dependsOnAnswer`/`coveredBy`; only dependent AND uncovered items escalate; covered ones land in "Assumptions (not escalated)". Always set `scope` (surface is truncated alphabetically). |
| `implement` | Derive mode: **skeleton call** (WPs, files, covers, acceptance, **openQuestions**, exemplar-first) → open questions escalate once → **one details call per WP**. Fit check against the implement budget (one re-skeleton, then escalation; plan mode escalates directly). Per WP: budgeted context, whole files through the write guard, per-WP gates, fix loop, **completeness check** (every owned file written or listed unchanged with a reason), scoped commit (only written/deleted paths). **Rescue** on an output-exhausted call: diagnosis → constraint decision `r<wp>` → parts `<n>a`/`<n>b` → REPORT flag. |
| `gate` | Baseline-aware gates on touched projects + dependents; parses the FULL output (summary block + [E] lines + failure counter); unparsed output is never green; import-vs-manifest (directive prologue only), seam check, red-first. |
| `triage` | Only when red. Root causes with validated path:line; mechanical → fix WP (index 110+); semantic → escalation. Self-heals reliably (fixture/decision mismatches). |
| `review` | Mapper per touched project (project in full; see §8 trap), reducer with seam check and a **coverage table per deliverable decision**. Verdict NOT PASSED on red gates, findings in `failOn`, uncovered or partial decisions. Hypothetical or trigger-less majors are downgraded. Red → `review_red`: fix (fix WPs 201+, sized before running, re-gate, **convergent re-review**: only follow-ups + fix diff count) / accept / stop. |
| `report` | REPORT.md: outcome, 2a Decisions, steps, files, gates, findings, 6a Assumptions, escalations, manual tasks, cost incl. failed calls, §10 lessons only (code facts dropped). Always last. |

Run statuses: succeeded, failed, cancelled, interrupted, waiting_human,
**needs_changes** (gates green, review left red by human choice).

---

## 6. CLI

```
gantry validate <run.yaml> [--accept-commands]
gantry doctor [--workspace <ws>] [--gates]       # --gates runs static + unit + build in throwaway worktrees; red unit = WARN with test names
gantry run <run.yaml> [--accept-commands]        # foreground; Ctrl-C cancels
gantry status [runId]                            # shows waiting escalation id and class
gantry logs <runId> [--follow]
gantry answer <escalationId> --option <id> [--text "..."]
gantry cancel <runId>
gantry resume <runId>                            # reuses worktrees and answers; do not resume runs from older binaries
gantry submit <run.yaml> --server <url>
```

Never put `<` before an escalation id in zsh (input redirect).

---

## 7. Escalation playbook

| class | options | how to answer |
|---|---|---|
| `unmeasured_external_behaviour` | capture / proceed / abort | Rare since build 1. capture only if a code path depends on the answer and a capture route exists. capture ends the run `failed` (intended). |
| `shared_vs_split` (open questions) | proceed / abort | **Check each recommendation against the decisions** (one of three conflicted in the first live run). Answer `proceed` with your choices in `--text`; they become constraints. |
| `other` (coverage) | proceed / abort | Uncovered constraint-like decision → proceed. Real uncovered deliverable → abort, fix `covers`. |
| `other` (output fit) | proceed / abort | Large-cap model (Opus) → proceed (completeness check guards). Flash model → abort and split. |
| `call_failure` | retry / reroute / reroute_wp / abort (+ rescue in ask mode) | Inside a WP: `reroute_wp` to a fallback (`lyceum:moonshotai/kimi-k3`), keeping the cheap model on other WPs. `reroute` is run-wide. Recommendation text may say `reroute`; prefer `reroute_wp`. |
| `review_red` (1st) | fix / accept / stop | `fix` |
| `review_red` (2nd) | accept / stop | `accept` if only notes/variance remain, `stop` if a follow-up is still open |
| `env_failure` | retry / abort | Read the tail. Fix the environment, then retry. |
| `cost_fuse` | continue / abort | `continue` unless a loop is visible |

---

## 8. Behaviour and traps

- **Only committed state exists.** Gantry clones into `~/gantry-home/repos/`, works in
  `runs/<id>/ws/<project>` on branch `gantry/<runId>`. Commit before a run.
- **Self-hosting trap.** A Gantry-on-Gantry run is judged by the OLD binary's gates,
  derive, review and checkers. New behaviour shows only after merge + recompile.
- **Review mapper reads the touched project in full.** Gantry itself is ~600k tokens:
  even Opus then misses existing tests ("partial: no test cited"). Treat those rows as
  "verify by grep", not as missing tests. Only Claude can review large projects today.
- **Fixtures that assert old behaviour** turn red when a decision changes it; triage
  fixes them, but plans should own those tests.
- **Gitignored files are absent in worktrees** (`.env`, `accounts.json`). Captures land
  in `runs/<id>/captures/` and are not readable by investigate.
- **Local repo paths:** `merge: manual` pushes the run branch into your local repo;
  `merge: auto` fails for a non-bare repo with that branch checked out.
- **Benchmark base:** `bench-base` branches are frozen; never re-point them after a
  merge. Check with `git merge-base --is-ancestor`.
- **nvm path in pathDirs** breaks on Node updates.
- **Flutter:** only static/unit gated. No integration, device or E2E gates.
- **Failed calls stream the full cap** before dying (~4–6 min each on DeepSeek); failed
  calls are recorded in `calls/*_FAILED.json` with usage, finish reason and a 12k tail
  (implement) / 4k (other roles).
- **Run branches accumulate** in the repo cache (no prune command yet).

---

## 9. Models (measured on the EFH bff-hardening benchmark and Gantry builds)

| Model | Investigate | Derive | Implement | Review |
|---|---|---|---|---|
| Claude Opus 5.5 | Strong, fast | Strong | Strong; ~49k output per WP call without quiet truncation | The only working reviewer for large projects |
| Kimi k3 | Deep, slow | Works | Viable; recurring blind spot: hollow tests, self-referential safety checks. **Reliable fallback for DeepSeek spirals.** | not tested |
| DeepSeek v4.1 flash | **Best dossiers** | Works with two-phase derive (failed 4/4 before) | 7 of 9 WPs + 2 of 3 fix WPs; spirals on WPs with open decisions or heavy verification topics | not possible (call size) |
| Gemini flash | Correct but shallow | — | — | — |

Flash failure modes and cures: circling on an open trade-off → decisions/open questions;
drafting the whole plan in reasoning → two-phase derive; repetition loop → stream
watchdog; verification spiral / open decision inside a WP → rescue, fallback model.
Observed "exemplar effect": once a stronger model wrote the hard foundation WP,
DeepSeek built the following WPs quickly by following the established code.

---

## 10. Reading a run

`~/gantry-home/runs/<yyyy-mm-dd_hhmm>_<ws>_<run>/`: `REPORT.md` (paste into sparring),
`run.log`, `events.jsonl`, `dossier.md`, `derived.plan.json`, `wps/`, `gates/`
(baselines + reports), `calls/` (incl. `*_FAILED.json`), `escalations/`, `answers/`,
`review.md`, `triage/`, `ws/<project>`.

Useful one-liners:

```
cd ~/gantry-home/runs/<runId> && jq -r 'select(.type=="call_finished") | [.step, .data.role, .data.ok, .data.inputTokens, .data.outputTokens, .data.costUsd] | @tsv' events.jsonl
```

```
cd ~/gantry-home/runs/<runId> && jq '{request, rawResponseTail: (.rawResponseTail // "" | .[-2000:])}' calls/<file>_FAILED.json
```

---

## 11. Proven vs. unproven (2026-10-14)

| Proven live | Not yet live |
|---|---|
| investigate (6 models), classifier (0 unnecessary escalations since build 1) | capture step in a real run |
| two-phase derive (Opus, DeepSeek), open questions, fit check | auto-merge, server mode, mail, Codemagic |
| implement plan + derive, completeness check (never fired, no quiet truncation seen), scoped commits, deleteFiles | review on a non-Claude model |
| baseline gates with full-output parsing, blast radius into app/web | sliced review (not built) |
| triage self-heal | fallback chains (manual `reroute_wp` only) |
| review coverage, review_red fix/accept/stop, convergent re-review | |
| call_failure retry/reroute/reroute_wp, rescue (1 success on DeepSeek, 3 needed Kimi) | |
| decision kinds, answers as decisions, profiles, failed-call pricing | |

---

## 12. Lessons (keep)

1. Stream "done" must be captured at listen time (ShellRunner drain bug).
2. fvm parses pubspec.yaml itself: one YAML error kills every fvm command.
3. With `pubspec_overrides.yaml` the lock flips path↔git; commit the git-resolved lock.
4. Checks must reproduce the run's environment (sibling layout, PATH, git config).
5. `pathDirs` are folders; `*Env` values are names.
6. A new test counts only after it was red once (L40); self-written tests can assert the wrong thing.
7. Never `<identifier>` in Dart doc comments; use backticks.
8. An oracle that parses a truncated log is blind exactly when work grows: parse full output, store the tail.
9. A red baseline must be visible before a run (doctor runs every gate level).
10. Measure before claiming: check gate reports before calling a gate blind.
11. Unit tests prove parts, not wiring: every new state mutation needs a production call site and an engine-path test.
12. Review finds what gates cannot (credential leaks, tautological guards, untested wiring) and its verdict must fail on majors.
13. A re-review is a fresh draw: bound it to follow-ups and the fix diff.
14. Open trade-offs in a spec make flash models spiral; resolve them before the call.
15. Code facts in knowledge go stale on merge; knowledge holds lessons, decisions and external facts only.
16. Whole-file writes make file size the cost driver; big files need budgets.
