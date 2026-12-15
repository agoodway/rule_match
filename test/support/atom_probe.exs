defmodule RuleMatch.AtomProbe do
  @moduledoc false

  alias RuleMatch.Ruleset

  def run do
    for batch <- -3..-1, do: exercise(batch)
    before_count = :erlang.system_info(:atom_count)
    for batch <- 1..40, do: exercise(batch)
    after_count = :erlang.system_info(:atom_count)

    if before_count != after_count do
      raise "atom count grew from #{before_count} to #{after_count}"
    end

    IO.puts("Safe imports and decisions preserved 4,000 nested outcomes with no atom growth")
  end

  defp exercise(batch) do
    field = "field_#{batch}"
    roster = "roster_#{batch}"

    values =
      Map.new(1..100, fn index ->
        id = "#{batch}_#{index}"
        {"outcome_#{id}", [%{"nested_#{id}" => index, "rule_id" => false}]}
      end)

    doc = %{
      "format" => 1,
      "normalize" => %{"downcase" => [field]},
      "rules" => [
        %{
          "id" => "result",
          "conditions" => [%{"op" => "eq", "field" => field, "value" => "yes"}],
          "outcome" => values
        }
      ],
      "rosters" => %{roster => [%{"member" => "m", "categories" => ["*"], "meta" => values}]}
    }

    {:ok, ruleset} = Ruleset.from_map(doc, mode: :safe)
    {:ok, ^ruleset} = Ruleset.from_json(Ruleset.to_json(ruleset), mode: :safe)
    {:ok, plan} = RuleMatch.prepare(ruleset, %{})

    {:ok, %{outcome: ^values}} =
      RuleMatch.evaluate(plan, %{field => " YES ", "additional" => values})

    {:error, [_ | _]} = Ruleset.from_map(Map.put(doc, "invalid_#{batch}", true), mode: :safe)
  end
end

RuleMatch.AtomProbe.run()
