# Gantry hello example (the value moment)

This config root (`examples/hello`) drives one small run end to end on the Mac:
Gantry clones a tiny Dart package from a local bare repo, implements the plan's
work package in an isolated worktree on branch `gantry/<runId>`, gates it
(static + unit, baseline vs. now) and writes `REPORT.md`.

```
examples/hello/
  machine/machine.yaml                     what this Mac has (providers, toolchains, runners)
  stacks/dart.stack.yaml                   dart stack override: pub get before analyze/test
  workspaces/hello/workspace.yaml          one project: hello_pkg
  workspaces/hello/plans/hello.plan.json   one work package: "Greeting function"
  workspaces/hello/runs/hello.run.yaml     the run contract
```

## 1. Create the test package and its bare repo (once)

```bash
cd /tmp
rm -rf hello_pkg /tmp/gantry-hello.git
dart create -t package hello_pkg
cd hello_pkg
# optional: pin the SDK for fvm (otherwise fvm uses its global version)
# fvm use stable
git init -b main
git add -A
git commit -m "hello_pkg skeleton"
git clone --bare . /tmp/gantry-hello.git
```

The workspace has **no `branch:` key**: Gantry resolves the target branch from
the remote HEAD of the bare repo (`git symbolic-ref refs/remotes/origin/HEAD`,
here `main`). It never assumes `master` or `main`.

## 2. Keys and toolchain

```bash
export CLAUDE_API_KEY=...      # required (routing uses claude)
export GEMINI_API_KEY=...      # optional, only needed if you route a role to gemini
```

`fvm dart --version` must work in a plain shell (fvm on `/opt/homebrew/bin`,
see `pathDirs` in machine.yaml). Gantry never inherits your PATH.

Check everything first:

```bash
fvm dart run bin/gantry.dart --config-root examples/hello doctor
fvm dart run bin/gantry.dart --config-root examples/hello validate examples/hello/workspaces/hello/runs/hello.run.yaml
```

## 3. Run it (from the ohlhof_software_gantry folder)

```bash
fvm dart run bin/gantry.dart --config-root examples/hello run examples/hello/workspaces/hello/runs/hello.run.yaml
```

What you get under `/tmp/gantry-home/runs/<runId>/`:

- `ws/hello_pkg` - the worktree on `gantry/<runId>` with one commit `gantry(<runId>): WP 1 Greeting function`
- `gates/` - static/unit baselines and results (baseline vs. now)
- `wps/`, `calls/`, `events.jsonl`, `run.log` - the trail
- `REPORT.md` - files changed, gates, manual tasks, cost; paste it into the next sparring conversation

The run uses `merge: manual`: after the run Gantry pushes `gantry/<runId>` to
`/tmp/gantry-hello.git` so you can review and merge by hand.
