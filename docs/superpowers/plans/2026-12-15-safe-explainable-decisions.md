# Safe, Explainable Decisions from External Definitions Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [x]`) syntax for tracking.

**Goal:** Let a host validate an external definition once and repeatedly obtain deterministic, explainable decisions from a resolved in-memory snapshot.

**Architecture:** Add a safe import path and a prepared evaluation plan alongside the trusted API. Keep source documents portable and compiled programs ephemeral. Predicated owns expression semantics. Goodbase owns resolution, permissions, approval, replay storage, proposed actions and execution.

**Tech Stack:** Elixir ~> 1.18, JSON, ExUnit, :crypto, PostgreSQL for adapter tests, optional Predicated starting with R2 expressions.

**Spec:** RFC R in the request, RuleMatch 0.1.0 at `7c984ad` plus local comparison work. Companion drafts in Goodbase at `docs/rules/` (2026-12-15) are `README.md` (release matrix and shared acceptance example), `predicated.md` and `goodbase-rules.md`. The examples below are proposed interfaces and test expectations.

## Implementation status · 2026-12-15

R1 and native R2 run independently. Development and test environments pin [Predicated at e34c4c8](https://github.com/themusicman/predicated/commit/e34c4c8eb4fcf2d1da38b090f4162ef3966f9378) for strict R2 and typed R3. This commit supports Decimal 2 and 3. [Consuming applications](../../../README.md#optional-predicated-integration) can use the same Git pin before a Hex release.

The [public API guide](../../../README.md#external-definitions-and-pure-decisions) records the selected defaults. Strict errors abort decisions. The host supplies pinned registries and can require exact function versions on replay. Native and strict comparisons remain separate because case folding and missing operands differ. Normalized inputs, referenced derived fields and selected formulas share a conservative work allocation. Checked tasks cover local implementation and verification. Publication and downstream rollout remain separate.

## Global Constraints

- No persistence, adapter lookup, action dispatch or recursive ruleset calls during evaluation. The same boundary applies to preview. File, Ecto and Store remain independently usable.
- Accept only deployed, trusted, pure callbacks by registered name and pinned version. Documents cannot supply code or choose modules, files, repos or queries.
- Publish versioned capabilities before downstream upgrades. Reject unsupported features on import. Never silently change semantics or fall back to trusted decoding.

| Increment | Minimum dependency | What can ship |
|---|---|---|
| R1 | Current RuleMatch | Safe native format 1 and pure best decisions for G1. P1 can proceed in parallel. |
| R2 native subset | R1 | Format 2 native ranking, stopping, composition and assertions can ship separately with expressions disabled. |
| Complete R2 | R1 and pinned P1 | Strict boolean expressions and proven parity for G2. If P1 stalls, keep native support and defer remote expressions. |
| R3 | Complete R2 and pinned P2 | Typed derived fields and formula outcomes. Goodbase must check capabilities before enabling them. |

## Review Focus

- Existing atom names and novel keys must survive the same round trip (Task 1).
- A slash or tilde in an invalid field must point to the right JSON member (Task 1).
- An author can legitimately return a key named `rule_id` (Task 2).
- A stopped rule must never invoke a failing predicate (Task 4).
- A literal resembling a formula must remain data across upgrades (Task 8).

## Implementation workflow

Paths below are relative to the repository. New modules under `lib/rule_match/` use the RuleMatch namespace. For each task first add the specified ExUnit cases, run `mix test test/<file>_test.exs` for the named files and confirm the new expectation fails for the intended reason. Implement, rerun to zero failures, update the corresponding README example and commit only that task's changes. Use the database setup below even for targeted Mix tests because `test/test_helper.exs` starts both repos.

### Parallel work and integration

Agree on the contract, error codes and Decision fields first. Assign one integrator to shared changes in Ruleset, Codec, Plan and Decision. Other workers can build isolated modules and fixtures against those interfaces.

| Stage | Parallel work | Integration check |
|---|---|---|
| R1 | Safe decoding and roster validation · strict condition traversal · canonical hashes and native routing cases | Prepare and evaluate the decoded fixture, then run the atom probe end to end. |
| Native R2 | Rank and stop traversal · composition · decision comparisons | Feed the same ordered selected results to composition and comparisons. Verify skipped callbacks never run. |
| Waiting for P1 or P2 | Prepare differential cases, graph error fixtures and decimal vectors | Verify both versioned interfaces before enabling their respective features. Keep the native-only test run. |

## R1 · Safe interchange and stable results

### Task 1 · Validate before constructing rules

**Files:** Modify `lib/rule_match/{ruleset,codec}.ex`, add `lib/rule_match/{safe_codec,contract}.ex`, `test/safe_codec_test.exs` and `test/support/atom_probe.exs`.

- [x] Pin the new boundary with both map and JSON cases. For a duplicate second ID and an undeclared outcome key `a/b~c`, expect both `/rules/1/id` and `/rules/1/outcome/a~1b~0c`. Cover malformed JSON, exact limits and one over, invalid nested operators, unknown predicate/roster, unsafe terms, regex, selectors and attempted limit overrides.
- [x] Add `Ruleset.from_map(map, mode: :safe, contract: contract)` and equivalent `from_json/2` returning `{:ok, ruleset}` or `{:error, [%{pointer: path, code: code}]}`. Dispatch before legacy `Codec.rule_from_map/1` reaches `String.to_atom/1`. Leave trusted arity-one imports and regex flags intact. Bound bytes and nesting before recursive decoding, reject duplicate JSON members and walk maps under equivalent structural limits.
- [x] In Contract intersect host ceilings with format limits for depth, nodes, strings, collections, rules, roster entries and diagnostics. Validate IDs, uniqueness, required keys, input paths, normalization fields, outcome types, predicate arity and versions, operator allowlists and operand shapes recursively. Dynamic contracts may allow new fields within limits. Report all reachable errors in stable pointer order up to the cap with truncation signaled. Stop unsafe traversal at a breached bound.
- [x] Build only validated structures. Use fixed lookup tables for operators including comparison suboperators. Preserve arbitrary strings through condition arguments, nested outcome lists, metadata, roster names and cells. Reject non-JSON terms in map documents. Exercise grouped roster cells, wildcards and date ranges against `test/roster_test.exs` and trusted round trips against `test/codec_test.exs`.
- [x] Exclude indirect trusted decoders in `StoredData.validate_rule/1` and Store from external validation and preview. Probe an outcome key longer than 255 characters under a permissive contract. Before `Roster.put/5` overwrites a normalized cell, reject duplicate member/category pairs after trimming and folding, overlaps across grouped entries and simultaneous category and categories keys.
- [x] Run `MIX_ENV=test mix run --no-start test/support/atom_probe.exs` in a fresh VM. Warm success, error, export and evaluation paths first. Measure `:erlang.system_info(:atom_count)` around batches of thousands of distinct keys in bounded documents and candidates, including known atom spellings and nested maps. Assert zero growth and decoded data equality after export and reimport. Extend the probe through Task 2 before release.

### Task 2 · Prepare once and evaluate in memory

**Files:** Modify `lib/rule_match.ex` and `lib/rule_match/{ruleset,condition}.ex`. Add `lib/rule_match/{plan,decision}.ex` and `test/decision_test.exs`.

- [x] Test `assert {:ok, %{status: :no_match, matches: [], selected_ids: [], skipped_ids: [], outcome: nil}} = RuleMatch.evaluate(plan, valid_nonmatch, [])`. Require tagged errors for invalid input and a failing registered predicate, with no actionable payload. Check that author keys `rule_id`, `priority` and `explanation` survive untouched.
- [x] Implement `RuleMatch.prepare(ruleset, contract) -> {:ok, plan} | {:error, errors}`. Revalidate against the supplied contract, bind immutable registry and roster snapshots, recompute scores ignoring author metadata and retain source indices. Start with native best. Use the same validation logic as import.
- [x] Implement `RuleMatch.evaluate(plan, candidate, opts) -> {:ok, %Decision{}} | {:error, errors}`. Validate shape and limits, reject nested atom/string collisions, convert permitted host atom keys to strings, then apply date and downcase rules once without `Ruleset.normalize/2`'s existing-atom conversion. Check normalized types. Test missing, null, false and invalid dates separately.
- [x] Return `:matched` with ranked matches, individual selected results, selected IDs, composed outcome, skipped IDs, fingerprint and optional bounded explanations. Carry tagged failures through compounds without treating errors as false or negating them into success. Capture traces during evaluation so explanation never reruns callbacks.
- [x] Implement strict traversal separately from eager `Condition.explain/3`. Short-circuit left to right and mark skipped branches. Test exceptions and nonboolean predicate returns under OR, NOT and NONE, both visited and unreachable where applicable. Project compact match summaries instead of embedding legacy Match structs. Assert default results omit rule bodies, candidate values and roster cell metadata.
- [x] Preserve format 1 semantics for `match`, `best`, `select`, `decide` and `compile/1`. Run `mix test test/engine_test.exs test/ruleset_test.exs test/decision_test.exs` to protect ties, all legacy alternatives, original candidate selection, roster overrides and `:nomatch`.
- [x] Create `test/fixtures/ticket_routing.json` and `test/routing_test.exs` now using Task 6’s native fixture. Assert the best winner, outcome, tie and no-match cases directly with ExUnit. Use legacy `match/3` on trusted equivalents to check both ranks until R2 diagnostics land.

### Task 3 · Separate decision identity from reading freshness

**Files:** Add `lib/rule_match/fingerprint.ex` and `test/fingerprint_test.exs`. Extend `lib/rule_match/{ruleset,reading}.ex` and `test/reading_test.exs`.

- [x] Test equal hashes for reordered map keys and prose edits, different hashes for reordered tied rules, changed normalization, referenced roster content or predicate version. Test that changing an unrelated roster leaves a sealed reading fresh.
- [x] Implement `Fingerprint.decision(plan) -> binary` using versioned canonical JSON and SHA-256. Preserve array order. Include semantic engine and format versions, rule IDs, priorities, conditions, outcomes, effective normalization, relevant contract policies, limits and resolved dependencies. Extend with strategy, stops, reducers, language, formulas and transitive versions as introduced. Exclude compiled terms, prose and approval state.
- [x] Add checked `Ruleset.to_map(ruleset, format: target)` and `to_json/2` returning tagged success or pointer errors. Round-trip representable format 1 without changing existing exports. Reserve format 2 until Task 4. Guard legacy saves and adapter writes against dropping unsupported syntax. Preserve existing reading hashes for unchanged format 1 and never reseal on import.

**R1 release gate.** Pass the isolated probe, shared native fixture below and full suite. Verify safe preview and repeated evaluation without starting a repo or reading files. Document trusted versus external entry points and publish format 1 capabilities for G1.

**Selected defaults.** Use the built-in JSON decoder with duplicate detection. Require nonblank string IDs and cap diagnostics at 100. Undeclared fields are allowed only for open schemas. Invalid normalized dates fail evaluation.

## R2 · Conditions, ranking and composition

### Task 4 · Introduce format 2 and ranked traversal

**Files:** Extend `lib/rule_match/{safe_codec,ruleset,rule,plan,decision}.ex` and `lib/rule_match.ex`. Add `test/ranked_evaluation_test.exs`.

- [x] Test high priority over specificity, equal-score source ties, nested OR and negation, empty matches and false then true stops. Put a raising predicate after the matching stop and assert it is skipped. Test format 2 round trips and refusal to downgrade stops, expressions or composition with lost meaning.
- [x] Parse and export explicit strategy, rule `stop_processing` and composition configuration. Reject unknown combinations. For representable best rules allow explicit format 1 export. Keep new syntax out of format 1 and old storage paths that cannot preserve it.
- [x] Implement `Plan.rank(rules) -> ranked_rules` before evaluation using ascending `{-priority, -specificity, source_index}`. Reuse `Condition.specificity/1` for native nodes. Sum top-level conditions, all and none, take max with floor one for any, preserve not and score leaves including opaque calls as one. Existing `match/3` filters before sorting and cannot implement stopping.
- [x] Best selects the first match. Offer separate lower-rank diagnostics for simulation, preserving the winner and distinguishing unvisited rules from failures. All visits in rank order on the same normalized input, includes the first matching stop and records the remaining IDs in order as skipped. A failed condition never stops traversal. Pass only selected results to composition.

- [x] Exercise legacy `Ruleset.save/2`, `Codec.rule_to_map/1` and Store writes with a stopping rule. Reject lossy writes before file or database mutation and verify previous contents survive.

### Task 5 · Compose without losing evidence

**Files:** Add `lib/rule_match/composition.ex` and `test/composition_test.exs`. Extend Contract, Plan and Decision.

- [x] Test two selected outcomes with the same key, first null and second non-null, plus disjoint keys and nested maps. Assert merge retains null and whole first maps. Table-test every aggregate, missing contributions, invalid types, absent reducer versions, reducer failure and skipped inputs.
- [x] Implement `Composition.compose(spec, selected, registry) -> {:ok, value} | {:error, errors}`. Best returns the winner's outcome. All defaults to collect in order. Merge uses top-level first presence. Preserve individual results for every mode and return no-match before reducing empty selections.
- [x] Validate one operator per aggregate field. Implement sum, min, max, average, count, any, all, append, unique, first and last. Ignore absent fields, omit empty groups, preserve first-seen order for unique and reject incompatible contributions. Require explicit decimal scale and rounding for averages independently of P2. Validate custom reducer name, version and output contract, then call only the bound pure function. Any failure aborts composition.

- [x] If using Decimal for native averages, declare it directly in `mix.exs` instead of relying on Ecto's transitive dependency. Test exact inputs and inexact division under two rounding modes without Predicated.

### Task 6 · Prove and compare the shared routing decision

**Files:** Extend `test/fixtures/ticket_routing.json` and `test/routing_test.exs`. Add `lib/rule_match/decision_diff.ex`. Keep the local `RuleMatch.Comparison` for field comparisons.

- [x] Encode format 1 rules in order, both priority 10. Rule `enterprise` tests tier equals enterprise and returns queue general. Rule `billing` tests that same tier plus category equals billing and returns queue billing. Run the native best case in R1, then extend it in R2.

| Candidate or edit | Ranked matching IDs and specificity | Expected decision |
|---|---|---|
| Enterprise billing ticket, best with diagnostics | billing 2, enterprise 1 | billing, queue billing |
| Same input, all with collect | billing 2, enterprise 1 | both queues in that order |
| Remove billing's category check | enterprise 1, billing 1 | enterprise, queue general |
| Same edit with both queues set to general in both snapshots | same tie | changed winner even though output is unchanged |
| Non-enterprise billing ticket | none | no match |

- [x] Implement `DecisionDiff.check(decision, expected) -> :ok | {:error, differences}` and `DecisionDiff.compare(before, after_decision) -> differences` with ordered expected/actual values for status, winner, selected and skipped IDs, outcomes and explanation codes. Test each mismatch independently. Goodbase adds proposed billing assignment assertions and retry checks.

### Task 7 · Integrate strict P1 booleans

**Files:** Update `mix.exs`, `mix.lock`, SafeCodec, Plan, Fingerprint and Reading. Add `lib/rule_match/expression.ex` and `test/expression_test.exs`. Extend routing and reading tests.

- [x] Replace billing's conditions in format 2 with one `{"op":"expr","expression":"tier == 'enterprise' AND category == 'billing'"}`. Require the same table results and scores. Test malformed trailing input, unknown paths, missing versus null, wrong types, exhausted budgets and short-circuited errors. A visited strict error aborts even inside OR or NOT.
- [x] Bind an optional pinned P1 dependency. Implement `Expression.compile(source, version, contract)` via `Predicated.compile(source, fields: schema, expect: :boolean)` and evaluate the versioned tree with a shared work budget. Persist source and language version, recompile on load and reject unavailable versions. Translate locations to pointer plus span. Expose visited and skipped branches without logging input values.
- [x] Score AND, OR, NOT and calls by Task 4 using the inspectable P1 tree. Leave expressions on the strict interpreter by default. Compare native and expression winners, order, scores, errors and branch codes for the routing fixture, including case folding, whitespace, missing operands and type mismatches. Record divergences and block lowering or native consolidation for each unproven operator. Keep named predicates available.
- [x] Extend reading hashes with referenced expression source and pinned definitions. Prove changed dependencies stale only affected prose and leave approval to the host. Run native tests with Predicated absent and verify expression import fails closed.

**R2 release gate.** Pass Tasks 4–6 for a native subset. Require Task 7 with a pinned P1 for full R2. Run the common gates, publish supported strategies, operators, reducer contracts and limits, then allow G2 to depend on that version.

**Selected defaults.** Best stops at the winner unless diagnostics request lower ranks. Any visited strict error aborts. Count includes null. Append and unique accept arrays. Average requires a scale and rounding mode.

## R3 · Derived values after P2

### Task 8 · Compile the dependency graph

**Files:** Add `lib/rule_match/derived.ex` and `test/derived_test.exs`. Extend SafeCodec, Contract, Plan, Expression and dependency constraints.

- [x] Test self and indirect cycles, unknown dependencies, input shadowing, function cycles, invalid arity/types and unavailable versions. Round-trip a formula-shaped object as literal data in both formats.
- [x] Define explicit format 2 formula slots with tagged nodes such as `{"$formula":"price * quantity"}` and an opaque `{"$literal": ...}` escape. Never interpret ordinary objects or format 1 data as programs. Reject formula syntax without P2.
- [x] Require a document-level opt-in for formula interpretation. Reload an older format 2 outcome containing a formula-shaped object without opt-in and prove it remains inert. Reject downgrades that lose the distinction.
- [x] At preparation validate declared result types even on rules that never win. Reject forbidden calls and transitive function version mismatches before running any candidate.
- [x] Implement `Derived.prepare(doc, contract) -> {:ok, effective_contract, programs} | {:error, errors}` via P2 typed programs. Validate the whole graph, then topologically order the transitive fields referenced by conditions and outcomes. Expose `Plan.dependencies(plan)` with field paths, types, source versions and pinned transitive function requirements for validation and replay.

### Task 9 · Evaluate once and preserve precision

**Files:** Extend Derived, Plan, Decision, Composition, Fingerprint and Reading. Add `test/formula_outcome_test.exs`.

- [x] Instrument a shared dependency used by two rules and an outcome. Assert one computation per candidate, zero for unused fields and zero outcome calls for losers or skipped rules. Assert typed decimal strings `0.10 + 0.20` produce `0.30` losslessly through JSON. Cover division by zero, missing rounding, overflow, float mixing, incompatible units and exhausted budgets.
- [x] Implement `Derived.evaluate(plan, normalized_input)` before condition traversal. Pass time explicitly, charge work across phases, evaluate only selected outcome programs, validate output types and then compose. Propagate errors without partial results. Use P2 exact arithmetic and a typed decimal string encoding.
- [x] Keep exact decimal values through aggregation and encode only at the JSON boundary. Test the 0.30 vector through composition and export, plus a shared budget exceeded only by combining derived and selected outcome work.
- [x] Include transitive formula and function definitions in decision and affected reading hashes. Test a version-only change, stale prose, missing replay dependency and stable results after reloading source.

**R3 release gate.** Require pinned P2 with versioned typed functions, exact arithmetic and limits. Run shared decimal vectors against both libraries, rerun R1/R2 fixtures and common gates, and publish formula capabilities before Goodbase enables writes.

**Selected defaults.** Use Predicated v2 and require a typed schema for derived names. Reject shadowing. Interpret tagged outcome fields only with explicit formula opt-in and return normal decimal text preserving scale.

## Common release checks

- [x] From the README setup run `mix deps.get`, `docker compose up -d --wait`, `MIX_ENV=test mix rule_match.setup`, then `mix test`. Require zero failures including file/configured rulesets, Ecto adapter, schema, migration, Store and concurrent writes. Include local comparison tests if present. Never reset the development database.
- [x] Run `mix format --check-formatted` and the Task 1 isolated probe. Round-trip old fixtures and replay the routing table for every supported format. Confirm no unsupported write silently drops data.
- [x] Add `bench/decisions.exs` in R1 and extend each release. Run `MIX_ENV=test mix run --no-start bench/decisions.exs` on pinned small, typical and maximum-size fixtures. Time decode/prepare separately from warmed repeated evaluation of one plan, with traces on and off. Record VM, fixture sizes, latency percentiles and memory. See the [local baseline](../../../bench/README.md).
- [ ] Establish performance regression thresholds from repeated runs on consistent hardware before enforcing them in CI.
