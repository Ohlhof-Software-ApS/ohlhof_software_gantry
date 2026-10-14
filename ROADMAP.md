# ROADMAP.md — Gantry

Stand: 2026-10-14 · v1.3 (builds 0, 1, 1b, 2a, 2b-1) on core v0.1.5 · building runs on
Lyceum (DeepSeek flash + Kimi fallback), review on Claude. GANTRY.md = how it works.

Legend: ⬜ open · 🔶 in progress · ✅ done · 🅿️ parked

Backlog filter (pragmatism): add a mechanism only if a failure (a) kills or stalls runs,
(b) costs repeated human time, or (c) repeats across models and would escape manual QA.

## Now (small, manual)
- ⬜ Commit the Claude profile in machine.yaml (implement 48k, per GANTRY.md §4.1)
- ⬜ EFH SHAPER.md §3: Gantry replaces Shaper as the implementation tool; point to GANTRY.md
- ⬜ Decide: merge one benchmark branch into EFH `main` or keep EFH frozen (frozen so far)
- ⬜ Optional cleanup of old `gantry/*` branches in local repos and the repo cache

## 2b-2 — Lyceum autopilot and review flight modes (next)
- ⬜ **Fallback chains** per role: `routing.fallback.implement: [lyceum:moonshotai/kimi-k3, ...]`,
  applied per WP on call_failure or failed rescue part; escalate only when exhausted;
  REPORT lists which WPs needed which model
- ⬜ **Rescue v2**: every part green on its own (no "red until remainder"); narrow context
  (owned files + direct imports + approach + dossier summary); split by concern, not by
  file; optional rescue by the next model in the chain as scaffold builder
- ⬜ **Ownership rule in derive**: WPs own the tests/helpers asserting behaviour they change,
  or list them as `mayTouch`; ownership doubts become open questions
- ⬜ Open-question recommendations checked against decisions ("⚠ conflicts with [id]")
- ⬜ call_failure inside a WP recommends `reroute_wp`
- ⬜ **Review flight modes**: Full / Sliced (one mapper per decision: covering WPs, changed
  files, their tests, importers; plus a seam mapper) / Instruments (deterministic checks
  only) / Manual (checklist in REPORT). Mode chosen by measured fit, declared in verdict
  and REPORT §2. Sliced makes non-Claude review possible.
- ⬜ Manual-task dedupe: drop "none"/"None" entries

## 2b-3 — Large intents
- ⬜ Split-as-escalation: oversized intent → "do slice A now, park B and C (integration +
  original-intent check) in `backlog.yaml`"; later slices re-planned from the merged state
- ⬜ Fit escalation offers `split` (apply the proposal) besides proceed/abort

## 2c — Structure by measurement (off by default)
- ⬜ Module budgets in workspace.yaml (`modules:` path, budget 150k tokens, public surface);
  doctor/preflight measure; extraction escalation at the limit
- ⬜ File budgets (warn above ~40k chars; next touching WP may split along sections)
- ⬜ Dogfood: split Gantry into a pub workspace (config, engine, context, steps, cli)
- 🅿️ Edit mode (search/replace) for large files, only if file budgets are not enough

## 2d — Independence from chat quality
- ⬜ Cold critique before flight: context-free model checks intent vs. decisions vs.
  dossier; flags conflicts, gaps, bundled decisions
- ⬜ `gantry draft "<prose>"` → run file with intent, decisions, open questions
- ⬜ Bounded tiered surface map for implement/derive (35 full files per WP today)
- ⬜ Parallel derive details calls (speed, after reliability)

## Core
- ⬜ Reasoning-without-content watchdog (abort spirals before the 65k cap) — only if
  fallback chains leave real time waste
- ⬜ Verify Claude/Gemini truncation shapes against a real cap hit

## Later — own sparring sessions
- ⬜ Codemagic + deployment + infrastructure (separate box for Gantry, backup restore gate)
- ⬜ Campaign mode (queue of dependent runs, auto-merge with GitHub remotes)
- ⬜ Prod flow: client bug report → reproducing test → fix → Frank approves
- 🅿️ Client-facing interface (David) — after CLI + sparring mode is stable

## Done log
- ✅ 2026-10-09..11 v1: core extracted, engine/steps/server/runners, draft API migrated
- ✅ 2026-10-12/13 Phase A on EFH: investigate lazy vs scoped, full run Opus/Kimi/DeepSeek
- ✅ build 0: honest test gates (summary parser, count check, doctor runs unit)
- ✅ build 1 + 1b: never die on one call, binding decisions, traceability, review_red,
  unmeasured classifier, scoped commits, full-output gates, honest REPORT
- ✅ core v0.1.5: OUTPUT_TRUNCATED, stream watchdog, extraBody
- ✅ build 2a: profiles, two-phase derive, output estimate, completeness, fix sizing,
  convergent re-review, decision kinds, §10 filter
- ✅ build 2b-1: rescue, reroute_wp, open questions, exemplar-first, pragmatism rule,
  trigger fix, decision-granularity warning
- ✅ EFH benchmark: DeepSeek + Kimi built the full task, Opus judged: 5/5 covered
