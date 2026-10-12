# ROADMAP.md — Gantry

Stand: 2026-10-11 · v1 built (WP1-15) · core v0.1.2 in production via draft API ·
Gantry used locally on the Mac only. GANTRY.md = how it works; this file = what's next.

Legend: ⬜ open · 🔶 in progress · ✅ done · 🅿️ parked · 🔬 experiment

## Now — close v1 (small)
- ⬜ Fix `run:` in `delete-move-investigate-gemini.run.yaml` (still says kimi)
- ⬜ Core CHANGELOG: add 0.1.1 (ShellRunner drain fix) and 0.1.2
- ⬜ Delete `w0b-core` branch in the API; delete local `.core_read_token`
- ⬜ Push `gantry_workspaces` to the org (private) if not done
- ⬜ Compile `build/gantry` + shell alias (GANTRY.md §3)
- ⬜ `benchmarks/efh-delete-move/expected.md` in gantry_workspaces: union checklist,
  cost table, "disputed" section (app dedup across folders, draft handover, trash in app folder set)
- 🔬 optional: mail test (hello run with `notify: [done, failed]`)

## Next — core risk a1, second half: implement on EFH
1. ⬜ EFH sparring: Lab task `capture-mail-actions` (self-sent test message only, pinned
   recipient, counts before/after, detail URL after move, outgoing message, bogus id,
   grep `nachrichten.js` first, CSRF/hidden fields)
2. ⬜ Run it by hand; commit sanitized fixtures to `efh_campus_core/test/fixtures/` and
   measured facts to SHAPER.md §6
3. ⬜ Decisions (proposed): delete = move to trash only; reading pane only; eviction inside
   the gateway (memory + disk); no delete in chat; ChatThreadPage must survive an emptied thread
4. ⬜ Investigate-only rerun (Claude) on the committed state → `plan.json` in sparring
5. ⬜ Gantry run: investigate → implement (plan) → gate (blast radius into app) → triage →
   review → report, `merge: manual`
6. ⬜ Review the branch, device-test, REPORT.md into sparring; promote lessons

Small fixes worth doing before step 5 (one Mega Shaper or Gantry run):
- ⬜ `run`/`resume` refuse to start when a routed provider has no key
- ⬜ Heartbeat line during long AI calls (`onDelta`)
- ⬜ Doc-comment rule (`<x>` → backticks) into `kGantryPreamble`
- ⬜ `captures/` readable by investigate (pseudo-project, read-only)
- ⬜ REPORT: show red-first results; count unique files written

## v1.1 — investigate quality (data-backed)
- ⬜ Scratchpad / compact dossier memory that survives history collapse
- ⬜ Dossier honesty check (high relevance ⇒ actually read; no directory entries)
- ⬜ `outOfScopeNeeded` output field (scope suggestions)
- ⬜ Critic pass ("what breaks after this that you haven't checked?")
- ⬜ Verifier/contradiction pass for assumed and conflicting facts
- 🔬 3× DeepSeek flash on the benchmark (variance; does the union beat Claude?)
- 🅿️ `mode: deepen` (lens passes, saturation) and `mode: ensemble`

## v1.1 — operations
- ⬜ doctor: pathDirs entry is a file → FAIL; duplicate origin URLs → WARN;
  path dep folder ≠ project name → WARN
- ⬜ Cost estimate from actual snapshot size
- ⬜ Credentials pattern for Lab captures (absolute accounts path, documented in GANTRY.md)

## Later — blocks needing their own sparring session
- ⬜ **Codemagic + deployment + infrastructure** (trigger: Gantry should run remotely or the
  public PoC gets concrete):
  - verify Codemagic API fields against current docs; `gantry-gate` workflow in the app repo
  - multi-repo path-dep question for Codemagic (it clones one repo)
  - Gantry Dockerfile: secret on both `pub get` steps; git-capable runtime
  - hypothesis: Gantry server on its own box (it runs AI-written code), not on the prod API box
  - backup restore gate (see OPEN-THOUGHTS)
- ⬜ **Campaign mode** (queue of dependent runs): needs GitHub remotes for auto-merge,
  run dependencies, "stop chain on red" rule
- 🅿️ Client-facing interface (David) — only after Gantry works well for Frank

## Done log
- ✅ 2026-10-09..11 WP1-15: core extracted, Gantry engine/steps/server/runners built,
  draft API migrated (golden payload tests), deployed to production
- ✅ Investigate benchmark on EFH with 6 models (GANTRY.md §10)
- ✅ doctor `--gates` sibling layout; ShellRunner drain fix (core v0.1.1+)
