# Claude Code job-cost benchmark

Tooling to measure cost, speed, and token usage of a standardized Claude Code job
across models, and to calibrate plan-vs-API economics.

The standardized job is a read-only dependency audit of the [`p-limit`](https://github.com/sindresorhus/p-limit)
library, driven by `audit-prompt.txt` and captured from stdout (no file writes).

## Contents

| File | Purpose |
|------|---------|
| `testrunner.pl` | Benchmark + saturation/calibration runner (see `testrunner.md`). |
| `testrunner.md` | Full documentation: modes, parameters, token metric, outputs. |
| `audit-prompt.txt` | The standardized, read-only audit prompt fed to Claude Code. |
| `results/` | Dated benchmark results (see [2026-05-31 baseline](results/2026-05-31-baseline.md)). |

## Prerequisites

- [Claude Code CLI](https://claude.com/claude-code) (`claude` on PATH), authenticated.
- Perl 5 with core modules (`JSON::PP`, `Time::HiRes`) — no CPAN deps.
- `git`.

## Check out the sample code

The runner audits a real checkout of `p-limit` pinned to a known tag. From this
directory (`claude-jobcost-benchmark/` within the repo):

```bash
cd claude-jobcost-benchmark        # if not already here
git clone --depth 1 --branch v6.1.0 https://github.com/sindresorhus/p-limit.git
cp audit-prompt.txt p-limit/audit-prompt.txt
```

This produces `./p-limit/` containing the library plus the audit prompt. The
`p-limit/` checkout is upstream code and is intentionally git-ignored here — it is
not part of this repository.

## Run the benchmark

```bash
perl testrunner.pl                      # all tiers, 5 runs each (run 1 discarded)
RUNS=8 ONLY_TIERS=Haiku,Opus perl testrunner.pl
```

To point at a checkout elsewhere:

```bash
REPO_DIR=/path/to/p-limit perl testrunner.pl
```

See `testrunner.md` for saturation/calibration mode, all parameters, the `ie_tokens`
token metric, and the CSV ledger format.
