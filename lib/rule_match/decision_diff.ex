defmodule RuleMatch.DecisionDiff do
  @moduledoc """
  Checks partial expectations and compares observable decision fields.
  Explanation codes follow trace order. An unavailable trace is distinct from
  an empty trace. A fingerprint change alone is not a decision change.
  """

  @fields [:status, :winner_id, :selected_ids, :skipped_ids, :outcome, :explanation_codes]

  @doc "Checks an atom-keyed map of expectations, reporting all differences."
  def check(decision, expected) when is_map(expected) do
    unknown =
      for key <- Enum.sort(Map.keys(expected) -- @fields) do
        %{field: key, expected: Map.fetch!(expected, key), actual: :unknown_field}
      end

    case differences(expected, fields(decision)) ++ unknown do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  @doc "Lists differences in field order with the baseline as the expected value."
  def compare(baseline, proposed), do: differences(fields(baseline), fields(proposed))

  defp fields(decision) do
    codes = if decision.explanations, do: Enum.map(decision.explanations, & &1.code)
    decision |> Map.take(@fields) |> Map.put(:explanation_codes, codes)
  end

  defp differences(expected, actual) do
    for field <- @fields, Map.has_key?(expected, field), expected[field] !== actual[field] do
      %{field: field, expected: expected[field], actual: actual[field]}
    end
  end
end
