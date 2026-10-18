# ROADMAP.md — Gantry

Stand: 2026-10-18 · **v1.5.1** on core v0.1.6 · Phase 1 closed (building on Lyceum
reliable) · **Phase 2: Gantry as production tool inside the EFH experiment.**

Legend: ⬜ open · 🔶 in progress · ✅ done · 🅿️ parked

Backlog filter: a mechanism is built only if a real run shows a failure that (a) kills or
stalls runs, (b) costs repeated human time, or (c) repeats across models and escapes QA.

## Phase 2 — now (EFH production)
- 🔶 Real EFH runs with production config v1 (0731 build, Kimi fix/fallback, Opus judge)
- 🔶 Kimi shadow review after real runs (independence dataset)
- 🔶 Config B (Qwen 3.8 2.4T) every 3rd–4th run
- ⬜ First design question expected: **how lab E2E / live contract becomes a behaviour
  oracle** for app/web runs (today never in a gate)
- ⬜ Re-run the four test audits after ~10 runs (does structure grow by itself?)
- ⬜ Friday 10-23 evidence pack (EXPERIMENT-LOG phase-2 table + one-page summary)

## On demand (build when a real run hits it)
Review
- ⬜ B2.1: `--before-fix` uses pre-review gate reports and excludes post-review answer
  decisions; decision-id normalizer (strip `[]`) before tool enforcement; reducer heading
  derived from the tool verdict
- ⬜ Panel review (Opus + Kimi mappers, one reducer) — data case exists (overlapping,
  complementary finding sets)
- ⬜ Sliced review by decision (cross-project by construction); needed when a project
  exceeds ~300k or Lyceum becomes sole judge
- ⬜ Instruments flight mode: guard mutation (vacuous guards), route coverage for changed
  routes, secret scanning, edge contract checks
Implement / derive
- ⬜ Watchdog: short-token repetition ("Hmm. Hmm.", H1) and reasoning-without-content (GLM)
- ⬜ Derive rules: tests live in the implementing WP; no "code check instead of test";
  fakes do no production setup; state write scopes explicitly
- ⬜ Riddle routing: granularity-flagged decisions go to the senior up front
- ⬜ Bounded tiered context for implement/triage (input ~100–300k per WP today)
- ⬜ Reasoning factor per model in the fit check (GLM used 60k vs 13.6k estimate)
- ⬜ Chain also on red-exhausted WPs (triage heals today)
- ⬜ Unmeasured classifier: no escalation in runs without an implement step
Structure / scale
- ⬜ Module budgets (150k), file budgets (~40k chars), doctor size report
- ⬜ Split-as-escalation for oversized intents (backlog of slices)
- 🅿️ Edit mode for large files (only if file budgets aren't enough)
Chat independence
- ⬜ Cold critique (memory-free voice) on demand · `gantry draft "<prose>"`
- ⬜ Parallel derive details calls
Benchmark
- ⬜ Benchmark v2: answer sheet + operational rules as decisions (new baseline)

## Later — own sparring sessions
- ⬜ **Commando room layer ("Jarvis")**, single user (Frank), all-level access, team of
  voices (default agreement; critic/creative voices on call). Own layer or project with a
  CLI on core, evolves iteratively.
  - J0 replay benchmark: auto-answer on recorded escalations, agreement measured
  - J1 `--auto-answer`: the room answers, notes it, escalates genuinely new questions
  - J2 conversation editing/cleanup (delete items, regex-dedupe commands/escalations)
  - J3 layered memory (working/episodic/semantic/archive), recall loop like investigate,
    write-back + consolidation; hypotheses stored with status and evidence; SQLite FTS
    first, embeddings only on measured need
- ⬜ Server deployment + UI ("base building" view: per-run status, shared escalation
  queue, answer-sheet reuse); mail notify
- ⬜ Codemagic + deployment · campaign mode · prod flow (bug report → test → fix)
- 🅿️ Client-facing interface

## Done log
- ✅ 10-09..11 v1: core extracted, engine/steps/server/runners
- ✅ 10-12/13 Phase A on EFH; A3 merged
- ✅ builds 0, 1, 1b, 2a, 2b-1 (honest gates, binding decisions, review_red, profiles,
  two-phase derive, rescue v1, reroute_wp, open questions)
- ✅ core v0.1.5 (truncation codes, stream watchdog, extraBody)
- ✅ 10-15 **v1.4 B1**: fallback chains, diagnosis + handover, split removal
  (`rescue-split-v1`), ownership rule, `conflictsWith`, Models-per-WP report, dedupe
- ✅ 10-15 chain benchmark: 0 reroutes, 2 answers
- ✅ 10-16 wave 1 (5 models) + paired reviews
- ✅ 10-16 **v1.5 B2-lite**: fix-round guard, fixattempts, review-only command,
  routable derive/fix, fixscope, committed diffstat
- ✅ 10-16 wave 2: 3/4 Lyceum builds at 5/5 final
- ✅ 10-18 **core v0.1.6** (Lyceum prices) → **v1.5.1**; EFH test audits (4 projects)
