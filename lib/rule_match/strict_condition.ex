defmodule RuleMatch.StrictCondition do
  @moduledoc false

  alias RuleMatch.{Comparison, Condition, Expression}

  # The legacy compound evaluator turns errors into false and visits every
  # branch. Only reuse its leaves, and never expose candidate values in traces.
  def evaluate(_, _, pointer, budget) when budget < 0, do: error(pointer, :work_limit)

  def evaluate(conditions, context, pointer, budget) do
    group(:all, conditions, context, pointer, budget)
  end

  defp group(op, conditions, context, pointer, budget) do
    terminal = op == :any
    initial = {not terminal, [], budget}

    conditions
    |> Stream.with_index()
    |> Enum.reduce_while(initial, fn {condition, index}, {passed, traces, remaining} ->
      if passed == terminal do
        if context.explain do
          skipped = %{op: elem(condition, 0), code: :skipped}
          {:cont, {passed, [skipped | traces], remaining}}
        else
          {:halt, {passed, traces, remaining}}
        end
      else
        case visit(condition, context, pointer <> "/" <> Integer.to_string(index), remaining) do
          {:ok, result, trace, left} ->
            traces = if context.explain, do: [trace | traces], else: traces
            {:cont, {if(op == :none, do: not result, else: result), traces, left}}

          {:error, _} = error ->
            {:halt, error}
        end
      end
    end)
    |> case do
      {:error, _} = error -> error
      {passed, traces, left} -> {:ok, passed, Enum.reverse(traces), left}
    end
  end

  defp visit(condition, context, pointer, budget) do
    remaining = budget - cost(condition, context.candidate)

    if remaining < 0 do
      error(pointer, :work_limit)
    else
      with {:ok, passed, detail, left} <- evaluate_node(condition, context, pointer, remaining) do
        trace =
          if context.explain do
            Map.merge(detail, %{
              op: elem(condition, 0),
              passed: passed,
              code: if(passed, do: :passed, else: :failed)
            })
          end

        {:ok, passed, trace, left}
      end
    end
  end

  defp evaluate_node({op, children}, context, pointer, budget) when op in [:all, :any, :none] do
    with {:ok, passed, traces, left} <-
           group(op, children, context, pointer <> "/conditions", budget) do
      {:ok, passed, %{children: traces}, left}
    end
  end

  defp evaluate_node({:not, child}, context, pointer, budget) do
    with {:ok, passed, trace, left} <- visit(child, context, pointer <> "/condition", budget) do
      {:ok, not passed, %{child: trace}, left}
    end
  end

  defp evaluate_node({:expr, program}, context, pointer, budget) do
    case Expression.evaluate(
           program,
           context.candidate,
           context.expression_budget,
           context.explain
         ) do
      {:ok, passed, events} -> {:ok, passed, %{events: events}, budget}
      {:error, diagnostic} -> {:error, [Map.put(diagnostic, :pointer, pointer <> "/expression")]}
    end
  end

  defp evaluate_node({:pred, name, args}, context, pointer, budget) do
    case Map.fetch(context.predicates, name) do
      {:ok, %{function: function}} ->
        case function.(context.candidate, args) do
          passed when is_boolean(passed) -> {:ok, passed, %{predicate: name}, budget}
          _ -> error(pointer, :invalid_predicate_result)
        end

      :error ->
        error(pointer, :unknown_predicate)
    end
  catch
    _, _ -> error(pointer, :predicate_failed)
  end

  defp evaluate_node({op, field, expected}, context, pointer, budget)
       when op in [:lt, :lte, :gt, :gte] do
    ordered(context, field, [{op, expected}], pointer, budget)
  end

  defp evaluate_node({:between, field, low, high}, context, pointer, budget) do
    ordered(context, field, [gte: low, lte: high], pointer, budget)
  end

  defp evaluate_node(condition, context, pointer, budget) do
    case Condition.explain(condition, context.candidate, context) do
      %{error: _} -> error(pointer, :invalid_condition)
      %{passed: passed} -> {:ok, passed, %{}, budget}
    end
  end

  defp ordered(context, field, bounds, pointer, budget) do
    actual = context.candidate[field]
    spec = if is_map(context.inputs), do: context.inputs[field]

    if actual in [nil, ""] do
      {:ok, false, %{}, budget}
    else
      Enum.reduce_while(bounds, {:ok, true, %{}, budget}, fn
        {_, nil}, acc ->
          {:cont, acc}

        {op, expected}, {:ok, passed, _, _} ->
          case Comparison.checked(op, actual, expected, spec) do
            :invalid -> {:halt, error(pointer, :type_mismatch)}
            result -> {:cont, {:ok, passed and result, %{}, budget}}
          end
      end)
    end
  end

  # Charge the maximum number of comparisons before scanning collections.
  defp cost({op, _, values}, _) when op in [:in, :not_in], do: 1 + length(values)

  defp cost({op, field, values}, candidate) when op in [:has_any, :has_all] do
    1 + length(values) * max(1, list_size(candidate[field]))
  end

  defp cost({:has, field, _}, candidate), do: 1 + list_size(candidate[field])
  defp cost({:length, field, _, _}, candidate), do: 1 + list_size(candidate[field])
  defp cost(_, _), do: 1

  defp list_size(list) when is_list(list), do: length(list)
  defp list_size(_), do: 0

  defp error(pointer, code), do: {:error, [%{pointer: pointer, code: code}]}
end
