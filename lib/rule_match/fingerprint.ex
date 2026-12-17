defmodule RuleMatch.Fingerprint do
  @moduledoc false
  alias RuleMatch.{Codec, Reading}

  def functions(registry) do
    for %{name: name} = f <- registry, into: %{} do
      definition = Map.take(f, [:version, :args, :returns, :cost, :params, :body])
      {name, json(definition)}
    end
  end

  def decision(plan) do
    ruleset = plan.ruleset
    format = ruleset.format

    rules =
      Enum.map(ruleset.rules, fn rule ->
        base = %{
          "id" => rule.id,
          "priority" => rule.priority,
          "conditions" => Enum.map(rule.conditions, &Codec.condition_to_map/1),
          "outcome" => rule.outcome
        }

        if format == 2 and rule.stop_processing do
          Map.put(base, "stop_processing", true)
        else
          base
        end
      end)

    definition =
      %{
        "format" => format,
        "normalize" => %{
          "downcase" => ruleset.normalize.downcase,
          "dates" => ruleset.normalize.dates
        },
        "rosters" => Codec.rosters_to_map(ruleset.rosters)
      }
      |> put_if(format == 2, "strategy", Atom.to_string(ruleset.strategy))
      |> put_if(ruleset.composition != nil, "composition", ruleset.composition)
      |> put_if(ruleset.derived != %{}, "derived", ruleset.derived)
      |> put_if(ruleset.formulas, "formulas", true)

    contract = json(Map.take(plan.contract, [:inputs, :outcomes, :operators, :limits]))

    predicates =
      Map.new(plan.contract.predicates, fn {name, p} ->
        {name, %{"version" => p.version, "arity" => p.arity}}
      end)

    data = %{
      "engine" => 1,
      "function_definitions" =>
        Map.take(ruleset.programs.definitions, Map.keys(plan.dependencies.functions)),
      "definition" => definition,
      "rules" => rules,
      "contract" => contract,
      "predicates" => predicates,
      "dependencies" => json(plan.dependencies)
    }

    "sha256:" <>
      Base.encode16(:crypto.hash(:sha256, Reading.canonical_iodata(data)), case: :lower)
  end

  defp put_if(map, false, _k, _v), do: map
  defp put_if(map, true, k, v), do: Map.put(map, k, v)

  defp json(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), json(v)} end)
  defp json(v) when is_tuple(v), do: json(Tuple.to_list(v))
  defp json(v) when is_list(v), do: Enum.map(v, &json/1)
  defp json(v) when is_atom(v) and not is_boolean(v) and not is_nil(v), do: Atom.to_string(v)
  defp json(v), do: v
end
