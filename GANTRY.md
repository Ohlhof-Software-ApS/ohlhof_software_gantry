# GANTRY.md — Gantry: Read gantry_workspaces/docs/AI-FAQ.md and gantry_workspaces/docs/CONTEXT.md first

> **Purpose.** Everything an AI sparring partner (or Frank after a break) needs to
> operate Gantry WITHOUT seeing its code. Read `gantry_workspaces/AI-FAQ.md` and
> `CONTEXT.md` first. CONCEPT.md = design history; this file = current truth; ROADMAP.md
> = next; EXPERIMENT-LOG.md = measurements.
> Status: 2026-10-18 · Gantry **v1.5.1** on ohlhof_software_ai_core **v0.1.6**.
> Section numbers 5, 6, 7, 12 are referenced by runs (`knowledge: sections:`); keep them.

---

## 0. For the AI reading this

You help Frank run Gantry. Output: (a) complete config files with their path, as code
blocks; (b) copyable CLI blocks; (c) concrete escalation answers.

Rules:
1. Only keys and step types documented here. Unknown keys warn, unknown steps error.
2. Never write secrets. Config files hold env variable NAMES only.
3. Every command block for a run starts with `gantry validate` (never piped through `tail`).
4. Plans name files as `<project>/<path>` inside write scopes, never manual files
   (manifests, locks, analysis_options). Packages become manual tasks.
5. Unknown or cross-repo change: investigate-only run first, or derive mode.
6. Never guess paths or APIs. Ask for files, a dossier or a grep.
7. Decisions: one testable rule per deliverable decision, written as an **operational
   rule** ("re-check after every await", not only "never resurrect"). Test requirements go
   inside each behaviour decision. Run-wide guardrails are `kind: constraint`.
8. A decision that changes behaviour names the tests/helpers that assert the old behaviour.
9. Merge is `manual`. Gantry runs on Frank's Mac.
10. Pragmatism: no abstractions, interfaces, config options or test layers "for later".
11. Gantry-on-Gantry runs are built by Claude (`routing.default: claude:…`).
12. Shell hygiene: no model ids in regex substitutions; no possibly-empty globs in zsh
    `&&` chains; never recompile while runs are active.

---

## 1. What Gantry is, and its principles

A run-file driven AI build engine: Dart library + `gantry` CLI + small shelf server.
Bounded loops under a human-authored contract, every loop with budget, stop rule and
written trail. Decisions Gantry may not make are escalated, never decided silently.

1. **Reliability per human hour.** Cost and speed are recorded, not optimised.
2. **Bounded calls.** Every call is planned to need at most ~¼ of the output cap. The cap
   is a fuse. (Input is *not* bounded yet: implement attaches ~30–40 full files, ~100–300k
   tokens; a watch item.)
3. **Decisions before calls.** Calls never resolve open trade-offs; derive raises open
   questions first.
4. **Judged by gates + decision coverage + a constant reviewer**, never by run status.
5. **Measured triggers only.** Structure is proposed when a measurement crosses a threshold.
6. **Model independence.** Any role runs on any provider; profiles adapt budgets.
7. **Instruments over prose.** Tool enforcement overrides a reducer's "passed" text; gates
   override "looks fine".

---

## 2. Repos

| Repo | Role |
|---|---|
| `ohlhof_software_gantry` | Engine. Docs: GANTRY.md, ROADMAP.md, CONCEPT.md, README.md, `schemas/` |
| `ohlhof_software_ai_core` | Shared core: providers (Claude, Gemini, OpenAI, openai-compatible/Lyceum), retry, usage/prices, StageRunner, StreamWatchdog, ScopedPathGuard, ShellRunner. Also used by Frank's production draft API. |
| `gantry_workspaces` | Config root: machine, stacks, workspaces, runs, AI-FAQ, CONTEXT, EXPERIMENT-LOG |

**Core pinning.** Gantry depends on core via git `ref: v0.1.6`. Locally a gitignored
`pubspec_overrides.yaml` points to `../ohlhof_software_ai_core`. The committed
`pubspec.lock` is the git-resolved one; the local flip is hidden with
`git update-index --skip-worktree pubspec.lock`.

Core release routine: edit → bump `version` + CHANGELOG → `git tag vX && git push origin
main vX` → bump Gantry `ref:` → `--no-skip-worktree`, move override aside, `pub get`, test,
commit lock, restore override, `pub get`, `--skip-worktree` → compile → tag Gantry.

---

## 3. Two roots and setup

| Root | Path | Content |
|---|---|---|
| Config root | `/Users/frankohlhof/Development/ai_projects/gantry_workspaces` (versioned) | what humans/AI write |
| Gantry home | `/Users/frankohlhof/gantry-home` (not versioned) | `runs/<runId>/`, `repos/` (Gantry's clones) |

```
cd /Users/frankohlhof/Development/ai_projects/ohlhof_software_gantry && fvm dart pub get && mkdir -p build && fvm dart compile exe bin/gantry.dart -o build/gantry
```

The alias `gantry` = `build/gantry --config-root <config root>` (in `~/.zshrc`). **The
binary is a snapshot: recompile after every merge into Gantry or core.** API keys come from the shell (~/.zshrc). gantry serve loads ohlhof_software_gantry/.env via "set -a && source .env && set +a"; Gantry does not read .env itself.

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
toolchains: {npm: {cmd: npm}, flutter: {cmd: fvm flutter}, dart: {cmd: fvm dart}, node: {cmd: node}, npx: npx}
runners: {local: {kind: local}}
limits: {maxConcurrentRuns: 5, commandTimeout: 20m}
```

- `models.<key>`: `<providerId>:<model>` (exact) or `<providerId>` (default). Keys:
  `maxOutputTokens`, `budgets` (planned output incl. reasoning per role), `watchdog`,
  `extraBody`.
- Lyceum: 1M input, ~65k output incl. reasoning; ignores `max_tokens` above the cap and
  `reasoning_effort`.

### 4.2 Stacks (Frank's overrides replace built-ins)

| stack | gates | writeExtensions |
|---|---|---|
| dart | `static: "{dart} pub get && {dart} analyze --fatal-infos"`, `unit: "{dart} pub get && {dart} test"` | `[.dart, .json]` |
| flutter | `static: "{flutter} pub get && {flutter} analyze"`, `unit: "{flutter} pub get && {flutter} test"` | `[.dart]` |
| vite-react | `static: "{npm} ci && {npx} tsc -p tsconfig.app.json --noEmit"`, `build: "{npm} ci && {npm} run build"`, `unit: "{npm} ci && {npx} vitest run --passWithNoTests"` | built-in |
| node-lab | `static: node --check over src/**/*.mjs`, `unit: node --test` | built-in |

Flutter gates never run `test/live` (needs `LIVE=1`), `integration_test/` or lab E2E.

### 4.3 workspace.yaml

```yaml
gantry: 0
workspace: efh
projects:
  - name: efh_campus_server            # = folder name
    repo: /Users/frankohlhof/Development/ai_projects/efh_campus_server
    stack: dart
    scopes: {write: [bin, lib, test, migrations]}
edges:
  - {from: efh_campus_web, to: efh_campus_server, kind: http_contract, files: [efh_campus_web/src/api/types.ts, efh_campus_core/lib/src/json/campus_json.dart]}
seams:
  - [efh_campus_web/src/lib/chatText.ts, efh_campus_core/lib/src/chat/chat_threads.dart]
manualFiles: [pubspec.yaml, pubspec.lock, package.json, package-lock.json, analysis_options.yaml, Info.plist, Podfile]
```

Workspaces: `efh` (5 projects, live branches; app and lab target `master`), `efh-bench`
(same, pinned to local `bench-base`), `gantry` (Gantry + core). Write scopes double as
read scopes. **Models read the investigate `scope` as the write scope**: list test dirs in
the investigate scope too.

### 4.4 Plan mode vs derive mode

- **Derive mode (default):** omit `plan:`, `implement: {mode: derive}`. Gantry investigates,
  cuts WPs (skeleton), raises open questions, then writes details per WP. Use whenever the
  room doesn't have the code.
- **Plan mode:** the room writes `plan.json` with real paths and evidence. Use only when the
  room has the code (attached files or a pasted dossier).

```json
{
  "gantry": 0, "name": "...", "goal": "...", "valueMoment": "...", "coreRisk": "a1: ...",
  "assumptions": [{"id": "a1", "text": "...", "recommendation": "...", "status": "confirmed", "userNote": ""}],
  "decisions": [],
  "workPackages": [{
    "index": 1, "title": "...", "goal": "...", "deliverable": "...",
    "files": ["<project>/<path>"], "hubFiles": ["<project>/<path>"],
    "covers": ["decisionId"], "details": "...", "manualTasks": [],
    "acceptance": [{"kind": "test", "project": "<project>", "command": "unit", "text": "..."}]
  }]
}
```

`files` are exclusive per WP; `hubFiles` additive. Whole-file writes: a 75k-char file costs
~19k output tokens per touch.

### 4.5 run.yaml

```yaml
gantry: 0
run: <name>
intent: >
  What the run achieves, what it is FOR (one purpose sentence), what stays unaffected.
workspace: efh
decisions:
  - {id: x, text: "One operational rule, incl. the test that fails without it."}
  - {id: y, kind: constraint, text: "Run-wide guardrail."}
knowledge:
  - file: efh_ai_campus_app/GANTRY-RULES.md
routing:
  default: "lyceum:deepseek/deepseek-v4-flash-0731"
  fix: "lyceum:moonshotai/kimi-k3"
  review: "claude:claude-opus-5-5"
  fallback:
    default: ["lyceum:moonshotai/kimi-k3"]
merge: manual
notify: [done, failed, needs_you]
stopRules: {noProgressRounds: 2, sameErrorTwice: stop, envFailure: escalate_once, costFuse: 10x_estimate}
steps:
  - investigate: {question: "...", scope: [<project>/<prefix>], maxRounds: 8}
  - implement: {mode: derive, perWpGates: [static, unit], fixAttempts: 3, rescue: auto}
  - gate: {levels: [static, unit, build]}
  - triage: {escalate: [contract_change, security_rule, shared_vs_split]}
  - review: {}
  - report: {}
```

**Routing roles:** `default`, `investigate`, `derive` (skeleton + details), `implement`,
`fix` (review and triage fix WPs), `triage`, `review`. `derive` and `fix` inherit the
implement route, overrides and chain when they have no own entry.

**Fallback semantics:** `routing.fallback.<role>` lists fallback routes only. A role
inherits `fallback.default` only if it also inherits its primary route from
`routing.default`. A role with its own primary route and no own list has **no chain**
(the Opus judge is never silently swapped). Entries equal to the primary are skipped. Inside
a WP the switch is sticky for the remaining attempts; outside WPs it applies per call.

**Production config v1 (EFH):** the routing block above. Config B: `default:
lyceum:qwen/qwen3.8-2.4t-a95b`, same fallback/fix/review.

`rescue`: `auto` (diagnosis on output-exhausted calls; default) · `off` · `ask` (deprecated
= auto).

---

## 5. Steps

| step | what it does |
|---|---|
| `investigate` | Read-only tool loop (list/read/grep/surface/refs) → `dossier.md/json`. Unmeasured items carry `dependsOnAnswer`/`coveredBy`; only dependent and uncovered ones escalate. Always set `scope`. Investigate-only runs (with `report`) are cheap audits (~$0.03–0.50). |
| `implement` | Derive: skeleton (WPs, files, covers, acceptance, open questions with `conflictsWith`, ownership rule for tests/helpers) → open questions escalate once → details per WP. Fit check against the implement budget. Per WP: budgeted context, whole files through the write guard, per-WP gates, fix attempts, completeness check, scoped commit. **On a failed call** (OUTPUT_TRUNCATED / OUTPUT_DEGENERATE / retries exhausted): diagnosis on the failed route (truncated/degenerate only; ~2 s), then the next chain route takes over the WP with a ≤2000-char "Previous attempt (<route>) got stuck on:" handover. Exhausted chain → `call_failure` "likely a scoping problem". |
| `gate` | Baseline-aware gates on touched projects + dependents; full-output parsing; import-vs-manifest, seam check. |
| `triage` | Only when red. Root causes with path:line; mechanical → fix WP (110+); semantic → escalation. Heals stale-API and lint failures reliably. |
| `review` | Mapper per touched project, reducer with seam check and a coverage table per deliverable decision. NOT PASSED on red gates, majors, or partial/uncovered decisions (tool-enforced). Red → `review_red`: fix / accept / stop. **Fix round:** fix WPs (201+) get the implement `fixAttempts`, run on the `fix` role, and carry a "change only what the follow-up names, everything else byte-identical" instruction. **Fix-round guard:** after the fix round, red final gates → triage (index 300+, `review_triage/`) → still red → reset touched projects to the pre-fix commit, re-gate, re-review that state; never re-review on red gates. Convergent re-review: only follow-ups + fix diff count. |
| `report` | REPORT.md: outcome, decisions, steps, files (committed `base..HEAD` diffstat), gates, findings, assumptions, escalations, manual tasks, **Models per WP** (every attempt: route, outcome, cause, input tokens), cost incl. failed calls, lessons. |

Run statuses: succeeded, failed, cancelled, interrupted, waiting_human, needs_changes.

---

## 6. CLI

```
gantry validate <run.yaml>
gantry doctor [--workspace <ws>] [--gates]
gantry run <run.yaml>                            # foreground; Ctrl-C cancels
gantry status [runId]
gantry logs <runId> [--follow]
gantry answer <escalationId> --option <id> [--text "..."]
gantry cancel <runId>
gantry resume <runId>                            # not across binary versions
gantry review <runId> --route <route> [--before-fix]
gantry submit <run.yaml> --server <url>
```

`gantry review` re-runs mapper + reducer of a finished run on another route, from the
frozen `run.yaml` in the run folder, in temporary worktrees. Writes
`review-<provider_model>[-before-fix].md/.json` and a scratch folder. The run stays
untouched. ~$2 per pass. Run passes against the same repos **sequentially**.
`--before-fix` reviews the state before the first WP 2xx commit. Known contamination
(B2.1): it uses the post-fix final gates and includes answer decisions recorded after the
first review, so ignore gate-derived blockers in those passes.

Never put `<` before an escalation id in zsh.

---

## 7. Escalation playbook

| class | options | how to answer |
|---|---|---|
| `unmeasured_external_behaviour` | capture / proceed / abort | EFH campus/KILEA/push contracts were measured pre-Gantry: `proceed` with "verified-by-history" text. Investigate-only audits always `proceed` (known classifier gap). |
| `shared_vs_split` (open questions) | proceed / abort | Check every recommendation against decisions, the answer sheet (GANTRY-RULES.md), unwritten values (constant judge, app untouched) and the run's purpose. Answer `proceed` with precise rules in `--text` (they become constraint `a<n>`). Repeated questions get the same answer. |
| `other` (coverage) | proceed / abort | Uncovered constraint-like decision → proceed; real uncovered deliverable → abort. |
| `other` (output fit) | proceed / abort | Opus → proceed; flash → abort and split. |
| `call_failure` | retry / reroute / reroute_wp / abort | With a chain this only appears when the chain is exhausted: a scoping problem. Paste it to the room, don't answer blind. Without a chain: `reroute_wp`. |
| `review_red` (1st) | fix / accept / stop | `fix`, with guidance: tests reach the guarded line through the real path and name it in a comment; production changes only where a follow-up requires or a test needs a seam; fakes do no production setup; files shared by fix WPs keep each other's changes. |
| `review_red` (2nd) | accept / stop | **Accept rule v2:** accept unless a reachable production defect breaks the intent or gates are red. Log coverage separately. |
| `env_failure` | retry / abort | Read the tail, fix the environment, retry. With parallel runs, suspect load first. |
| `cost_fuse` | continue / abort | `continue` unless a loop is visible. |

---

## 8. Behaviour and traps

- **Only committed state exists.** Gantry clones into `~/gantry-home/repos/`, works in
  `runs/<id>/ws/<project>` on `gantry/<runId>`. Commit before a run.
- **Self-hosting trap.** A Gantry-on-Gantry run is executed and judged by the OLD binary.
- **Review mapper reads the touched project in full** (Gantry ≈ 600k tokens): Opus misses
  existing tests there; treat "no test cited" rows as "verify by grep".
- **Parallel runs:** up to 5 work (`maxConcurrentRuns`). Stagger starts ~2 min; never
  recompile while any run or review is active.
- **Gitignored files are absent in worktrees** (`.env`, `accounts.json`).
- **`.DS_Store`** is tracked in some EFH repos; browsing `ws/` in Finder modifies it
  (harmless since REPORT uses committed diffs).
- **German knowledge files cause language drift** in summaries and manual tasks; keep
  run knowledge English.
- **Stale SDK knowledge** (e.g. `HttpOverrides.runZoned` signature) recurs across models;
  gates + triage heal it.
- **Failed calls stream the full cap** (~5–8 min each on Lyceum).
- **Run branches accumulate** in local repos (`merge: manual` pushes them); delete with
  `git branch --list 'gantry/*' | xargs git branch -D`.
- Fix WPs see only the files their follow-up lists; requirements added to a fix answer
  outside those files are silently dropped. Put them into the next run as decisions.
- Investigate previews every file in its scope; keep undecided or personal files outside.
- Vitest output is unparsed: red-first can't evaluate web tests and real test failures
  are classified as env_failure.
- A run can end with status "failed" although the review was accepted and final gates
  are green (stale red WP outcomes).
- Decision ids: lowercase start, at most 16 characters.
- Blast radius = pubspec path deps + workspace edges, transitive.
- An unparsed vitest failure is classified env_failure, which skips the per-WP fix
  attempts; one red WP then fails the whole run (room-web-3, 10-22).

---

## 9. Models (measured; EFH benchmark + Gantry builds)

Practical caps (Frank's experience): DeepSeek ~128k in / ~16k out comfortable; Kimi ~300k
in / ~32k out; Claude degrades quietly near its limits (worst case: reports "done").

| Model | Role today | Evidence |
|---|---|---|
| **Claude Opus 5.5** | **Judge**; builds Gantry | Only reviewer with full trust; finds vacuous guards reliably; reviewer noise ±1 decision |
| **DeepSeek V4 Flash 0731** | **Default builder** | Wave 2: 3/5 → 5/5 final at ~$3 builder cost; occasional spirals on riddle WPs, caught by Kimi; strong investigate |
| **Kimi K3** | **Senior: fallback + fix**, shadow judge | Finished every takeover; senior fix WPs 3/4 first try; expensive output ($15/M); as judge strict on test reach, misses vacuous guards, caught every behaviour breaker shown (n=4) |
| **Qwen 3.8 2.4T** | Config B builder | Wave 2: 3/5 → 5/5, 0 failed calls, 61 min (n=1) |
| GLM-5.3 | Planner only when paired | First review 4/5 then 1/5 (high variance); spirals in fix |
| DeepSeek V4 Pro 0813 | — | Fast planner, verification spirals in implement, 1/5 first review |
| Kimi K2.7 Code | — | Fast, cheap, under-verifies; fix round broke the auth contract |
| DeepSeek V4.1 Flash | Investigate candidate only | "General" model; spirals on riddle WPs |
| MiniMax M3 | dropped | Schema noncompliant; certified a vacuous guard |

Failure modes: DeepSeek over-verifies (`verification_spiral`); cheap builders under-verify
and satisfy wrong oracles (fakes); GLM "reasoning without content". Producer/consumer WP
splits invite hollow tests on any model.

---

## 10. Reading a run

`~/gantry-home/runs/<yyyy-mm-dd_hhmm>_<ws>_<run>/`: `REPORT.md`, `run.log`,
`events.jsonl`, `dossier.md`, `derived.plan.json`, `wps/`, `gates/`, `calls/` (incl.
`*_FAILED.json`), `escalations/`, `answers/`, `review.md`, `review-*.md`, `triage/`, `ws/`.

Dashboard across runs (`<pattern>` = part of the run name):
```
cd ~/gantry-home/runs && for r in $(ls | grep <pattern>); do n=$(jq '.workPackages|length' $r/derived.plan.json 2>/dev/null || echo "?"); cur=$(grep -oE "wp=[0-9]+" $r/run.log | tail -1 | cut -d= -f2); f=$(ls $r/calls 2>/dev/null | grep -c FAILED); fb=$(grep -c "fallback=true" $r/run.log); echo "== ${r#*_}  wp=${cur:--}/$n  failed=$f  fallback=$fb  | $(tail -1 $r/run.log | cut -c10-90)"; done
```

Failed calls:
```
cd ~/gantry-home/runs/<runId> && for f in calls/*FAILED.json; do jq -r '[.stage, (.tags.wp//"-"), .model, .error.detailsCode, .usage.inputTokens, .usage.outputTokens] | @tsv' "$f"; done
```

WP cut:
```
cd ~/gantry-home/runs/<runId> && jq -r '.workPackages[] | "\(.index) \(.title)\n   files: \(.files | join(", "))\n   covers: \(.covers | join(", "))"' derived.plan.json
```

---

## 11. Proven vs. unproven (2026-10-22)

| Proven live | Not yet live |
|---|---|
| investigate (8 models), investigate-only audits | capture step in a real run |
| two-phase derive, open questions + `conflictsWith`, ownership rule | auto-merge, server mode, mail, Codemagic |
| fallback chains (sticky per WP, per call outside), diagnosis + handover | |
| routable `derive`/`fix`, senior fix on Kimi | sliced review, panel review |
| fix rounds with full attempts; convergent re-review | non-Claude sole judge |
| review-only (`gantry review`), run untouched | |
| baseline gates, triage self-heal, scoped commits, committed diffstat | |
| real EFH feature runs (phase 2 starts) | |
| **fix-round revert path** (guard never triggered; all fix rounds green) | |
| gantry serve + rooms | |

---

## 12. Lessons (keep)

1. Stream "done" must be captured at listen time.
2. fvm parses pubspec.yaml itself: one YAML error kills every fvm command.
3. With `pubspec_overrides.yaml` the lock flips path↔git; commit the git-resolved lock.
4. Checks must reproduce the run's environment.
5. `pathDirs` are folders; `*Env` values are names.
6. A new test counts only after it was red once.
7. Never `<identifier>` in Dart doc comments; use backticks.
8. An oracle that parses a truncated log is blind; parse full output.
9. A red baseline must be visible before a run (`doctor --gates`).
10. Measure before claiming.
11. Unit tests prove parts, not wiring: every new state mutation needs a production call site and a path test.
12. Review finds what gates can't, and its verdict must fail on majors.
13. A re-review is a fresh draw: bound it to follow-ups and the fix diff.
14. Open trade-offs in a spec make flash models spiral; resolve them before the call.
15. Knowledge holds lessons, decisions and external facts, never code facts.
16. Whole-file writes make file size the cost driver.
17. A fallback model beats same-model rescue; the diagnosis is the useful part (cheap, precise).
18. A fix round must never leave a run worse: triage, then revert, never re-review red.
19. Decisions must state the operational rule, not only the property; otherwise every model fills the gap the same wrong way.
20. Test fakes must not perform setup production owns; production must not branch for fakes.
21. A guard test must reach the guarded line through the real call path and name it.
22. Judges differ: *missing* a finding is tolerable in a panel; *certifying a broken check* disqualifies.
23. Review evidence (gates) must come from the reviewed state.
24. Models read the dossier scope as the write scope.
25. Recommendations can be locally clean yet defeat the run's purpose: state the purpose in the intent and check answers against unwritten values.
26. Single-run variance is large (first review ±3 decisions per model; reviewer ±1): rank models with n≥2.
27. Never pipe `validate` through `tail`; never regex model ids; no empty globs in zsh `&&` chains.

## Review units and size limits (since 10-25)
- workspace.yaml projects may declare `units: [{name, paths}]` (repo-relative globs).
  Files in no declared unit belong to the implicit unit `rest`; overlaps are errors.
- Review maps each touched unit with every file in full; other units and projects appear
  as surface. A unit over reviewBudgetTokens (default 700000) escalates; nothing is shrunk.
- Token estimates use 2.2 chars/token (calibrated 10-23: 1,030,187 estimated vs 1,024,444
  counted). Real mapper input is ~13-17% below the estimate (surface compresses better).
- Preflight refuses any call estimated over the route's input limit (default 1,000,000).
- `gantry doctor --workspace <ws> --units` shows per-unit sizes (a floor: without surface,
  diff and prompt).
- `changedFiles` diffs the working tree against base and adds untracked files, so an
  uncommitted pubspec.lock counts as touched. Gantry declares a `manifests` unit for it.
- `gantry resume <runId>` re-reads workspace.yaml.
