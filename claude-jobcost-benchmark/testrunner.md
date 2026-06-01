# testrunner.pl

Benchmarks the `p-limit` audit prompt across Claude models and (opt-in) calibrates
the plan's session-window budget for a plan-vs-API cost comparison.

The prompt runs read-only (`--allowedTools Read`) and the report is captured from
stdout (`.result`), so there is no Write-permission failure.

## Modes

### Benchmark (default)
Runs the prompt `RUNS` times per model. Run 1 is a cache warm-up and is discarded;
reported figures are the average of runs 2..RUNS.

```bash
perl testrunner.pl                      # all three tiers
RUNS=8 ONLY_TIERS=Haiku,Opus perl testrunner.pl
```

### Saturate (calibration)
Runs ONE model repeatedly until a genuine session rate-limit, then extrapolates the
jobs / cost / token budget of a full session window. Optionally prints plan-vs-API
break-even.

> Warning: this deliberately drains your session allowance down to the limit. Run it
> only when you don't need that account for a while.

## Parameters (environment variables)

| Var | Default | Meaning |
|-----|---------|---------|
| `RUNS` | 5 | Total runs per model (benchmark mode). |
| `ONLY_TIERS` | all | Restrict tiers, e.g. `Haiku` or `Haiku,Opus`. Required (single tier) for saturate. |
| `REPO_DIR` | `<script dir>/p-limit` | Repo to audit; must contain `audit-prompt.txt`. |
| `SATURATE` | 0 | `1` = run saturation/calibration instead of benchmark. |
| `START_PCT` | 0 | % of the session window already used before starting. Lets you calibrate from a partially-used window instead of draining a fresh one. Measured portion is divided by `(100 - START_PCT)/100` to project a full window. Range 0–99. |
| `MAX_RUNS` | 400 | Safety cap on saturation runs. |
| `PLAN_PRICE` | — | Monthly plan price (USD). If set, saturate prints plan-vs-API break-even. |
| `WINDOWS_PER_MONTH` | 1 | Full session windows you expect to use per month (for the monthly comparison). |

## Token metric: `ie_tokens`

Input-equivalent token volume, using public API price ratios:

```
ie_tokens = out*5 + cache_cr*1.25 + cache_rd*0.1 + in*1
```

- **Within-model only.** It compares runs and caching behavior *for one model*
  (e.g. warm vs cold cache).
- **Do NOT compare `ie_tokens` across tiers.** Heavier models consume more plan
  budget per token by an unpublished factor, so cross-tier comparison is invalid.
- For real cross-model plan budget, use **saturate mode**, which measures the actual
  session window directly.

Note: `cost_usd` / `total_cost_usd` is the API list-price equivalent. On a plan you
pay the flat fee and are limited by the token window, not these dollars; the
plan-vs-API output compares what the *same work* would cost pay-as-you-go vs the plan fee.

## Outputs

- **`testrunner-ledger.csv`** — every run, every invocation, appended. Columns:
  `start_iso, end_iso, mode, tier, model, run_index, status, rate_limited,
  duration_ms, cost_usd, input_tokens, cache_cr, cache_rd, output_tokens, ie_tokens`.
  Local-time ISO-8601 timestamps with millisecond precision; both run boundaries are
  recorded so token-limit behavior can later be correlated with time of day.
- **`testrunner-results.json`** — averaged per-tier summary (benchmark mode).

## Example calibration call (Opus)

Measure the remaining window starting from a partially-used session, against a
$200/month plan at 20 windows/month:

```bash
SATURATE=1 ONLY_TIERS=Opus START_PCT=40 PLAN_PRICE=200 WINDOWS_PER_MONTH=20 perl testrunner.pl
```

Set `START_PCT` to the percentage your `/usage` shows already consumed at the moment
you start. Drop `PLAN_PRICE`/`WINDOWS_PER_MONTH` to just calibrate the budget without
the plan comparison.

## Notes

- Rate-limit detection keys off `is_error` / non-zero exit plus limit keywords
  (`rate limit`, `429`, `usage limit`, `quota`, `overloaded`). It never treats a
  successful result body as a limit. If a real limit response uses different wording,
  it's a one-line regex tweak in `do_run`.
- Timestamps are local time. For clean cross-time correlation you may prefer UTC
  (not currently enabled).
