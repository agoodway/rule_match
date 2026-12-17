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
    compiled = entry.compiled
    remaining = if compiled == [], do: budget - 1, else: budget

    case StrictCondition.evaluate(compiled, context, entry.index, remaining) do
      {:ok, passed, conditions, left} ->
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

      {:error, _} = error ->
        error
    end
  end

  defp stop?(%{strategy: :best, diagnostics: diagnostics}, _), do: not diagnostics
  defp stop?(%{strategy: :all}, rule), do: rule.stop_processing

  defp result(%{rule: rule, specificity: specificity, score: score}) do
    %{
      rule_id: rule.id,
      priority: rule.priority,
      specificity: specificity,
      score: score,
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

    if plan.ruleset.formulas do
      decision_with_formulas(plan, candidate, selected, others, skipped, explanations)
    else
      decision_static(plan, selected, others, skipped, explanations)
    end
  end

  defp decision_static(plan, selected, others, skipped, explanations) do
    with {:ok, outcome} <- compose(plan, selected) do
      ids = Enum.map(selected, & &1.rule_id)

      {:ok,
       %Decision{
         status: if(selected == [], do: :no_match, else: :matched),
         matches: if(others == [], do: selected, else: selected ++ others),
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

  defp decision_with_formulas(plan, candidate, selected, others, skipped, explanations) do
    with {:ok, raw_selected} <- Derived.outcomes(plan, selected, candidate),
         encoded_selected = encode_rows(raw_selected),
         :ok <- validate_encoded_selected(plan, encoded_selected),
         {:ok, outcome} <- compose_formulas(plan, raw_selected, encoded_selected) do
      ids = Enum.map(encoded_selected, & &1.rule_id)

      others =
        if others == [] do
          []
        else
          formula_outcomes = plan.ruleset.programs.outcomes

          Enum.map(others, fn match ->
            if Map.has_key?(formula_outcomes, match.rule_id),
              do: Map.delete(match, :outcome),
              else: match
          end)
        end

      {:ok,
       %Decision{
         status: if(encoded_selected == [], do: :no_match, else: :matched),
         matches: if(others == [], do: encoded_selected, else: encoded_selected ++ others),
         selected: encoded_selected,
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
  defp validate_encoded_selected(plan, encoded_selected) do
    rows = Enum.map(encoded_selected, & &1.outcome)
    SafeDocument.validate(rows, plan.contract.limits)
  end

  defp compose_formulas(_plan, [], []), do: {:ok, nil}

  defp compose_formulas(%{ruleset: %{strategy: :best}}, _raw, [winner]),
    do: {:ok, winner.outcome}

  defp compose_formulas(%{ruleset: %{composition: comp}} = plan, raw_selected, encoded_selected) do
    case comp do
      nil ->
        {:ok, Enum.map(encoded_selected, & &1.outcome)}

      %{"mode" => "collect"} ->
        {:ok, Enum.map(encoded_selected, & &1.outcome)}

      %{"mode" => "merge"} ->
        Composition.compose_validated(comp, encoded_selected, plan.contract.reducers)

      _ ->
        with {:ok, raw_outcome} <-
               Composition.compose_validated(comp, raw_selected, plan.contract.reducers) do
          {:ok, Plan.encode(raw_outcome)}
        end
    end
  end

  defp compose(_, []), do: {:ok, nil}
  defp compose(%{ruleset: %{strategy: :best}}, [winner]), do: {:ok, winner.outcome}

  defp compose(plan, selected) do
    Composition.compose_validated(plan.ruleset.composition, selected, plan.contract.reducers)
  end

  defp encode_rows(rows) do
    Enum.map(rows, fn
      %{outcome: data} = row -> %{row | outcome: Plan.encode(data)}
      row -> row
    end)
  end
end
