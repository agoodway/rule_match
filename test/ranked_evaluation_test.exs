defmodule RuleMatch.RankedEvaluationTest do
  use ExUnit.Case, async: true

  alias RuleMatch.Ruleset

  @tier %{"op" => "eq", "field" => "tier", "value" => "enterprise"}
  @category %{"op" => "eq", "field" => "category", "value" => "billing"}
  @ticket %{"tier" => "enterprise", "category" => "billing"}
  @pred %{"op" => "pred", "name" => "check", "args" => []}

  defp rule(id, conditions, priority \\ 10, stop \\ false) do
    %{
      "id" => id,
      "priority" => priority,
      "conditions" => conditions,
      "outcome" => %{"queue" => id},
      "stop_processing" => stop
    }
  end

  defp prepare(rules, strategy, contract \\ %{}) do
    doc = %{"format" => 2, "name" => "routing", "strategy" => strategy, "rules" => rules}
    assert {:ok, ruleset} = Ruleset.from_map(doc, mode: :safe, contract: contract)
    assert {:ok, plan} = RuleMatch.prepare(ruleset, contract)
    plan
  end

  defp registry(fun) do
    %{predicates: %{"check" => %{version: "1", function: fun, arity: 0}}}
  end

  test "best ranks before evaluation and diagnostics retain lower matches without selecting them" do
    rules = [rule("enterprise", [@tier]), rule("billing", [@tier, @category])]
    plan = prepare(rules, "best")
    assert {:ok, result} = RuleMatch.evaluate(plan, @ticket, diagnostics: true)
    assert result.winner_id == "billing"
    assert result.selected_ids == ["billing"]
    assert result.outcome == %{"queue" => "billing"}

    assert [%{rule_id: "billing", specificity: 2}, %{rule_id: "enterprise", specificity: 1}] =
             result.matches

    assert is_nil(result.explanations)

    tie = prepare([hd(rules), rule("billing", [@tier])], "best")
    assert {:ok, %{winner_id: "enterprise"}} = RuleMatch.evaluate(tie, @ticket, [])

    assert {:ok, %{status: :no_match, selected_ids: [], outcome: nil}} =
             RuleMatch.evaluate(plan, %{}, [])
  end

  test "priority overrides specificity and OR uses its strongest child even when skipped" do
    group = %{"op" => "all", "conditions" => [@tier, @category]}
    negated = %{"op" => "not", "condition" => group}
    either = %{"op" => "any", "conditions" => [@tier, negated]}
    rules = [rule("plain", [@tier]), rule("compound", [either]), rule("urgent", [], 11)]
    assert {:ok, result} = RuleMatch.evaluate(prepare(rules, "all"), @ticket, explain: true)
    assert result.selected_ids == ["urgent", "compound", "plain"]
    assert Enum.map(result.selected, & &1.specificity) == [0, 2, 1]
    assert result.outcome == Enum.map(result.selected, & &1.outcome)
    assert [_, %{conditions: [%{children: [_, %{code: :skipped}]}]}, _] = result.explanations
  end

  test "only a matching stop halts traversal and skipped predicates are never called" do
    rules = [
      rule("danger", [@pred], 1),
      rule("false_stop", [%{"op" => "missing", "field" => "tier"}], 30, true),
      rule("first", [@tier], 20),
      rule("stop", [@category], 10, true),
      rule("other", [@tier], 5)
    ]

    contract = registry(fn _, _ -> raise "unreachable" end)
    plan = prepare(rules, "all", contract)
    assert {:ok, result} = RuleMatch.evaluate(plan, @ticket, explain: true)
    assert result.selected_ids == ["first", "stop"]
    assert result.skipped_ids == ["other", "danger"]
    assert result.outcome == [%{"queue" => "first"}, %{"queue" => "stop"}]

    assert Enum.map(result.explanations, & &1.code) ==
             [:not_matched, :matched, :matched, :skipped, :skipped]
  end

  test "errors inside negation and none abort without returning earlier matches" do
    for condition <- [
          %{"op" => "not", "condition" => @pred},
          %{"op" => "none", "conditions" => [@pred]}
        ],
        fun <- [fn _, _ -> raise "private detail" end, fn _, _ -> :not_boolean end] do
      rules = [rule("broken", [condition]), rule("first", [@tier], 20)]
      plan = prepare(rules, "all", registry(fun))

      assert {:error, [%{pointer: pointer, code: code} = error]} =
               RuleMatch.evaluate(plan, @ticket, [])

      assert pointer in ["/rules/0/conditions/0/condition", "/rules/0/conditions/0/conditions/0"]
      assert code in [:predicate_failed, :invalid_predicate_result]
      refute inspect(error) =~ "private detail"
    end
  end

  test "predicates see unchanged input exactly once with explanations enabled" do
    contract =
      registry(fn candidate, [] ->
        send(self(), {:called, candidate})
        true
      end)

    plan = prepare([rule("one", [@tier]), rule("two", [@pred])], "all", contract)

    assert {:ok, %{selected_ids: ["one", "two"]}} =
             RuleMatch.evaluate(plan, @ticket, explain: true)

    assert_received {:called, @ticket}
    refute_received {:called, _}
  end

  test "best skips lower predicates unless diagnostics request them" do
    contract = registry(fn _, _ -> raise "lower rank" end)
    plan = prepare([rule("lower", [@pred]), rule("higher", [@tier], 11)], "best", contract)

    assert {:ok, %{winner_id: "higher", skipped_ids: ["lower"]}} =
             RuleMatch.evaluate(plan, @ticket, [])

    assert {:error, [%{code: :predicate_failed}]} =
             RuleMatch.evaluate(plan, @ticket, diagnostics: true)
  end

  test "compound branches short-circuit even when tracing" do
    contract = registry(fn _, _ -> raise "unreachable" end)
    missing = %{"op" => "missing", "field" => "tier"}

    rules = [
      rule("any", [%{"op" => "any", "conditions" => [@tier, @pred]}]),
      rule("all", [%{"op" => "all", "conditions" => [missing, @pred]}]),
      rule("none", [%{"op" => "none", "conditions" => [@tier, @pred]}])
    ]

    plan = prepare(rules, "all", contract)

    for explain <- [true, false] do
      assert {:ok, %{selected_ids: ["any"]}} = RuleMatch.evaluate(plan, @ticket, explain: explain)
    end
  end

  test "ordering never chooses a rule by cross-type Erlang term ordering" do
    for condition <- [
          %{"op" => "gt", "field" => "price", "value" => 100},
          %{"op" => "between", "field" => "price", "from" => 100}
        ] do
      plan = prepare([rule("high", [condition])], "best")

      assert {:error, [%{code: :type_mismatch}]} =
               RuleMatch.evaluate(plan, %{"price" => "unknown"})

      assert {:ok, %{winner_id: "high"}} = RuleMatch.evaluate(plan, %{"price" => 150})
      assert {:ok, %{status: :no_match}} = RuleMatch.evaluate(plan, %{})
    end
  end

  test "typed decimal comparisons use numeric order and retain precision past 34 digits" do
    for {threshold, price} <- [
          {"9.00", "10.00"},
          {String.duplicate("1", 40), String.duplicate("1", 39) <> "2"}
        ] do
      condition = %{"op" => "gt", "field" => "price", "value" => threshold}
      plan = prepare([rule("high", [condition])], "best", %{inputs: %{"price" => :decimal}})
      assert {:ok, %{winner_id: "high"}} = RuleMatch.evaluate(plan, %{"price" => price})
    end
  end

  test "a work budget is shared across rules and collection scans" do
    rules = [rule("one", [@tier]), rule("two", [@category])]
    plan = prepare(rules, "all", %{limits: %{work: 1}})
    assert {:error, [%{code: :work_limit}]} = RuleMatch.evaluate(plan, @ticket, [])

    member = %{"op" => "in", "field" => "tier", "values" => ["a", "b", "c"]}
    plan = prepare([rule("scan", [member])], "all", %{limits: %{work: 2}})
    assert {:error, [%{code: :work_limit}]} = RuleMatch.evaluate(plan, @ticket, [])
  end
end
