#!/usr/bin/env perl
use strict;
use warnings;
use JSON::PP;
use Time::HiRes qw(time);
use File::Basename qw(dirname);
use Cwd qw(abs_path);
use POSIX qw(strftime);

$| = 1;   # autoflush so forked claude subprocesses don't duplicate the buffer

# ---------------------------------------------------------------------------
# testrunner.pl — benchmark the p-limit audit prompt across Claude models,
# and (opt-in) calibrate the plan's session-window budget for a plan-vs-API
# cost comparison.
#
# Two modes:
#
#   BENCHMARK (default): run the prompt RUNS times per model. Run 1 is a cache
#   warm-up and discarded; reported figures are the average of runs 2..RUNS.
#
#   SATURATE (SATURATE=1): run the prompt on ONE model repeatedly until the
#   session rate limit is hit, then extrapolate the full session-window budget.
#   Use START_PCT to declare how much of the window was already consumed before
#   starting, so you do NOT have to drain a fresh window from 0% every time.
#
# Both modes append every run to a CSV ledger (testrunner-ledger.csv) so the
# real, measured API-equivalent cost accumulates across invocations.
#
# The prompt is read-only (--allowedTools Read) and the report is captured from
# stdout (.result), so there is no Write-permission failure.
#
# Env parameters:
#   RUNS        total runs per model in benchmark mode      (default 5)
#   ONLY_TIERS  restrict tiers, e.g. "Haiku" or "Haiku,Opus"
#   REPO_DIR    repo to audit (default: <script dir>/p-limit)
#   SATURATE    1 = run saturation/calibration mode instead of benchmark
#   START_PCT   % of session limit already used before saturation begins (0-99, default 0)
#   MAX_RUNS    safety cap on saturation runs                (default 400)
#   PLAN_PRICE  monthly plan price USD; if set, prints plan-vs-API break-even
#   WINDOWS_PER_MONTH  full session windows you'd use/month  (default 1)
#
# Token weighting (within-model only — see note in output):
#   ie_tokens = out*5 + cache_cr*1.25 + cache_rd*0.1 + in*1
# ---------------------------------------------------------------------------

my $RUNS       = $ENV{RUNS}      // 5;
my $WARMUP     = 1;
my $SATURATE   = $ENV{SATURATE}  // 0;
my $START_PCT  = $ENV{START_PCT} // 0;
my $MAX_RUNS   = $ENV{MAX_RUNS}  // 400;
my $PLAN_PRICE = $ENV{PLAN_PRICE};
my $WPM        = $ENV{WINDOWS_PER_MONTH} // 1;

die "START_PCT must be 0..99 (got $START_PCT)\n" unless $START_PCT >= 0 && $START_PCT < 100;

my $SCRIPT_DIR  = dirname(abs_path(__FILE__));
my $REPO_DIR    = $ENV{REPO_DIR} // "$SCRIPT_DIR/p-limit";
my $PROMPT_FILE = "$REPO_DIR/audit-prompt.txt";
my $LEDGER      = "$SCRIPT_DIR/testrunner-ledger.csv";

# Token weights (within-model API price ratios; NOT cross-model plan weights).
my %W = (input => 1.0, cache_cr => 1.25, cache_rd => 0.1, output => 5.0);

my @MODELS = (
    { tier => 'Haiku',  id => 'claude-haiku-4-5-20251001' },
    { tier => 'Sonnet', id => 'claude-sonnet-4-6'         },
    { tier => 'Opus',   id => 'claude-opus-4-8'           },
);
if (my $only = $ENV{ONLY_TIERS}) {
    my %want = map { lc($_) => 1 } split /\s*,\s*/, $only;
    @MODELS = grep { $want{ lc($_->{tier}) } } @MODELS;
    die "ONLY_TIERS matched no models: $only\n" unless @MODELS;
}

die "Repo dir not found: $REPO_DIR\n"       unless -d $REPO_DIR;
die "Prompt file not found: $PROMPT_FILE\n"  unless -f $PROMPT_FILE;

my $prompt = do { local (@ARGV, $/) = $PROMPT_FILE; <> };
chdir $REPO_DIR or die "chdir $REPO_DIR: $!\n";

ensure_ledger_header();

if ($SATURATE) { run_saturate(); }
else           { run_benchmark(); }

# ===========================================================================
# BENCHMARK MODE
# ===========================================================================

sub run_benchmark {
    my %summary;
    for my $m (@MODELS) {
        my ($tier, $id) = ($m->{tier}, $m->{id});
        printf STDERR "\n=== %s (%s) — %d runs ===\n", $tier, $id, $RUNS;

        my @runs;
        for my $i (1 .. $RUNS) {
            my $run = do_run($id);
            log_run('benchmark', $tier, $id, $i, $run);
            push @runs, $run;
            print_run_line($i, $run);
        }

        my @measured = grep { $_->{status} eq 'ok' } @runs[$WARMUP .. $#runs];
        if (!@measured) {
            printf STDERR "  !! no usable measured runs for %s\n", $tier;
            $summary{$tier} = { id => $id, n => 0 };
            next;
        }

        my %avg = (id => $id, n => scalar @measured);
        for my $k (metric_keys(), 'wall_ms', 'reslen', 'ie_tokens') {
            my $s = 0; $s += $_->{$k} for @measured;
            $avg{$k} = $s / @measured;
        }
        $avg{warm_cost} = $runs[0]{total_cost_usd};
        $summary{$tier} = \%avg;
    }
    print_benchmark_table(\%summary);
    write_json_summary(\%summary);
}

# ===========================================================================
# SATURATE MODE — drain the (remaining) session window, extrapolate the budget
# ===========================================================================

sub run_saturate {
    die "SATURATE mode needs exactly one tier; use ONLY_TIERS=<tier>\n" if @MODELS != 1;
    my ($tier, $id) = ($MODELS[0]{tier}, $MODELS[0]{id});
    my $remaining_frac = (100 - $START_PCT) / 100;

    printf STDERR "\n=== SATURATE %s (%s) ===\n", $tier, $id;
    printf STDERR "Session start: %s\n", iso_now();
    printf STDERR "Starting at %.1f%% of session window already used; draining the remaining %.1f%%.\n",
        $START_PCT, 100 - $START_PCT;
    printf STDERR "Safety cap: %d runs.\n", $MAX_RUNS;

    my ($n, $tot_cost, $tot_ie, $tot_out) = (0, 0, 0, 0);
    my $hit_limit = 0;

    for my $i (1 .. $MAX_RUNS) {
        my $run = do_run($id);
        log_run('saturate', $tier, $id, $i, $run);

        if ($run->{rate_limited}) {
            $hit_limit = 1;
            printf STDERR "  run %d: RATE-LIMITED — session window exhausted. (%s)\n",
                $i, $run->{limit_msg} // 'limit signal';
            last;
        }
        if ($run->{status} ne 'ok') {
            printf STDERR "  run %d: BAD (non-limit error) — skipping from totals: %s\n",
                $i, ($run->{err} // 'unknown');
            next;
        }

        $n++;
        $tot_cost += $run->{total_cost_usd};
        $tot_ie   += $run->{ie_tokens};
        $tot_out  += $run->{output_tokens};
        printf STDERR "  run %d: ok  \$%.4f  ie=%.0f  (cum: n=%d \$%.4f ie=%.0f)\n",
            $i, $run->{total_cost_usd}, $run->{ie_tokens}, $n, $tot_cost, $tot_ie;
    }

    # Extrapolate a FULL window from the portion we actually drained.
    my $full_jobs = $remaining_frac > 0 ? $n      / $remaining_frac : $n;
    my $full_cost = $remaining_frac > 0 ? $tot_cost / $remaining_frac : $tot_cost;
    my $full_ie   = $remaining_frac > 0 ? $tot_ie  / $remaining_frac : $tot_ie;

    print_saturate_report({
        tier => $tier, id => $id, start_pct => $START_PCT,
        hit_limit => $hit_limit, n => $n,
        tot_cost => $tot_cost, tot_ie => $tot_ie,
        full_jobs => $full_jobs, full_cost => $full_cost, full_ie => $full_ie,
    });
}

sub print_saturate_report {
    my ($d) = @_;
    print "\n", "=" x 78, "\n";
    print "SESSION-WINDOW CALIBRATION — $d->{tier} ($d->{id})\n";
    print "=" x 78, "\n";
    if (!$d->{hit_limit}) {
        printf "WARNING: rate limit NOT reached within the run cap. Numbers below are a\n";
        printf "         LOWER BOUND only — re-run with a higher START_PCT or MAX_RUNS.\n\n";
    }
    printf "Started at %.0f%% used; measured the remaining %.0f%% of the window.\n",
        $d->{start_pct}, 100 - $d->{start_pct};
    printf "  jobs completed in measured portion : %d\n",     $d->{n};
    printf "  API-\$ consumed (measured portion)  : \$%.4f\n", $d->{tot_cost};
    printf "  ie_tokens consumed (measured)      : %.0f\n",   $d->{tot_ie};
    print  "-" x 78, "\n";
    printf "Extrapolated to a FULL session window (/ %.2f):\n", (100 - $d->{start_pct}) / 100;
    printf "  jobs per full window               : %.1f\n",   $d->{full_jobs};
    printf "  API-\$ value of one full window     : \$%.4f\n", $d->{full_cost};
    printf "  ie_tokens budget per full window   : %.0f\n",   $d->{full_ie};

    if (defined $PLAN_PRICE) {
        print "-" x 78, "\n";
        my $api_month = $d->{full_cost} * $WPM;
        printf "PLAN vs API  (assuming %.1f full window(s)/month):\n", $WPM;
        printf "  Plan price / month                 : \$%.2f\n", $PLAN_PRICE;
        printf "  API-\$ for same work / month        : \$%.2f\n", $api_month;
        my $be_windows = $d->{full_cost} > 0 ? $PLAN_PRICE / $d->{full_cost} : 0;
        printf "  Break-even                         : %.2f full windows/month\n", $be_windows;
        printf "  => At your %.1f window(s)/month, %s is cheaper.\n",
            $WPM, ($api_month > $PLAN_PRICE ? 'the PLAN' : 'the API');
    }
    print "=" x 78, "\n";
    print "NOTE: API-\$ comes from total_cost_usd (API list-price equivalent). On a plan\n";
    print "you pay the flat fee and are limited by the token window, not these dollars;\n";
    print "this compares what the SAME work would cost pay-as-you-go vs the plan fee.\n";
    printf "Session end: %s\n", iso_now();
    print "Ledger appended to: $LEDGER\n";
}

# ===========================================================================
# Shared run + accounting
# ===========================================================================

sub metric_keys {
    return qw(
        duration_ms total_cost_usd num_turns output_tokens
        cache_creation_input_tokens cache_read_input_tokens
        input_tokens ttft_ms
    );
}

sub iso_now {
    my ($t) = @_;
    $t //= time();
    my $int = int($t);
    return strftime('%Y-%m-%dT%H:%M:%S', localtime($int))
         . sprintf('.%03d', int(($t - $int) * 1000));
}

sub do_run {
    my ($id) = @_;
    my $t0 = time();
    my $start_iso = iso_now($t0);
    my ($json, $exit) = run_claude($id, $prompt);
    my $t1   = time();
    my $end_iso = iso_now($t1);
    my $wall = ($t1 - $t0) * 1000;

    my $r = eval { decode_json($json) };
    my %run = (wall_ms => $wall, start_iso => $start_iso, end_iso => $end_iso);

    if (!$r) {
        # Unparseable output often means a hard rate-limit / transport error.
        my $limitish = ($json // '') =~ /rate.?limit|usage limit|too many requests|\b429\b|overloaded|quota/i;
        $run{status}       = 'BAD';
        $run{rate_limited} = ($limitish || $exit != 0) ? 1 : 0;
        $run{limit_msg}    = $limitish ? 'rate-limit text in output' : "exit=$exit";
        $run{err}          = $@ || 'empty/unparseable output';
        $run{$_} = 0 for (metric_keys(), 'reslen', 'ie_tokens');
        return \%run;
    }

    my $denials  = ref $r->{permission_denials} eq 'ARRAY' ? scalar @{$r->{permission_denials}} : 0;
    my $reslen   = defined $r->{result} ? length $r->{result} : 0;
    my $is_error = $r->{is_error} ? 1 : 0;

    # Rate-limit detection must look ONLY at error/status fields — never at a
    # successful result body (the audit report itself mentions "overloading"
    # etc. and would false-positive). A successful run is never rate-limited.
    my $err_text = join(' ', grep { defined }
        $r->{subtype}, $r->{api_error_status}, ($is_error ? $r->{result} : ()));
    my $limitish = ($is_error || $exit != 0)
        && $err_text =~ /rate.?limit|usage limit|too many requests|\b429\b|overloaded|quota/i;

    $run{denials}      = $denials;
    $run{reslen}       = $reslen;
    $run{rate_limited} = $limitish ? 1 : 0;
    $run{limit_msg}    = $limitish ? $err_text : undef;
    my $msg            = $err_text;
    $run{status}       = (!$is_error && $denials == 0 && $reslen > 0) ? 'ok' : 'BAD';
    $run{err}          = $run{status} eq 'ok' ? undef
                       : $is_error ? "is_error: $msg" : "denials=$denials reslen=$reslen";

    my $u = $r->{usage} // {};
    for my $k (metric_keys()) {
        $run{$k} = exists $r->{$k} ? $r->{$k} : exists $u->{$k} ? $u->{$k} : 0;
    }
    $run{ie_tokens} =
          $run{input_tokens}               * $W{input}
        + $run{cache_creation_input_tokens} * $W{cache_cr}
        + $run{cache_read_input_tokens}     * $W{cache_rd}
        + $run{output_tokens}               * $W{output};
    return \%run;
}

sub print_run_line {
    my ($i, $r) = @_;
    printf STDERR "  run %d: %-3s  %6.1fs  \$%.4f  out=%d cc=%d cr=%d ie=%.0f turns=%d denials=%d\n",
        $i, $r->{status}, $r->{duration_ms} / 1000, $r->{total_cost_usd},
        $r->{output_tokens}, $r->{cache_creation_input_tokens},
        $r->{cache_read_input_tokens}, $r->{ie_tokens}, $r->{num_turns}, $r->{denials} // 0;
}

# ===========================================================================
# Benchmark summary table
# ===========================================================================

sub print_benchmark_table {
    my ($summary) = @_;
    print "\n";
    print "Benchmark: p-limit audit prompt  |  avg of runs ", $WARMUP + 1, "-$RUNS (run 1 = cache warm-up, discarded)\n";
    print "=" x 104, "\n";
    printf "%-8s %3s  %8s  %9s  %6s  %7s  %8s  %8s  %11s\n",
        'Model', 'n', 'dur(s)', 'cost($)', 'turns', 'out_tok', 'cache_cr', 'cache_rd', 'ie_tokens';
    print "-" x 104, "\n";
    for my $m (@MODELS) {
        my $a = $summary->{$m->{tier}};
        if (!$a || !$a->{n}) { printf "%-8s  no usable runs\n", $m->{tier}; next; }
        printf "%-8s %3d  %8.1f  %9.4f  %6.1f  %7.0f  %8.0f  %8.0f  %11.0f\n",
            $m->{tier}, $a->{n}, $a->{duration_ms} / 1000, $a->{total_cost_usd},
            $a->{num_turns}, $a->{output_tokens},
            $a->{cache_creation_input_tokens}, $a->{cache_read_input_tokens},
            $a->{ie_tokens};
    }
    print "=" x 104, "\n";
    print "cache_cr/cache_rd = cache creation/read input tokens.\n";
    print "ie_tokens = WITHIN-MODEL token volume (out*5 + cache_cr*1.25 + cache_rd*0.1 + in*1).\n";
    print "  It compares runs/caching FOR ONE MODEL. It is NOT a cross-model plan-capacity\n";
    print "  figure: heavier models cost more plan budget per token by an unpublished factor,\n";
    print "  so do NOT compare ie_tokens between tiers. Use SATURATE mode for real plan budget.\n";
}

sub write_json_summary {
    my ($summary) = @_;
    my $out = "$SCRIPT_DIR/testrunner-results.json";
    if (open my $fh, '>', $out) {
        print $fh encode_json($summary);
        close $fh;
        print "Raw summary written to $out\n";
    }
}

# ===========================================================================
# CSV ledger — every run, every invocation, appended
# ===========================================================================

sub ensure_ledger_header {
    return if -s $LEDGER;
    open my $fh, '>', $LEDGER or die "open ledger $LEDGER: $!\n";
    print $fh "start_iso,end_iso,mode,tier,model,run_index,status,rate_limited,"
            . "duration_ms,cost_usd,input_tokens,cache_cr,cache_rd,output_tokens,ie_tokens\n";
    close $fh;
}

sub log_run {
    my ($mode, $tier, $id, $i, $r) = @_;
    open my $fh, '>>', $LEDGER or die "append ledger $LEDGER: $!\n";
    printf $fh "%s,%s,%s,%s,%s,%d,%s,%d,%.0f,%.6f,%d,%d,%d,%d,%.1f\n",
        ($r->{start_iso} // ''), ($r->{end_iso} // ''),
        $mode, $tier, $id, $i,
        $r->{status}, ($r->{rate_limited} ? 1 : 0),
        $r->{duration_ms}, $r->{total_cost_usd},
        $r->{input_tokens}, $r->{cache_creation_input_tokens},
        $r->{cache_read_input_tokens}, $r->{output_tokens}, $r->{ie_tokens};
    close $fh;
}

# ===========================================================================

sub run_claude {
    my ($model, $p) = @_;
    my @cmd = (
        'claude', '-p', $p,
        '--model', $model,
        '--output-format', 'json',
        '--allowedTools', 'Read',
    );
    open my $ph, '-|', @cmd or die "exec claude: $!\n";
    local $/; my $out = <$ph>;
    close $ph;
    my $exit = $? >> 8;
    return ($out // '', $exit);
}
