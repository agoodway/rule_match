# RuleMatch Benchmarking Suite

Benchmarking, baseline diffing, and function-level profiling for `RuleMatch`. Runs without starting PostgreSQL or Ecto repos.

## Quick start

```sh
# List all suites and scenarios
mix bench --list

# Fast feedback loop (~25-30s for all 46 scenarios) and save a baseline snapshot
mix bench --profile quick --save baseline

# Run one suite or a regex-filtered subset and compare against the baseline
mix bench --suite evaluate --profile standard --compare baseline
mix bench --only decimal --compare baseline

# Compare any two saved snapshots (exits non-zero if p50 regresses beyond threshold)
mix bench.compare baseline after --fail-on-regression 10

# Profile CPU time and memory allocations per function with OTP :tprof
mix bench.profile evaluate/all_dense_native_500 --top 20
mix bench.profile operators/decimal_ordered_200 --rule-match-only
```

Standalone script entrypoints are also available if you prefer `mix run --no-start`:

```sh
MIX_ENV=test mix run --no-start bench/run.exs --profile quick --save baseline
MIX_ENV=test mix run --no-start bench/compare.exs baseline after
MIX_ENV=test mix run --no-start bench/profile.exs evaluate/all_dense_native_500
```

Saved snapshots default to `bench/results/<tag>.json` (gitignored).

## Optimization workflow

1. **Capture a baseline** before changing code:
   ```sh
   mix bench --profile standard --save baseline
   ```
2. **Profile a target scenario** to pinpoint exact CPU and allocation hotspots:
   ```sh
   mix bench.profile evaluate/all_dense_native_500 --mode both --top 20
   ```
3. **Make a focused change** and verify correctness:
   ```sh
   mix test
   MIX_ENV=test mix run --no-start test/support/atom_probe.exs
   ```
4. **Re-benchmark and diff against baseline** (watch `Speedup`, `Alloc Δ`, and deterministic `Reds Δ`):
   ```sh
   mix bench --suite evaluate,operators --profile standard --compare baseline --save after
   ```

## Suites and coverage

Every scenario runs a correctness assertion before timing so optimizations cannot silently break semantics.

| Suite | Scenarios | What it measures |
| --- | ---: | --- |
| `import` | 10 | Safe JSON decode (`Ruleset.from_json/2`), `RuleMatch.prepare/2` isolation, Predicated v1/v2 compile+prepare, 1,000-member roster import, trusted format 1 import, pretty JSON export, `Ruleset.seal_readings/1`, and 5,000-rule scale import |
| `evaluate` | 14 | 20-field candidate ingestion/normalization (string vs atom keys), `:best` early-hit / late-hit / no-match / `diagnostics: true`, `:all` sparse (5%), `stop_processing`, dense native/strict/formula, `explain: true` tracing overhead, and 5,000-rule scale evaluation |
| `operators` | 10 | Case-insensitive `eq`/`neq`/`in`/`not_in`, `starts_with`/`ends_with`/`contains`, `:decimal` ordered & `between`, dates/timestamps/`overlaps`, collections (`has`/`has_any`/`has_all`/`length`)/`compare_fields`/`approx`/`is_null`/`missing`, nested `all`/`any`/`none`/`not`, 1,000-member roster hits/misses, Predicated v1 compound expressions, and 5-level derived DAG + `$formula` outcomes |
| `composition` | 5 | Format 2 `collect`, `merge`, `aggregate` (Decimal sum/max/average w/ rounding + count), `aggregate` (unique/append/all/any/first/last), and `custom` host reducer |
| `legacy` | 5 | Format 1 `match/3`, `decide/3`, `select/3` on the real `cleveland.csv` + `hypertension_rules.json` dataset, and precompiled `%Regex{}` vs string regex patterns |
| `concurrency` | 2 | Multi-scheduler parallel throughput (`ops/sec`) evaluating a shared immutable `RuleMatch.Plan` across all BEAM schedulers |

## Metrics explained

- **p50 / p95 / p99**: Wall-clock per-operation latency percentiles measured with `System.monotonic_time(:nanosecond)` and adaptive batching for sub-millisecond functions.
- **IPS**: Mean throughput (iterations per second).
- **CV**: Coefficient of variation across timed batches (noise/stability indicator).
- **Alloc/op**: Exact heap bytes allocated per operation inside an isolated worker process, measured via Erlang GC trace events plus used-word delta (immune to GC timing artifacts).
- **Reds/op**: BEAM reductions per operation inside an isolated worker process — deterministic across CPU frequency/load, making it a strong noise-free signal during optimization.

## Profiles

- `--profile quick` — 150 ms warmup, 350 ms sampling (~30s full suite; ideal for rapid iteration)
- `--profile standard` (default) — 400 ms warmup, 1,200 ms sampling (recommended for before/after comparisons)
- `--profile thorough` — 1,000 ms warmup, 3,000 ms sampling (lowest noise for final verification)

Use `--skip-scale` to skip the 5,000-rule scale scenarios, or `--skip-memory` to skip allocation/reduction tracing.

## Suite baseline (2026-12-17)

Recorded with `mix bench --profile quick` on Elixir 1.20.4, OTP 28, 32 schedulers, AMD Ryzen 9 7950X, Predicated `e34c4c8`, Decimal 3.2.1 (before vs after performance optimization pass; 46/46 scenarios faster, **4.81x** geometric mean speedup).

| Scenario | Before p50 | After p50 | Speedup | After Alloc/op | After Reds/op |
| --- | ---: | ---: | ---: | ---: | ---: |
| `import/safe_decode_native_250` | 1.62 ms | 667.0 µs | 2.43x | 898.4 KB | 91,119 |
| `import/prepare_only_native_250` | 2.98 ms | 1.12 ms | 2.66x | 1.74 MB | 256,609 |
| `import/decode_prepare_strict_100` | 7.84 ms | 756.0 µs | 10.37x | 1.08 MB | 144,619 |
| `import/decode_prepare_formula_100` | 7.85 ms | 1.88 ms | 4.17x | 1.48 MB | 188,243 |
| `import/decode_prepare_roster_1000` | 28.75 ms | 15.22 ms | 1.89x | 17.82 MB | 1,904,132 |
| `import/seal_readings_250` | 58.45 ms | 1.89 ms | 30.85x | 2.47 MB | 495,541 |
| `import/decode_prepare_native_5000` | 193.57 ms | 95.58 ms | 2.03x | 59.99 MB | 6,831,615 |
| `evaluate/candidate_ingest_strings` | 59.3 µs | 6.9 µs | 8.59x | 11.9 KB | 1,624 |
| `evaluate/best_early_hit_500` | 13.4 µs | 6.6 µs | 2.04x | 8.0 KB | 2,296 |
| `evaluate/best_late_hit_500` | 901.3 µs | 80.0 µs | 11.27x | 174.8 KB | 29,820 |
| `evaluate/all_sparse_5pct_500` | 903.4 µs | 80.7 µs | 11.20x | 181.2 KB | 27,598 |
| `evaluate/all_dense_native_500` | 946.0 µs | 73.8 µs | 12.83x | 164.6 KB | 21,880 |
| `evaluate/all_dense_formula_500` | 1.82 ms | 589.2 µs | 3.09x | 1.09 MB | 132,331 |
| `evaluate/scale_native_5000` | 16.11 ms | 755.4 µs | 21.32x | 1.39 MB | 210,775 |
| `evaluate/scale_formula_5000` | 36.51 ms | 9.96 ms | 3.67x | 8.97 MB | 1,326,897 |
| `operators/string_eq_in_200` | 2.88 ms | 139.8 µs | 20.62x | 238.5 KB | 29,572 |
| `operators/decimal_ordered_200` | 3.43 ms | 89.5 µs | 38.29x | 230.0 KB | 26,338 |
| `operators/collections_and_fields_200` | 3.69 ms | 803.0 µs | 4.60x | 1018.1 KB | 108,828 |
| `operators/roster_lookup_hit_100` | 165.7 µs | 52.4 µs | 3.16x | 72.3 KB | 9,899 |
| `composition/collect_250` | 619.5 µs | 35.3 µs | 17.54x | 84.3 KB | 11,767 |
| `composition/aggregate_decimal_250` | 3.32 ms | 2.23 ms | 1.49x | 2.11 MB | 201,558 |
| `legacy/select_hypertension_cleveland` | 687.8 µs | 418.4 µs | 1.64x | 548.8 KB | 122,366 |
| `concurrency/best_early_hit_500_parallel` | 1.04M ops/s | 2.74M ops/s | 2.63x | — | — |
| `concurrency/all_sparse_5pct_500_parallel` | 15.4K ops/s | 176.3K ops/s | 11.49x | — | — |

---

## Standalone decision benchmark (`bench/decisions.exs`)

The original minimal decision benchmark script remains available for direct continuity with the R1–R3 baselines:

```sh
mix deps.get
MIX_ENV=test mix run --no-start bench/decisions.exs
```

Each format 2 fixture uses `all` with collect. Every rule matches the same billing ticket. Before timing repeated evaluations, the script verifies the selection count, the explanation setting and every collected total.

- **Native** uses an equality condition and returns a literal `"0.30"`.
- **Strict** evaluates the equivalent Predicated v1 expression and returns the same literal.
- **Formula** uses native equality, derives `amount = price + 0.10` once, then evaluates `amount + 0.10` per selected outcome with Predicated v2. The input price is `"0.10"`.

### Original local baseline (2026-12-15)

Recorded on 2026-12-15 with Elixir 1.20.4, OTP 28, Predicated `e34c4c8` and Decimal 3.2.1 on an AMD Ryzen 9 7950X. Each timing cell shows p50 / p95 in microseconds.

| Rules | Fixture | Import and prepare | Evaluate | Evaluate with explanations |
| ---: | --- | ---: | ---: | ---: |
| 2 | Native | 46 / 104 | 8 / 12 | 8 / 9 |
| 2 | Strict | 120 / 176 | 8 / 10 | 9 / 10 |
| 2 | Formula | 213 / 253 | 13 / 16 | 13 / 16 |
| 100 | Native | 1,150 / 1,311 | 133 / 160 | 152 / 222 |
| 100 | Strict | 4,563 / 5,406 | 149 / 267 | 167 / 235 |
| 100 | Formula | 4,879 / 5,666 | 235 / 244 | 245 / 259 |
| 5,000 | Native | 63,893 / 67,868 | 6,864 / 8,481 | 7,282 / 9,438 |
| 5,000 | Strict | 242,343 / 318,672 | 7,831 / 9,734 | 8,939 / 12,438 |
| 5,000 | Formula | 457,692 / 504,495 | 14,437 / 17,476 | 15,131 / 17,834 |
