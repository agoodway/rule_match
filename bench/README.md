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

Import includes safe JSON decoding, validation, compilation, ranking and fingerprinting. It runs 25 times per fixture. Evaluation reuses one plan with 500, 100 and 25 samples respectively for 2, 100 and 5,000 rules. Each phase has one warm-up call. Percentiles use nearest ranks.

These single-process samples include garbage collection and scheduler noise. The script reports process memory after each phase, which includes retained heap space and can vary with collection timing. It does not measure peak memory or allocations per decision. The largest fixture reaches the default rule count limit with simple programs. More expensive conditions can exhaust the work budget earlier. Use repeated runs on comparable hardware before setting performance thresholds.
