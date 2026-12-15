defmodule RuleMatch.Evaluator do
  @moduledoc false

  alias RuleMatch.{Composition, Decision, Derived, Plan, SafeDocument, StrictCondition}

  def evaluate(plan, candidate, opts) do
    context = %{
      candidate: candidate,
      inputs: plan.contract.inputs,
      predicates: plan.contract.predicates,
      rosters: plan.ruleset.rosters,
      strategy: plan.ruleset.strategy,
      explain: Keyword.get(opts, :explain, false),
      diagnostics: Keyword.get(opts, :diagnostics, false),
      expression_budget: plan.expression_budget
    }

    with {:ok, matches, skipped, explanations} <-
           visit(plan.ranked, context, plan.native_budget, [], []) do
      decision(plan, candidate, matches, skipped, explanations)
    end
  end

  defp visit([], context, _, matches, traces), do: finish(matches, traces, [], context)

  defp visit([entry | rest], context, budget, matches, traces) do
    rule = entry.rule
    pointer = "/rules/#{entry.index}/conditions"
    remaining = if rule.conditions == [], do: budget - 1, else: budget

    with {:ok, passed, conditions, left} <-
           StrictCondition.evaluate(rule.conditions, context, pointer, remaining) do
      traces =
        if context.explain do
          code = if passed, do: :matched, else: :not_matched
          [%{rule_id: rule.id, code: code, conditions: conditions} | traces]
        else
          traces
        end

      matches = if passed, do: [result(entry) | matches], else: matches

      if passed and stop?(context, rule) do
        finish(matches, traces, rest, context)
      else
        visit(rest, context, left, matches, traces)
      end
    end
  end

  defp stop?(%{strategy: :best, diagnostics: diagnostics}, _), do: not diagnostics
  defp stop?(%{strategy: :all}, rule), do: rule.stop_processing

  defp result(%{rule: rule, specificity: specificity}) do
    %{
      rule_id: rule.id,
      priority: rule.priority,
      specificity: specificity,
      score: [rule.priority, specificity],
      outcome: rule.outcome
    }
  end

  defp finish(matches, traces, rest, context) do
    skipped = Enum.map(rest, & &1.rule.id)

    explanations =
      if context.explain do
        Enum.reverse(traces, Enum.map(skipped, &%{rule_id: &1, code: :skipped}))
      end

    {:ok, Enum.reverse(matches), skipped, explanations}
  end

  defp decision(plan, candidate, matches, skipped, explanations) do
    {selected, others} =
      case plan.ruleset.strategy do
        :best -> Enum.split(matches, 1)
        :all -> {matches, []}
      end

    with {:ok, selected} <- Derived.outcomes(plan, selected, candidate),
         :ok <- validate_selected(plan, selected),
         {:ok, outcome} <- compose(plan, selected) do
      ids = Enum.map(selected, & &1.rule_id)

      others =
        Enum.map(others, fn match ->
          if Map.has_key?(plan.ruleset.programs.outcomes, match.rule_id),
            do: Map.delete(match, :outcome),
            else: match
        end)

      {:ok,
       %Decision{
         status: if(selected == [], do: :no_match, else: :matched),
         matches: selected ++ others,
         selected: selected,
         selected_ids: ids,
         winner_id: if(plan.ruleset.strategy == :best, do: List.first(ids)),
         outcome: outcome,
         skipped_ids: skipped,
         explanations: explanations,
         fingerprint: plan.fingerprint
       }}
    end
  end

  # Formula outputs can amplify a small input across many rows. Check the
  # retained values before a merge, aggregate or custom reducer hides them.
  defp validate_selected(%{ruleset: %{formulas: true}} = plan, selected) do
    rows = Enum.map(selected, &Plan.encode(&1.outcome))
    SafeDocument.validate(rows, plan.contract.limits)
  end

  defp validate_selected(_, _), do: :ok

  defp compose(_, []), do: {:ok, nil}
  defp compose(%{ruleset: %{strategy: :best}}, [winner]), do: {:ok, winner.outcome}

  defp compose(plan, selected) do
    Composition.compose(plan.ruleset.composition, selected, plan.contract.reducers)
  end
end
