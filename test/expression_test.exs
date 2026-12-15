defmodule RuleMatch.ExpressionTest do
  use ExUnit.Case, async: true

  alias RuleMatch.{Expression, Ruleset}

  @contract %{inputs: %{"tier" => :string, "category" => :string}}
  @billing "tier == 'enterprise' AND category == 'billing'"
  @pointer "/rules/1/conditions/0/expression"

  defp expr(source), do: %{"op" => "expr", "expression" => source}

  defp routing do
    __DIR__
    |> Path.join("fixtures/ticket_routing.json")
    |> File.read!()
    |> JSON.decode!()
    |> Map.merge(%{"format" => 2, "strategy" => "best"})
  end

  defp replace_billing(conditions) do
    put_in(routing(), ["rules", Access.at(1), "conditions"], conditions)
  end

  defp import_doc(doc), do: Ruleset.from_map(doc, mode: :safe, contract: @contract)

  if Expression.available?() do
    defp plan(doc) do
      assert {:ok, ruleset} = import_doc(doc)
      assert {:ok, plan} = RuleMatch.prepare(ruleset, @contract)
      plan
    end

    defp evaluate(plan, ticket) do
      RuleMatch.evaluate(plan, ticket, explain: true, diagnostics: true)
    end

    test "strict AND and native conditions agree on order, scores, decisions and branch visits" do
      native = plan(routing())
      expression = plan(replace_billing([expr(@billing)]))

      for {candidate, skipped?} <- [
            {%{"tier" => "enterprise", "category" => "billing"}, false},
            {%{"tier" => "enterprise", "category" => "other"}, false},
            {%{"tier" => "free"}, true}
          ] do
        assert {:ok, a} = evaluate(native, candidate)
        assert {:ok, b} = evaluate(expression, candidate)
        assert a.matches == b.matches
        assert a.selected == b.selected
        assert a.outcome == b.outcome
        assert a.winner_id == b.winner_id
        assert Enum.map(a.explanations, & &1.code) == Enum.map(b.explanations, & &1.code)
        assert [%{rule_id: "billing", conditions: [_, second]}, _] = a.explanations
        assert [%{rule_id: "billing", conditions: [%{events: events}]}, _] = b.explanations
        assert second.code == :skipped == skipped?
        assert Enum.any?(events, &match?({:skipped, _, _}, &1)) == skipped?
      end
    end

    test "OR takes maximum specificity and a skipped missing operand is never evaluated" do
      source = "tier == 'enterprise' OR (" <> @billing <> ")"
      plan = plan(replace_billing([expr(source)]))
      assert {:ok, result} = evaluate(plan, %{"tier" => "enterprise"})
      assert [%{rule_id: "billing", specificity: 2}, %{rule_id: "enterprise"}] = result.matches
      assert [%{conditions: [%{events: events}]}, _] = result.explanations
      assert {:skipped, :root, _} = List.last(events)
    end

    test "strict missing operands propagate through negation instead of selecting a rule" do
      negated = %{"op" => "not", "condition" => expr(@billing)}
      plan = plan(replace_billing([negated]))

      assert {:error,
              [
                %{
                  code: :missing_field,
                  pointer: "/rules/1/conditions/0/condition/expression",
                  span: {25, 33}
                }
              ]} =
               evaluate(plan, %{"tier" => "enterprise"})
    end

    test "do not lower strict equality to native case folding or missing-field behavior" do
      native = plan(routing())
      strict = plan(replace_billing([expr(@billing)]))
      candidate = %{"tier" => "enterprise", "category" => " BILLING "}
      assert {:ok, %{winner_id: "billing"}} = evaluate(native, candidate)
      assert {:ok, %{winner_id: "enterprise"}} = evaluate(strict, candidate)
      assert {:ok, %{winner_id: "enterprise"}} = evaluate(native, %{"tier" => "enterprise"})

      assert {:error, [%{code: :missing_field, pointer: @pointer}]} =
               evaluate(strict, %{"tier" => "enterprise"})
    end

    test "the same host schema rejects wrong types before either form is evaluated" do
      for candidate <- [%{"tier" => 123}, %{"category" => nil}] do
        assert {:error, errors} = evaluate(plan(routing()), candidate)
        assert {:error, ^errors} = evaluate(plan(replace_billing([expr(@billing)])), candidate)
      end
    end

    test "compile errors report the expression's pointer and source span" do
      for {source, expected} <- [
            {"true false", :trailing_input},
            {"other == 1", :unknown_path},
            {"true > 1", :type_mismatch},
            {"typo()", :unknown_function}
          ] do
        assert {:error, [%{code: ^expected, pointer: @pointer, span: {_, _}}]} =
                 import_doc(replace_billing([expr(source)]))
      end
    end

    test "versioned source round-trips, nested expressions cannot downgrade" do
      negated = %{"op" => "not", "condition" => expr(@billing)}
      assert {:ok, ruleset} = import_doc(replace_billing([negated]))
      assert {:error, [%{code: :lossy_downgrade}]} = Ruleset.to_map(ruleset, format: 1)
      assert {:ok, encoded} = Ruleset.to_json(ruleset, format: 2)
      exported = JSON.decode!(encoded)
      node = get_in(exported, ["rules", Access.at(1), "conditions", Access.at(0), "condition"])
      assert node == Map.put(expr(@billing), "language_version", 1)
      assert {:ok, reloaded} = import_doc(exported)
      assert {:ok, recompiled} = RuleMatch.prepare(reloaded, @contract)
      assert recompiled.fingerprint == plan(replace_billing([negated])).fingerprint

      bad = Map.put(expr(@billing), "language_version", 999)
      assert {:error, [%{code: :unsupported_version}]} = import_doc(replace_billing([bad]))
    end

    test "normalization is applied once before native and strict evaluation" do
      for doc <- [routing(), replace_billing([expr(@billing)])] do
        normalized = Map.put(doc, "normalize", %{"downcase" => ["tier", "category"]})

        assert {:ok, %{winner_id: "billing"}} =
                 evaluate(plan(normalized), %{tier: " ENTERPRISE ", category: " BILLING "})
      end
    end

    test "ranked traversal has room to visit a large set of simple programs" do
      rules =
        for i <- 1..400,
            do: %{"id" => to_string(i), "conditions" => [expr("tier == 'enterprise'")]}

      prepared = plan(%{"format" => 2, "strategy" => "all", "rules" => rules})
      assert {:ok, decision} = RuleMatch.evaluate(prepared, %{"tier" => "enterprise"})
      assert length(decision.selected_ids) == 400

      assert prepared.native_budget + 400 * prepared.expression_budget <=
               prepared.contract.limits.work
    end

    test "expression budget exhaustion returns a tagged error" do
      assert {:ok, ruleset} = import_doc(replace_billing([expr(@billing)]))
      contract = Map.put(@contract, :limits, %{work: 2})
      assert {:ok, plan} = RuleMatch.prepare(ruleset, contract)

      assert {:error, [%{code: :budget_exhausted, pointer: @pointer}]} =
               evaluate(plan, %{"tier" => "enterprise"})
    end
  else
    test "native documents import without Predicated while expressions fail closed" do
      assert {:ok, _} = import_doc(routing())

      assert {:error, [%{code: :predicated_unavailable, pointer: @pointer}]} =
               import_doc(replace_billing([expr(@billing)]))
    end
  end
end
