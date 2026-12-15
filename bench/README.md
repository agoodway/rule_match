# Decision benchmark

Run from the repository root. The script checks for both Predicated language versions and runs without starting a database.

```sh
mix deps.get
MIX_ENV=test mix run --no-start bench/decisions.exs
```

Each format 2 fixture uses `all` with collect. Every rule matches the same billing ticket. Before timing repeated evaluations, the script verifies the selection count, the explanation setting and every collected total.

- **Native** uses an equality condition and returns a literal `"0.30"`.
- **Strict** evaluates the equivalent Predicated v1 expression and returns the same literal.
- **Formula** uses native equality, derives `amount = price + 0.10` once, then evaluates `amount + 0.10` per selected outcome with Predicated v2. The input price is `"0.10"`.

## Local baseline

Recorded on 2026-12-15 with Elixir 1.20.4, OTP 28, Predicated `e34c4c8` and Decimal 3.1.1 on an AMD Ryzen 9 7950X. Each timing cell shows p50 / p95 in microseconds.

| Rules | Fixture | Import and prepare | Evaluate | Evaluate with explanations |
| ---: | --- | ---: | ---: | ---: |
| 2 | Native | 56 / 97 | 11 / 13 | 11 / 12 |
| 2 | Strict | 133 / 153 | 11 / 12 | 11 / 15 |
| 2 | Formula | 235 / 251 | 16 / 19 | 16 / 19 |
| 100 | Native | 1,710 / 1,937 | 203 / 244 | 206 / 263 |
| 100 | Strict | 5,557 / 6,259 | 214 / 229 | 237 / 373 |
| 100 | Formula | 5,556 / 6,079 | 296 / 304 | 300 / 309 |
| 5,000 | Native | 92,784 / 114,868 | 10,364 / 12,418 | 11,145 / 17,654 |
| 5,000 | Strict | 282,433 / 495,041 | 11,610 / 14,485 | 13,319 / 16,870 |
| 5,000 | Formula | 541,274 / 674,132 | 17,136 / 19,914 | 17,680 / 18,911 |

Import includes safe JSON decoding, validation, compilation, ranking and fingerprinting. It runs 25 times per fixture. Evaluation reuses one plan with 500, 100 and 25 samples respectively for 2, 100 and 5,000 rules. Each phase has one warm-up call. Percentiles use nearest ranks.

These single-process samples include garbage collection and scheduler noise. The script reports process memory after each phase, which includes retained heap space and can vary with collection timing. It does not measure peak memory or allocations per decision. The largest fixture reaches the default rule count limit with simple programs. More expensive conditions can exhaust the work budget earlier. Use repeated runs on comparable hardware before setting performance thresholds.
