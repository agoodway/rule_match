defmodule RuleMatch.ComparisonTest do
  use ExUnit.Case, async: true
  alias RuleMatch.{Condition, Codec, Ruleset}

  test "field comparisons resolve both fields and reject incompatible ordering" do
    condition = {:compare_fields, :paid, :lte, :billed}
    assert Condition.match?(condition, %{paid: 20, billed: 30})
    refute Condition.match?(condition, %{paid: 31, billed: 30})
    refute Condition.match?(condition, %{paid: 20})
    refute Condition.match?(condition, %{paid: 20, billed: "30"})
    refute Condition.match?({:compare_fields, :a, :neq, :b}, %{a: 10, b: "10"})
    assert Condition.match?({:compare_fields, :a, :eq, :b}, %{a: false, b: false})

    assert Condition.match?(
             {:compare_fields, :a, :eq, :b},
             %{a: "2026-10-09T08:00:00-04:00", b: "2026-10-09T12:00:00Z"}
           )

    assert Condition.match?({:compare_fields, :a, :eq, :b}, %{a: " ACME ", b: "acme"})

    assert %{passed: true, actual: 20, expected: 30, other_field: :billed} =
             Condition.explain(condition, %{paid: 20, billed: 30})
  end

  test "collection operators inspect candidate lists with existing equality semantics" do
    candidate = %{codes: [" a ", "B", false]}
    assert Condition.match?({:has, :codes, "A"}, candidate)
    assert Condition.match?({:has, :codes, false}, candidate)
    assert Condition.match?({:has_any, :codes, ["c", "b"]}, candidate)
    assert Condition.match?({:has_all, :codes, ["a", "b"]}, candidate)
    refute Condition.match?({:has_all, :codes, ["a", "c"]}, candidate)
    refute Condition.match?({:has, :codes, "A"}, candidate, %{case_sensitive: true})
    refute Condition.match?({:has_any, :codes, []}, %{codes: []})
    assert Condition.match?({:has_all, :codes, []}, %{codes: []})

    for op <- [:has_any, :has_all], candidate <- [%{}, %{codes: nil}, %{codes: "a"}] do
      refute Condition.match?({op, :codes, []}, candidate)
    end
  end

  test "existence distinguishes absent keys from null and empty values" do
    assert Condition.match?({:missing, :answer}, %{})
    refute Condition.match?({:exists, :answer}, %{})
    refute Condition.match?({:is_null, :answer}, %{})

    for value <- [nil, "", false, [], 0] do
      assert Condition.match?({:exists, "answer"}, %{answer: value})
      refute Condition.match?({:missing, :answer}, %{answer: value})
      assert Condition.match?({:is_null, :answer}, %{answer: value}) == is_nil(value)
    end
  end

  test "timestamps retain time and compare offset-aware instants" do
    assert Condition.match?(
             {:timestamp, :at, :lt, "2026-10-09T12:00:00Z"},
             %{at: ~U[2026-10-09 11:59:59Z]}
           )

    refute Condition.match?(
             {:timestamp, :at, :lt, "2026-10-09T12:00:00Z"},
             %{at: "2026-10-09T12:00:01Z"}
           )

    assert Condition.match?(
             {:timestamp, :at, :eq, "2026-10-09T12:00:00Z"},
             %{at: "2026-10-09T08:00:00-04:00"}
           )

    assert Condition.match?(
             {:timestamp, :at, :gte, ~N[2026-10-09 12:00:00]},
             %{at: "2026-10-09T12:00:00"}
           )

    for value <- [nil, "bad", "2026-10-09", ~N[2026-10-09 12:00:00]] do
      refute Condition.match?({:timestamp, :at, :neq, "2026-10-09T12:00:00Z"}, %{at: value})
    end
  end

  test "approximate equality uses inclusive absolute tolerance" do
    assert Condition.match?({:approx, :value, 10, 0.5}, %{value: 10.5})
    assert Condition.match?({:approx, :value, 10, 0}, %{value: 10.0})
    refute Condition.match?({:approx, :value, 10, 0.5}, %{value: 10.6})

    for value <- [nil, "10", false] do
      refute Condition.match?({:approx, :value, 10, 0.5}, %{value: value})
    end

    refute Condition.match?({:approx, :value, 10, -1}, %{value: 10})
  end

  test "approximate equality rejects a difference beyond floating-point range without raising" do
    refute Condition.match?({:approx, :value, -1.0e308, 1.0}, %{value: 1.0e308})
  end

  test "overlap includes touching endpoints and rejects reversed or missing intervals" do
    condition = {:overlaps, :start, :finish, "2026-06-01", "2026-06-30"}
    assert Condition.match?(condition, %{start: "2026-01-01", finish: "2026-06-01"})
    refute Condition.match?(condition, %{start: "2026-01-01", finish: "2026-05-31"})
    refute Condition.match?(condition, %{start: "2026-07-01", finish: "2026-01-01"})
    refute Condition.match?(condition, %{start: "2026-01-01"})
    assert Condition.match?({:overlaps, :start, :finish, 10, 20}, %{start: 20, finish: 30})
    assert Condition.match?({:overlaps, :start, :finish, nil, 20}, %{start: nil, finish: 10})
    refute Condition.match?({:overlaps, :start, :finish, 20, 10}, %{start: 0, finish: 30})
    refute Condition.match?({:overlaps, :start, :finish, 10, 20}, %{start: "a", finish: "z"})
  end

  test "prefix and suffix honor case settings and reject nonstrings" do
    assert Condition.match?({:starts_with, :id, "ab"}, %{id: "ABC-xyz"})
    assert Condition.match?({:ends_with, :id, "XYZ"}, %{id: "ABC-xyz"})
    refute Condition.match?({:starts_with, :id, "ab"}, %{id: "ABC"}, %{case_sensitive: true})
    refute Condition.match?({:ends_with, :id, "bc"}, %{id: "abc-other"})

    for op <- [:starts_with, :ends_with], value <- [nil, 123, []] do
      refute Condition.match?({op, :id, "a"}, %{id: value})
    end
  end

  test "length compares list items, map entries, and Unicode graphemes" do
    assert Condition.match?({:length, :value, :gte, 2}, %{value: [1, 2]})
    assert Condition.match?({:length, :value, :eq, 1}, %{value: %{"a" => 1}})
    assert Condition.match?({:length, :value, :eq, 1}, %{value: "é"})
    assert Condition.match?({:length, :value, :eq, 0}, %{value: ""})
    assert Condition.match?({:length, :value, :eq, 0}, %{value: []})
    refute Condition.match?({:length, :value, :gte, 2}, %{value: [1]})
    refute Condition.match?({:length, :value, :neq, 0}, %{value: false})
    refute Condition.match?({:length, :value, :eq, 0}, %{})
    refute Condition.match?({:length, :value, :gte, 0}, %{value: ~D[2026-01-01]})

    assert %{passed: true, length: 2} =
             Condition.explain({:length, :value, :eq, 2}, %{value: [1, 2]})
  end

  test "new JSON conditions survive file export and drive a decision" do
    definition =
      Path.join(__DIR__, "fixtures/comparison_rules.json") |> File.read!() |> JSON.decode!()

    conditions = hd(definition["rules"])["conditions"]

    for map <- conditions do
      assert map |> Codec.condition_from_map() |> Codec.condition_to_map() == map
    end

    {:ok, ruleset} =
      Ruleset.from_map(%{
        "rules" => [
          %{"id" => "eligible", "conditions" => conditions, "outcome" => %{"eligible" => true}}
        ]
      })

    path = Path.join(System.tmp_dir!(), "comparisons_#{System.unique_integer([:positive])}.json")
    on_exit(fn -> File.rm(path) end)
    assert :ok = Ruleset.save(ruleset, path)
    {:ok, loaded} = Ruleset.load(path, adapter: RuleMatch.Adapters.File)

    assert {:ok, %{rule_id: "eligible", eligible: true}} =
             RuleMatch.decide(
               loaded,
               %{
                 paid: 10,
                 billed: 20,
                 codes: ["a"],
                 answer: nil,
                 at: "2026-10-09T11:00:00Z",
                 start: 0,
                 finish: 10,
                 id: "AB-XYZ"
               }
             )
  end

  test "timestamp and length comparators cover strict and inclusive boundaries" do
    for {op, lower, equal, higher} <- [
          {:eq, false, true, false},
          {:neq, true, false, true},
          {:gt, false, false, true},
          {:gte, false, true, true},
          {:lt, true, false, false},
          {:lte, true, true, false}
        ] do
      for {value, expected} <- [{1, lower}, {2, equal}, {3, higher}] do
        assert Condition.match?({:length, :items, op, 2}, %{items: List.duplicate(0, value)}) ==
                 expected

        timestamp = "2026-10-09T12:00:0#{value}Z"

        assert Condition.match?({:timestamp, :at, op, "2026-10-09T12:00:02Z"}, %{at: timestamp}) ==
                 expected
      end
    end
  end

  test "overlap preserves timestamp precision and validates every bound domain" do
    condition = {:overlaps, :start, :finish, "2026-10-09T12:00:00Z", "2026-10-09T13:00:00Z"}

    refute Condition.match?(condition, %{
             start: "2026-10-09T10:00:00Z",
             finish: "2026-10-09T11:59:59Z"
           })

    assert Condition.match?(condition, %{
             start: "2026-10-09T08:00:00-04:00",
             finish: "2026-10-09T14:00:00Z"
           })

    refute Condition.match?({:overlaps, :start, :finish, 10, nil}, %{start: nil, finish: "z"})

    assert %{op: :overlaps, passed: true, actual: %{from: 0, to: 10}} =
             Condition.explain({:overlaps, :start, :finish, 10, 20}, %{start: 0, finish: 10})
  end

  test "stored rule validation accepts every new operator and rejects invalid definitions" do
    definition =
      Path.join(__DIR__, "fixtures/comparison_rules.json")
      |> File.read!()
      |> JSON.decode!()

    conditions = hd(definition["rules"])["conditions"]
    record = %RuleMatch.Schemas.Rule{ruleset_id: 1, position: 0}
    attrs = %{rule_id: "eligible", conditions: conditions}
    changeset = RuleMatch.Schemas.Rule.changeset(record, attrs)
    assert changeset.valid?
    assert Ecto.Changeset.get_field(changeset, :conditions) == conditions

    for condition <- [
          %{
            "op" => "compare_fields",
            "field" => "paid",
            "comparison" => "invalid",
            "other_field" => "billed"
          },
          %{"op" => "has_all", "field" => "codes", "values" => "A"},
          %{"op" => "exists", "field" => ""},
          %{"op" => "timestamp", "field" => "at", "comparison" => "lt", "value" => "bad"},
          %{"op" => "approx", "field" => "paid", "value" => 10, "tolerance" => -1},
          %{
            "op" => "overlaps",
            "start_field" => "start",
            "end_field" => "finish",
            "from" => 20,
            "to" => 10
          },
          %{"op" => "starts_with", "field" => "id", "value" => 10},
          %{"op" => "length", "field" => "codes", "comparison" => "eq", "value" => 1.5}
        ] do
      invalid = RuleMatch.Schemas.Rule.changeset(record, %{attrs | conditions: [condition]})
      refute invalid.valid?
      assert Keyword.has_key?(invalid.errors, :conditions)
    end
  end

  test "JSON rejects invalid comparator names and malformed operands" do
    for map <- [
          %{
            "op" => "compare_fields",
            "field" => "a",
            "comparison" => "unknown",
            "other_field" => "b"
          },
          %{"op" => "timestamp", "field" => "at", "comparison" => "lt", "value" => "bad"},
          %{"op" => "approx", "field" => "a", "value" => 10, "tolerance" => -1},
          %{"op" => "length", "field" => "a", "comparison" => "eq", "value" => 1.5},
          %{"op" => "has_all", "field" => "a", "values" => "bad"},
          %{"op" => "starts_with", "field" => "a", "value" => 10},
          %{
            "op" => "overlaps",
            "start_field" => "a",
            "end_field" => "b",
            "from" => 20,
            "to" => 10
          }
        ] do
      assert_raise ArgumentError, fn -> Codec.condition_from_map(map) end
    end
  end
end
