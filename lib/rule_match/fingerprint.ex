defmodule RuleMatch.Fingerprint do
  @moduledoc false
  alias RuleMatch.{Reading, Ruleset}

  def functions(registry) do
    for %{name: name} = f <- registry, into: %{} do
      definition = Map.take(f, [:version, :args, :returns, :cost, :params, :body])
      {name, json(definition)}
    end
  end

  def decision(plan) do
    doc = Ruleset.to_map(plan.ruleset)

    rules =
      Enum.map(doc["rules"], &Map.take(&1, ~w(id priority conditions outcome stop_processing)))

    contract = Map.take(plan.contract, [:inputs, :outcomes, :operators, :limits])

    predicates =
      Map.new(plan.contract.predicates, fn {name, p} ->
        {name, Map.take(p, [:version, :arity])}
      end)

    data = %{
      engine: 1,
      function_definitions:
        Map.take(plan.ruleset.programs.definitions, Map.keys(plan.dependencies.functions)),
      definition:
        Map.take(doc, ~w(format strategy composition normalize rosters derived formulas)),
      rules: rules,
      contract: contract,
      predicates: predicates,
      dependencies: plan.dependencies
    }

    "sha256:" <> Base.encode16(:crypto.hash(:sha256, Reading.canonical(json(data))), case: :lower)
  end

  defp json(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), json(v)} end)
  defp json(v) when is_tuple(v), do: json(Tuple.to_list(v))
  defp json(v) when is_list(v), do: Enum.map(v, &json/1)
  defp json(v) when is_atom(v) and not is_boolean(v) and not is_nil(v), do: Atom.to_string(v)
  defp json(v), do: v
end
