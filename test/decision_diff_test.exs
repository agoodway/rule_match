defmodule RuleMatch.DecisionDiffTest do
  use ExUnit.Case, async: true

  alias RuleMatch.DecisionDiff

  @base %{
    status: :matched,
    winner_id: "a",
    selected_ids: ["a", "b"],
    skipped_ids: ["c"],
    outcome: %{"queue" => "general"},
    explanations: [%{rule_id: "a", code: :passed}, %{rule_id: "b", code: :passed}]
  }

  test "winner changes count even when composed outcomes agree" do
    assert [%{field: :winner_id, expected: "a", actual: "b"}] =
             DecisionDiff.compare(@base, %{@base | winner_id: "b"})

    assert [] = DecisionDiff.compare(@base, Map.put(@base, :fingerprint, "changed"))
  end

  test "partial assertions report ordered mismatches and reject unknown fields" do
    assert :ok =
             DecisionDiff.check(@base, %{
               selected_ids: ["a", "b"],
               explanation_codes: [:passed, :passed]
             })

    assert {:error, mismatches} =
             DecisionDiff.check(@base, %{
               status: :no_match,
               winner_id: nil,
               selected_ids: ["b", "a"],
               skipped_ids: [],
               outcome: nil,
               explanation_codes: [:failed]
             })

    assert Enum.map(mismatches, & &1.field) == [
             :status,
             :winner_id,
             :selected_ids,
             :skipped_ids,
             :outcome,
             :explanation_codes
           ]

    assert {:error, [_]} = DecisionDiff.check(@base, %{misspelled: nil})
  end

  test "missing trace data differs from a captured empty trace" do
    assert [%{field: :explanation_codes, expected: nil, actual: []}] =
             DecisionDiff.compare(%{@base | explanations: nil}, %{@base | explanations: []})
  end
end
