defmodule RuleMatch.Bench.Suites do
  @moduledoc false

  alias RuleMatch.Bench.Fixtures
  alias RuleMatch.Ruleset

  @suite_order [:import, :evaluate, :operators, :composition, :legacy, :concurrency]

  @spec suite_names() :: [atom()]
  def suite_names, do: @suite_order

  @doc "Return all benchmark scenarios in canonical suite order."
  @spec all() :: [map()]
  def all do
    Enum.flat_map(@suite_order, &by_suite/1)
  end

  @doc "Filter scenarios by suite names, name substring/regex, and tag exclusions."
  @spec filter(keyword()) :: [map()]
  def filter(opts \\ []) do
    suites = Keyword.get(opts, :suites, [])
    only = Keyword.get(opts, :only, nil)
    skip_scale? = Keyword.get(opts, :skip_scale, false)

    all()
    |> maybe_filter_suites(suites)
    |> maybe_filter_only(only)
    |> maybe_skip_scale(skip_scale?)
  end

  @doc "Find a single scenario by exact id or unique substring."
  @spec find(String.t()) :: {:ok, map()} | {:error, :not_found | {:ambiguous, [String.t()]}}
  def find(query) do
    scenarios = all()

    case Enum.find(scenarios, &(&1.id == query or &1.name == query)) do
      nil ->
        matches =
          Enum.filter(scenarios, fn s ->
            String.contains?(s.id, query) or String.contains?(s.name, query)
          end)

        case matches do
          [single] -> {:ok, single}
          [] -> {:error, :not_found}
          many -> {:error, {:ambiguous, Enum.map(many, & &1.id)}}
        end

      exact ->
        {:ok, exact}
    end
  end

  defp maybe_filter_suites(list, []), do: list
  defp maybe_filter_suites(list, suites), do: Enum.filter(list, &(&1.suite in suites))

  defp maybe_filter_only(list, nil), do: list

  defp maybe_filter_only(list, pattern) do
    regex = Regex.compile!(pattern, [:caseless])

    Enum.filter(list, fn s ->
      Regex.match?(regex, s.id) or Regex.match?(regex, s.description)
    end)
  end

  defp maybe_skip_scale(list, false), do: list
  defp maybe_skip_scale(list, true), do: Enum.reject(list, &(:scale in Map.get(&1, :tags, [])))

  # ---------------------------------------------------------------------------
  # Suite 1: Import, Validation, Compilation, Preparation & Serialization
  # ---------------------------------------------------------------------------

  defp by_suite(:import) do
    contract = Fixtures.decision_contract()

    [
      %{
        id: "import/safe_decode_native_250",
        suite: :import,
        name: "safe_decode_native_250",
        description: "Ruleset.from_json/2 (mode: :safe) on 250 native rules",
        tags: [:core, :import],
        setup: fn -> %{json: Fixtures.decision_json(:native, 250), contract: contract} end,
        fun: fn %{json: json, contract: c} ->
          Ruleset.from_json(json, mode: :safe, contract: c)
        end,
        verify: fn {:ok, %Ruleset{rules: rules}} -> 250 = length(rules) end
      },
      %{
        id: "import/prepare_only_native_250",
        suite: :import,
        name: "prepare_only_native_250",
        description: "RuleMatch.prepare/2 alone on 250 already-decoded native rules",
        tags: [:core, :import],
        setup: fn ->
          json = Fixtures.decision_json(:native, 250)
          {:ok, rs} = Ruleset.from_json(json, mode: :safe, contract: contract)
          %{ruleset: rs, contract: contract}
        end,
        fun: fn %{ruleset: rs, contract: c} -> RuleMatch.prepare(rs, c) end,
        verify: fn {:ok, %{ranked: ranked}} -> 250 = length(ranked) end
      },
      %{
        id: "import/decode_prepare_native_100",
        suite: :import,
        name: "decode_prepare_native_100",
        description: "Full safe decode + prepare on 100 native rules",
        tags: [:core, :import],
        setup: fn -> %{json: Fixtures.decision_json(:native, 100), contract: contract} end,
        fun: fn %{json: json, contract: c} ->
          {:ok, rs} = Ruleset.from_json(json, mode: :safe, contract: c)
          RuleMatch.prepare(rs, c)
        end,
        verify: fn {:ok, %{ranked: ranked}} -> 100 = length(ranked) end
      },
      %{
        id: "import/decode_prepare_strict_100",
        suite: :import,
        name: "decode_prepare_strict_100",
        description: "Full safe decode + prepare on 100 Predicated v1 rules",
        tags: [:core, :import, :predicated],
        setup: fn -> %{json: Fixtures.decision_json(:strict, 100), contract: contract} end,
        fun: fn %{json: json, contract: c} ->
          {:ok, rs} = Ruleset.from_json(json, mode: :safe, contract: c)
          RuleMatch.prepare(rs, c)
        end,
        verify: fn {:ok, %{ranked: ranked}} -> 100 = length(ranked) end
      },
      %{
        id: "import/decode_prepare_formula_100",
        suite: :import,
        name: "decode_prepare_formula_100",
        description: "Full safe decode + prepare on 100 Predicated v2 formula rules",
        tags: [:core, :import, :predicated],
        setup: fn -> %{json: Fixtures.decision_json(:formula, 100), contract: contract} end,
        fun: fn %{json: json, contract: c} ->
          {:ok, rs} = Ruleset.from_json(json, mode: :safe, contract: c)
          RuleMatch.prepare(rs, c)
        end,
        verify: fn {:ok, %{ranked: ranked}} -> 100 = length(ranked) end
      },
      %{
        id: "import/decode_prepare_roster_1000",
        suite: :import,
        name: "decode_prepare_roster_1000",
        description: "Full safe decode + prepare with 1,000-member roster + 100 rules",
        tags: [:core, :import, :roster],
        setup: fn ->
          f = Fixtures.op_roster_fixture(1_000, 100)
          %{json: f.doc_json, contract: f.contract}
        end,
        fun: fn %{json: json, contract: c} ->
          {:ok, rs} = Ruleset.from_json(json, mode: :safe, contract: c)
          RuleMatch.prepare(rs, c)
        end,
        verify: fn {:ok, %{ranked: ranked}} -> 100 = length(ranked) end
      },
      %{
        id: "import/trusted_from_json_250",
        suite: :import,
        name: "trusted_from_json_250",
        description: "Trusted format 1 Ruleset.from_json/1 on 250 rules + 200 roster cells",
        tags: [:core, :import, :legacy],
        setup: fn -> Fixtures.legacy_ruleset_fixture(250) end,
        fun: fn %{json: json} -> Ruleset.from_json(json) end,
        verify: fn {:ok, %Ruleset{rules: rules}} -> 250 = length(rules) end
      },
      %{
        id: "import/to_json_pretty_250",
        suite: :import,
        name: "to_json_pretty_250",
        description: "Ruleset.to_json/1 pretty export on 250 rules + 200 roster cells",
        tags: [:core, :import],
        setup: fn -> Fixtures.legacy_ruleset_fixture(250) end,
        fun: fn %{ruleset: rs} -> Ruleset.to_json(rs) end,
        verify: fn json -> true = is_binary(json) and byte_size(json) > 1_000 end
      },
      %{
        id: "import/seal_readings_250",
        suite: :import,
        name: "seal_readings_250",
        description: "Ruleset.seal_readings/1 hashing 250 rules with rosters",
        tags: [:core, :import],
        setup: fn -> Fixtures.legacy_ruleset_fixture(250) end,
        fun: fn %{ruleset: rs} -> Ruleset.seal_readings(rs) end,
        verify: fn %Ruleset{rules: rules} ->
          250 = length(rules)
          true = Enum.all?(rules, &is_binary(&1.reading_fingerprint))
        end
      },
      %{
        id: "import/decode_prepare_native_5000",
        suite: :import,
        name: "decode_prepare_native_5000",
        description: "Max-scale safe decode + prepare on 5,000 native rules",
        tags: [:scale, :import],
        setup: fn -> %{json: Fixtures.decision_json(:native, 5_000), contract: contract} end,
        fun: fn %{json: json, contract: c} ->
          {:ok, rs} = Ruleset.from_json(json, mode: :safe, contract: c)
          RuleMatch.prepare(rs, c)
        end,
        verify: fn {:ok, %{ranked: ranked}} -> 5_000 = length(ranked) end
      }
    ]
  end

  # ---------------------------------------------------------------------------
  # Suite 2: Format 2 Pure Decision Evaluation (Hot Path)
  # ---------------------------------------------------------------------------

  defp by_suite(:evaluate) do
    contract = Fixtures.decision_contract()
    cand = Fixtures.decision_candidate()

    [
      %{
        id: "evaluate/candidate_ingest_strings",
        suite: :evaluate,
        name: "candidate_ingest_strings",
        description:
          "1-rule plan isolating 20-field nested candidate validation + normalization (string keys)",
        tags: [:core, :evaluate],
        setup: fn -> Fixtures.candidate_ingestion_fixture() end,
        fun: fn %{plan: plan, candidate_strings: c} -> RuleMatch.evaluate(plan, c) end,
        verify: fn {:ok, %{status: :matched, winner_id: "match_one"}} -> :ok end
      },
      %{
        id: "evaluate/candidate_ingest_atoms",
        suite: :evaluate,
        name: "candidate_ingest_atoms",
        description:
          "1-rule plan isolating 20-field nested candidate stringify + normalization (atom keys)",
        tags: [:core, :evaluate],
        setup: fn -> Fixtures.candidate_ingestion_fixture() end,
        fun: fn %{plan: plan, candidate_atoms: c} -> RuleMatch.evaluate(plan, c) end,
        verify: fn {:ok, %{status: :matched, winner_id: "match_one"}} -> :ok end
      },
      %{
        id: "evaluate/best_early_hit_500",
        suite: :evaluate,
        name: "best_early_hit_500",
        description: "strategy=best matching rank #1 of 500 rules (short-circuit)",
        tags: [:core, :evaluate],
        setup: fn -> Fixtures.selectivity_fixture(500, strategy: "best") end,
        fun: fn %{plan: plan} ->
          RuleMatch.evaluate(plan, %{"tier" => "enterprise", "bucket" => "bucket_1"})
        end,
        verify: fn {:ok, %{status: :matched, winner_id: "rule_1", skipped_ids: skipped}} ->
          499 = length(skipped)
        end
      },
      %{
        id: "evaluate/best_late_hit_500",
        suite: :evaluate,
        name: "best_late_hit_500",
        description: "strategy=best matching rank #490 of 500 rules",
        tags: [:core, :evaluate],
        setup: fn -> Fixtures.selectivity_fixture(500, strategy: "best") end,
        fun: fn %{plan: plan} ->
          RuleMatch.evaluate(plan, %{"tier" => "enterprise", "bucket" => "bucket_490"})
        end,
        verify: fn {:ok, %{status: :matched, winner_id: "rule_490", skipped_ids: skipped}} ->
          10 = length(skipped)
        end
      },
      %{
        id: "evaluate/best_no_match_500",
        suite: :evaluate,
        name: "best_no_match_500",
        description: "strategy=best scanning all 500 rules with no match",
        tags: [:core, :evaluate],
        setup: fn -> Fixtures.selectivity_fixture(500, strategy: "best") end,
        fun: fn %{plan: plan} ->
          RuleMatch.evaluate(plan, %{"tier" => "enterprise", "bucket" => "none"})
        end,
        verify: fn {:ok, %{status: :no_match, selected_ids: []}} -> :ok end
      },
      %{
        id: "evaluate/best_diagnostics_500",
        suite: :evaluate,
        name: "best_diagnostics_500",
        description: "strategy=best with diagnostics: true across 500 rules",
        tags: [:core, :evaluate],
        setup: fn -> Fixtures.selectivity_fixture(500, strategy: "best") end,
        fun: fn %{plan: plan} ->
          RuleMatch.evaluate(plan, %{"tier" => "enterprise", "bucket" => "bucket_1"},
            diagnostics: true
          )
        end,
        verify: fn {:ok, %{status: :matched, winner_id: "rule_1", skipped_ids: []}} -> :ok end
      },
      %{
        id: "evaluate/all_sparse_5pct_500",
        suite: :evaluate,
        name: "all_sparse_5pct_500",
        description: "strategy=all on 500 rules with 5% match rate (25 matches)",
        tags: [:core, :evaluate],
        setup: fn -> Fixtures.selectivity_fixture(500, strategy: "all", match_every: 20) end,
        fun: fn %{plan: plan} ->
          RuleMatch.evaluate(plan, %{"tier" => "enterprise", "bucket" => "none", "score" => 75})
        end,
        verify: fn {:ok, %{status: :matched, selected_ids: ids}} -> 25 = length(ids) end
      },
      %{
        id: "evaluate/all_stop_processing_500",
        suite: :evaluate,
        name: "all_stop_processing_500",
        description: "strategy=all stopping early at rank #25 of 500 via stop_processing",
        tags: [:core, :evaluate],
        setup: fn ->
          Fixtures.selectivity_fixture(500, strategy: "all", stop_at: 25, match_every: 5)
        end,
        fun: fn %{plan: plan} ->
          RuleMatch.evaluate(plan, %{"tier" => "enterprise", "bucket" => "none", "score" => 75})
        end,
        verify: fn {:ok, %{status: :matched, selected_ids: ids, skipped_ids: skipped}} ->
          5 = length(ids)
          475 = length(skipped)
        end
      },
      %{
        id: "evaluate/all_dense_native_500",
        suite: :evaluate,
        name: "all_dense_native_500",
        description: "strategy=all, 500 matching native rules, explain: false",
        tags: [:core, :evaluate],
        setup: fn ->
          {_rs, plan} = Fixtures.prepare_json!(Fixtures.decision_json(:native, 500), contract)
          %{plan: plan}
        end,
        fun: fn %{plan: plan} -> RuleMatch.evaluate(plan, cand, explain: false) end,
        verify: fn {:ok, %{selected_ids: ids, explanations: nil}} -> 500 = length(ids) end
      },
      %{
        id: "evaluate/all_dense_native_500_explain",
        suite: :evaluate,
        name: "all_dense_native_500_explain",
        description: "strategy=all, 500 matching native rules, explain: true",
        tags: [:core, :evaluate],
        setup: fn ->
          {_rs, plan} = Fixtures.prepare_json!(Fixtures.decision_json(:native, 500), contract)
          %{plan: plan}
        end,
        fun: fn %{plan: plan} -> RuleMatch.evaluate(plan, cand, explain: true) end,
        verify: fn {:ok, %{selected_ids: ids, explanations: exps}} ->
          500 = length(ids)
          500 = length(exps)
        end
      },
      %{
        id: "evaluate/all_dense_strict_500",
        suite: :evaluate,
        name: "all_dense_strict_500",
        description: "strategy=all, 500 matching Predicated v1 rules, explain: false",
        tags: [:core, :evaluate, :predicated],
        setup: fn ->
          {_rs, plan} = Fixtures.prepare_json!(Fixtures.decision_json(:strict, 500), contract)
          %{plan: plan}
        end,
        fun: fn %{plan: plan} -> RuleMatch.evaluate(plan, cand, explain: false) end,
        verify: fn {:ok, %{selected_ids: ids}} -> 500 = length(ids) end
      },
      %{
        id: "evaluate/all_dense_formula_500",
        suite: :evaluate,
        name: "all_dense_formula_500",
        description: "strategy=all, 500 matching Predicated v2 formula rules, explain: false",
        tags: [:core, :evaluate, :predicated],
        setup: fn ->
          {_rs, plan} = Fixtures.prepare_json!(Fixtures.decision_json(:formula, 500), contract)
          %{plan: plan}
        end,
        fun: fn %{plan: plan} -> RuleMatch.evaluate(plan, cand, explain: false) end,
        verify: fn {:ok, %{selected_ids: ids, outcome: out}} ->
          500 = length(ids)
          %{"total" => "0.30"} = hd(out)
        end
      },
      %{
        id: "evaluate/scale_native_5000",
        suite: :evaluate,
        name: "scale_native_5000",
        description: "Max-scale 5,000 matching native rules (bench/decisions.exs parity)",
        tags: [:scale, :evaluate],
        setup: fn ->
          {_rs, plan} = Fixtures.prepare_json!(Fixtures.decision_json(:native, 5_000), contract)
          %{plan: plan}
        end,
        fun: fn %{plan: plan} -> RuleMatch.evaluate(plan, cand, explain: false) end,
        verify: fn {:ok, %{selected_ids: ids}} -> 5_000 = length(ids) end
      },
      %{
        id: "evaluate/scale_formula_5000",
        suite: :evaluate,
        name: "scale_formula_5000",
        description:
          "Max-scale 5,000 matching Predicated v2 formula rules (bench/decisions.exs parity)",
        tags: [:scale, :evaluate, :predicated],
        setup: fn ->
          {_rs, plan} = Fixtures.prepare_json!(Fixtures.decision_json(:formula, 5_000), contract)
          %{plan: plan}
        end,
        fun: fn %{plan: plan} -> RuleMatch.evaluate(plan, cand, explain: false) end,
        verify: fn {:ok, %{selected_ids: ids, outcome: out}} ->
          5_000 = length(ids)
          %{"total" => "0.30"} = hd(out)
        end
      }
    ]
  end

  # ---------------------------------------------------------------------------
  # Suite 3: Condition, Comparison, Roster & Formula Operator Microbenchmarks
  # ---------------------------------------------------------------------------

  defp by_suite(:operators) do
    [
      %{
        id: "operators/string_eq_in_200",
        suite: :operators,
        name: "string_eq_in_200",
        description: "200 rules: case-insensitive eq, neq, in(25), not_in(10)",
        tags: [:core, :operators],
        setup: fn -> Fixtures.op_string_membership_fixture(200) end,
        fun: fn %{plan: plan, candidate: c} -> RuleMatch.evaluate(plan, c) end,
        verify: fn {:ok, %{selected_ids: ids}}, %{expected_count: n} -> ^n = length(ids) end
      },
      %{
        id: "operators/string_matching_200",
        suite: :operators,
        name: "string_matching_200",
        description: "200 rules: starts_with, ends_with, contains (case-insensitive)",
        tags: [:core, :operators],
        setup: fn -> Fixtures.op_string_matching_fixture(200) end,
        fun: fn %{plan: plan, candidate: c} -> RuleMatch.evaluate(plan, c) end,
        verify: fn {:ok, %{selected_ids: ids}}, %{expected_count: n} -> ^n = length(ids) end
      },
      %{
        id: "operators/decimal_ordered_200",
        suite: :operators,
        name: "decimal_ordered_200",
        description: "200 rules: gte, lt, between on :decimal strings + integer between",
        tags: [:core, :operators],
        setup: fn -> Fixtures.op_decimal_ordered_fixture(200) end,
        fun: fn %{plan: plan, candidate: c} -> RuleMatch.evaluate(plan, c) end,
        verify: fn {:ok, %{selected_ids: ids}}, %{expected_count: n} -> ^n = length(ids) end
      },
      %{
        id: "operators/temporal_and_overlaps_200",
        suite: :operators,
        name: "temporal_and_overlaps_200",
        description: "200 rules: date between, ISO timestamp compare, interval overlaps",
        tags: [:core, :operators],
        setup: fn -> Fixtures.op_temporal_fixture(200) end,
        fun: fn %{plan: plan, candidate: c} -> RuleMatch.evaluate(plan, c) end,
        verify: fn {:ok, %{selected_ids: ids}}, %{expected_count: n} -> ^n = length(ids) end
      },
      %{
        id: "operators/collections_and_fields_200",
        suite: :operators,
        name: "collections_and_fields_200",
        description:
          "200 rules: has/has_any/has_all, length, compare_fields, approx, is_null, missing",
        tags: [:core, :operators],
        setup: fn -> Fixtures.op_collections_and_fields_fixture(200) end,
        fun: fn %{plan: plan, candidate: c} -> RuleMatch.evaluate(plan, c) end,
        verify: fn {:ok, %{selected_ids: ids}}, %{expected_count: n} -> ^n = length(ids) end
      },
      %{
        id: "operators/compound_trees_200",
        suite: :operators,
        name: "compound_trees_200",
        description: "200 rules: nested all/any/none/not boolean trees",
        tags: [:core, :operators],
        setup: fn -> Fixtures.op_compound_trees_fixture(200) end,
        fun: fn %{plan: plan, candidate: c} -> RuleMatch.evaluate(plan, c) end,
        verify: fn {:ok, %{selected_ids: ids}}, %{expected_count: n} -> ^n = length(ids) end
      },
      %{
        id: "operators/roster_lookup_hit_100",
        suite: :operators,
        name: "roster_lookup_hit_100",
        description: "100 rules checking 1,000-member date-bounded roster (wildcard hit)",
        tags: [:core, :operators, :roster],
        setup: fn -> Fixtures.op_roster_fixture(1_000, 100) end,
        fun: fn %{plan: plan, candidate_hit: c} -> RuleMatch.evaluate(plan, c) end,
        verify: fn {:ok, %{selected_ids: ids}}, %{expected_count: n} -> ^n = length(ids) end
      },
      %{
        id: "operators/roster_lookup_miss_100",
        suite: :operators,
        name: "roster_lookup_miss_100",
        description: "100 rules checking 1,000-member date-bounded roster (miss)",
        tags: [:core, :operators, :roster],
        setup: fn -> Fixtures.op_roster_fixture(1_000, 100) end,
        fun: fn %{plan: plan, candidate_miss: c} -> RuleMatch.evaluate(plan, c) end,
        verify: fn {:ok, %{status: :no_match, selected_ids: []}} -> :ok end
      },
      %{
        id: "operators/predicated_v1_compound_200",
        suite: :operators,
        name: "predicated_v1_compound_200",
        description: "200 rules: 4-clause Predicated v1 boolean expression",
        tags: [:core, :operators, :predicated],
        setup: fn -> Fixtures.op_predicated_v1_fixture(200) end,
        fun: fn %{plan: plan, candidate: c} -> RuleMatch.evaluate(plan, c) end,
        verify: fn {:ok, %{selected_ids: ids}}, %{expected_count: n} -> ^n = length(ids) end
      },
      %{
        id: "operators/derived_dag_and_formulas_100",
        suite: :operators,
        name: "derived_dag_and_formulas_100",
        description: "5-level derived DAG + 100 rules with 2 Decimal $formula outcomes each",
        tags: [:core, :operators, :predicated],
        setup: fn -> Fixtures.op_derived_formulas_fixture(100) end,
        fun: fn %{plan: plan, candidate: c} -> RuleMatch.evaluate(plan, c) end,
        verify: fn {:ok, %{selected_ids: ids, outcome: [first | _]}}, %{expected_count: n} ->
          ^n = length(ids)
          true = is_binary(first["final_total"]) and is_binary(first["tax_portion"])
        end
      }
    ]
  end

  # ---------------------------------------------------------------------------
  # Suite 4: Format 2 Outcome Composition
  # ---------------------------------------------------------------------------

  defp by_suite(:composition) do
    [
      %{
        id: "composition/collect_250",
        suite: :composition,
        name: "collect_250",
        description: "Collect composition across 250 selected rows",
        tags: [:core, :composition],
        setup: fn -> Fixtures.composition_fixture(:collect, 250) end,
        fun: fn %{plan: plan, candidate: c} -> RuleMatch.evaluate(plan, c) end,
        verify: fn {:ok, %{outcome: out}}, %{expected_count: n} -> ^n = length(out) end
      },
      %{
        id: "composition/merge_250",
        suite: :composition,
        name: "merge_250",
        description: "Merge composition across 250 selected rows with overlapping keys",
        tags: [:core, :composition],
        setup: fn -> Fixtures.composition_fixture(:merge, 250) end,
        fun: fn %{plan: plan, candidate: c} -> RuleMatch.evaluate(plan, c) end,
        verify: fn {:ok, %{outcome: %{"shared" => "v_1"} = out}} ->
          true = map_size(out) == 271
        end
      },
      %{
        id: "composition/aggregate_decimal_250",
        suite: :composition,
        name: "aggregate_decimal_250",
        description:
          "Aggregate composition (Decimal sum, max, average w/ rounding, count) on 250 rows",
        tags: [:core, :composition, :predicated],
        setup: fn -> Fixtures.composition_fixture(:aggregate_decimal, 250) end,
        fun: fn %{plan: plan, candidate: c} -> RuleMatch.evaluate(plan, c) end,
        verify: fn {:ok, %{outcome: %{"hits" => 250, "avg_price" => "10.3000"}}} -> :ok end
      },
      %{
        id: "composition/aggregate_collections_250",
        suite: :composition,
        name: "aggregate_collections_250",
        description: "Aggregate composition (unique, append, all, any, first, last) on 250 rows",
        tags: [:core, :composition],
        setup: fn -> Fixtures.composition_fixture(:aggregate_collections, 250) end,
        fun: fn %{plan: plan, candidate: c} -> RuleMatch.evaluate(plan, c) end,
        verify: fn {:ok,
                    %{
                      outcome: %{
                        "approved" => true,
                        "flagged" => true,
                        "tags" => tags,
                        "all_tags" => all
                      }
                    }} ->
          31 = length(tags)
          250 = length(all)
        end
      },
      %{
        id: "composition/custom_reducer_250",
        suite: :composition,
        name: "custom_reducer_250",
        description: "Custom host reducer + JSON validation on 250 selected rows",
        tags: [:core, :composition],
        setup: fn -> Fixtures.composition_fixture(:custom, 250) end,
        fun: fn %{plan: plan, candidate: c} -> RuleMatch.evaluate(plan, c) end,
        verify: fn {:ok, %{outcome: %{"count" => 250, "winner" => "cu_1"}}} -> :ok end
      }
    ]
  end

  # ---------------------------------------------------------------------------
  # Suite 5: Format 1 Trusted Legacy Engine & Batch Selection
  # ---------------------------------------------------------------------------

  defp by_suite(:legacy) do
    [
      %{
        id: "legacy/match_250",
        suite: :legacy,
        name: "match_250",
        description: "RuleMatch.match/3 on 250 format 1 rules with normalization + rosters",
        tags: [:core, :legacy],
        setup: fn -> Fixtures.legacy_ruleset_fixture(250) end,
        fun: fn %{ruleset: rs, candidate: c} -> RuleMatch.match(rs, c) end,
        verify: fn {:ok, matches} -> true = length(matches) > 0 end
      },
      %{
        id: "legacy/decide_250",
        suite: :legacy,
        name: "decide_250",
        description: "RuleMatch.decide/3 on 250 format 1 rules with alternatives + explanations",
        tags: [:core, :legacy],
        setup: fn -> Fixtures.legacy_ruleset_fixture(250) end,
        fun: fn %{ruleset: rs, candidate: c} -> RuleMatch.decide(rs, c) end,
        verify: fn {:ok, %{rule_id: id, alternatives: alts}} ->
          true = is_binary(id) and is_list(alts)
        end
      },
      %{
        id: "legacy/select_hypertension_cleveland",
        suite: :legacy,
        name: "select_hypertension_cleveland",
        description:
          "RuleMatch.select/3 on 303 real cleveland.csv candidates vs hypertension_rules.json",
        tags: [:core, :legacy],
        setup: fn -> Fixtures.hypertension_batch_fixture() end,
        fun: fn %{ruleset: rs, candidates: cands} -> RuleMatch.select(rs, cands) end,
        verify: fn selected, %{count: n} -> ^n = length(selected) end
      },
      %{
        id: "legacy/regex_compiled_200",
        suite: :legacy,
        name: "regex_compiled_200",
        description: "RuleMatch.match/3 on 200 rules with precompiled %Regex{}",
        tags: [:core, :legacy],
        setup: fn -> Fixtures.legacy_regex_fixture(:compiled, 200) end,
        fun: fn %{rules: rules, candidate: c} -> RuleMatch.match(rules, c) end,
        verify: fn {:ok, matches}, %{count: n} -> ^n = length(matches) end
      },
      %{
        id: "legacy/regex_string_200",
        suite: :legacy,
        name: "regex_string_200",
        description: "RuleMatch.match/3 on 200 rules with string regex (recompiled per eval)",
        tags: [:core, :legacy],
        setup: fn -> Fixtures.legacy_regex_fixture(:string, 200) end,
        fun: fn %{rules: rules, candidate: c} -> RuleMatch.match(rules, c) end,
        verify: fn {:ok, matches}, %{count: n} -> ^n = length(matches) end
      }
    ]
  end

  # ---------------------------------------------------------------------------
  # Suite 6: Concurrent Throughput on Shared Immutable Plan
  # ---------------------------------------------------------------------------

  defp by_suite(:concurrency) do
    [
      %{
        id: "concurrency/best_early_hit_500_parallel",
        suite: :concurrency,
        name: "best_early_hit_500_parallel",
        description:
          "Parallel RuleMatch.evaluate/3 across all BEAM schedulers (best early hit, 500 rules)",
        mode: :concurrent,
        tags: [:core, :concurrency],
        setup: fn -> Fixtures.selectivity_fixture(500, strategy: "best") end,
        fun: fn %{plan: plan} ->
          RuleMatch.evaluate(plan, %{"tier" => "enterprise", "bucket" => "bucket_1"})
        end,
        verify: fn {:ok, %{status: :matched, winner_id: "rule_1"}} -> :ok end
      },
      %{
        id: "concurrency/all_sparse_5pct_500_parallel",
        suite: :concurrency,
        name: "all_sparse_5pct_500_parallel",
        description:
          "Parallel RuleMatch.evaluate/3 across all BEAM schedulers (all sparse 5%, 500 rules)",
        mode: :concurrent,
        tags: [:core, :concurrency],
        setup: fn -> Fixtures.selectivity_fixture(500, strategy: "all", match_every: 20) end,
        fun: fn %{plan: plan} ->
          RuleMatch.evaluate(plan, %{"tier" => "enterprise", "bucket" => "none", "score" => 75})
        end,
        verify: fn {:ok, %{status: :matched, selected_ids: ids}} -> 25 = length(ids) end
      }
    ]
  end
end
