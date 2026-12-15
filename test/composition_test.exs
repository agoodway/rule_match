defmodule RuleMatch.CompositionTest do
  use ExUnit.Case, async: true

  alias RuleMatch.Composition

  defp selected(outcomes) do
    Enum.with_index(outcomes, fn map, index -> %{rule_id: "r#{index}", outcome: map} end)
  end

  defp aggregate(fields), do: %{"mode" => "aggregate", "fields" => fields}

  test "collect and first-key merge preserve rank, explicit nulls and whole objects" do
    first = %{"queue" => nil, "object" => %{"a" => 1}}
    second = %{"queue" => "late", "object" => %{"b" => 2}, "flag" => false}
    results = selected([first, second])

    for spec <- [nil, %{"mode" => "collect"}] do
      assert {:ok, [^first, ^second]} = Composition.compose(spec, results, %{})
    end

    assert {:ok, Map.put(first, "flag", false)} ==
             Composition.compose(%{"mode" => "merge"}, results, %{})
  end

  test "aggregate considers present fields only and unique keeps first occurrence" do
    fields = ~w(sum min max count any all append unique first last absent)
    spec = aggregate(Map.new(fields, &{&1, if(&1 == "absent", do: "sum", else: &1)}))

    first = %{
      "sum" => 1,
      "min" => 1,
      "max" => 1,
      "count" => nil,
      "any" => false,
      "all" => true,
      "append" => [1, [2]],
      "unique" => ["b", "a"],
      "first" => nil,
      "last" => "x"
    }

    last = %{
      "sum" => 3,
      "min" => 3,
      "max" => 3,
      "count" => false,
      "any" => true,
      "all" => false,
      "append" => [3],
      "unique" => ["b", "c"],
      "first" => "x",
      "last" => nil
    }

    assert {:ok, result} = Composition.compose(spec, selected([first, %{}, last]), %{})

    assert result == %{
             "sum" => 4,
             "min" => 1,
             "max" => 3,
             "count" => 2,
             "any" => true,
             "all" => false,
             "append" => [1, [2], 3],
             "unique" => ["b", "a", "c"],
             "first" => nil,
             "last" => nil
           }
  end

  test "averages are fixed-scale, independent of ambient Decimal precision" do
    for {rounding, numbers, expected} <- [
          {"half_even", [0.12, 0.13], "0.12"},
          {"half_up", [0.12, 0.13], "0.13"},
          {"half_up", [0, 1, 1], "0.67"},
          {"floor", [-1, 0, 0], "-0.34"},
          {"half_even", [9_999, 10_001], "10000.00"}
        ] do
      spec = aggregate(%{"v" => %{"op" => "average", "scale" => 2, "rounding" => rounding}})
      rows = selected(Enum.map(numbers, &%{"v" => &1}))

      Decimal.Context.with(%Decimal.Context{precision: 2}, fn ->
        assert {:ok, %{"v" => ^expected}} = Composition.compose(spec, rows, %{})
      end)
    end
  end

  test "exact formula decimals preserve trailing digits and reject implicit float mixing" do
    fields = %{
      "sum" => "sum",
      "min" => "min",
      "max" => "max",
      "mean" => %{"op" => "average", "scale" => 3, "rounding" => "half_even"}
    }

    rows =
      selected(
        for n <- [Decimal.new("0.10"), Decimal.new("0.20")],
            do: Map.new(fields, fn {key, _} -> {key, n} end)
      )

    assert {:ok, %{"sum" => "0.30", "min" => "0.10", "max" => "0.20", "mean" => "0.150"}} =
             Composition.compose(aggregate(fields), rows, %{})

    assert {:error, [%{code: :incompatible_values}]} =
             Composition.compose(aggregate(fields), rows ++ selected([%{"sum" => 0.2}]), %{})
  end

  test "bad operators, policies and extra keys are rejected before evaluation" do
    for invalid <- [
          "average",
          "multiply",
          %{"op" => "average", "scale" => 29, "rounding" => "half_up"},
          %{"op" => "average", "scale" => 0, "rounding" => "unknown"}
        ] do
      assert [%{pointer: "/composition/fields/x~1~0"}] =
               Composition.validate(aggregate(%{"x/~" => invalid}), %{})
    end

    for invalid <- [false, %{}, aggregate(%{}), %{"mode" => "merge", "extra" => true}] do
      assert [_ | _] = Composition.validate(invalid, %{})
    end
  end

  test "incompatible values abort the whole composition" do
    for op <- ~w(sum min max any all append unique) do
      assert {:error, [%{code: :incompatible_values, pointer: "/composition/fields/v"}]} =
               Composition.compose(
                 aggregate(%{"v" => op, "ok" => "count"}),
                 selected([%{"v" => nil, "ok" => 1}]),
                 %{}
               )
    end
  end

  test "custom reducers require pinned, matching versions and JSON object output" do
    spec = %{"mode" => "custom", "name" => "queues", "version" => "1"}
    registry = fn fun -> %{"queues" => %{version: "1", function: fun}} end
    rows = selected([%{"x" => 1}, %{"x" => 2}])
    reducers = registry.(fn results -> %{"ids" => Enum.map(results, & &1.rule_id)} end)
    assert {:ok, %{"ids" => ["r0", "r1"]}} = Composition.compose(spec, rows, reducers)
    assert [_] = Composition.validate(spec, %{})
    assert [_] = Composition.validate(%{spec | "version" => "2"}, reducers)
    assert [_] = Composition.validate(spec, registry.(fn -> nil end))

    for fun <- [
          fn _ -> raise "secret" end,
          fn _ -> throw(:bad) end,
          fn _ -> false end,
          fn _ -> %{"x" => self()} end
        ] do
      assert {:error, [%{pointer: "/composition", code: :invalid_reducer_result}]} =
               Composition.compose(spec, rows, registry.(fun))
    end
  end
end
