defmodule RuleMatch.RoutingTest do
  use ExUnit.Case, async: true

  alias RuleMatch.{DecisionDiff, Ruleset}

  @fixture Path.join(__DIR__, "fixtures/ticket_routing.json")
  @ticket %{"tier" => "enterprise", "category" => "billing"}

  defp decide(doc, candidate \\ @ticket) do
    assert {:ok, ruleset} = Ruleset.from_json(JSON.encode!(doc), mode: :safe, contract: %{})
    assert {:ok, plan} = RuleMatch.prepare(ruleset, %{})
    assert {:ok, decision} = RuleMatch.evaluate(plan, candidate, diagnostics: true, explain: true)
    decision
  end

  setup do
    %{doc: @fixture |> File.read!() |> JSON.decode!()}
  end

  test "format 1 and ranked collect agree on the two routing matches", %{doc: doc} do
    best = decide(doc)

    assert :ok =
             DecisionDiff.check(best, %{
               status: :matched,
               winner_id: "billing",
               selected_ids: ["billing"],
               outcome: %{"queue" => "billing"},
               explanation_codes: [:matched, :matched]
             })

    all = decide(Map.merge(doc, %{"format" => 2, "strategy" => "all"}))
    assert best.matches == all.matches
    assert Enum.map(all.matches, & &1.score) == [[10, 2], [10, 1]]
    assert all.selected_ids == ["billing", "enterprise"]
    assert all.outcome == [%{"queue" => "billing"}, %{"queue" => "general"}]

    assert %{status: :no_match, matches: [], outcome: nil} =
             decide(doc, %{@ticket | "tier" => "free"})
  end

  test "removing the category check changes the winner even with identical queues", %{doc: doc} do
    for queue <- ["billing", "general"] do
      baseline = put_in(doc, ["rules", Access.at(1), "outcome", "queue"], queue)
      draft = update_in(baseline, ["rules", Access.at(1), "conditions"], &Enum.take(&1, 1))
      before = decide(baseline)
      proposed = decide(draft)
      assert proposed.outcome == %{"queue" => "general"}
      assert Enum.map(proposed.matches, & &1.score) == [[10, 1], [10, 1]]
      changes = DecisionDiff.compare(before, proposed)
      assert %{field: :winner_id, expected: "billing", actual: "enterprise"} in changes
      assert Enum.any?(changes, &(&1.field == :outcome)) == (queue == "billing")
    end
  end
end
