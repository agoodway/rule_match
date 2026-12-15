defmodule RuleMatch.FingerprintTest do
  use ExUnit.Case, async: true
  alias RuleMatch.{Expression, Ruleset}

  defp plan(doc, contract \\ %{}) do
    assert {:ok, ruleset} = Ruleset.from_map(doc, mode: :safe, contract: contract)
    assert {:ok, plan} = RuleMatch.prepare(ruleset, contract)
    plan
  end

  test "decision hashes bind order and normalization but exclude prose and engine caches" do
    doc = %{"rules" => [%{"id" => "one"}, %{"id" => "two"}]}
    base = plan(doc).fingerprint
    values = Map.new(1..50, fn i -> {Integer.to_string(i), i} end)
    left = put_in(doc, ["rules", Access.at(0), "outcome"], values)
    right = put_in(doc, ["rules", Access.at(0), "outcome"], Map.new(Enum.reverse(values)))
    assert plan(left).fingerprint == plan(right).fingerprint
    assert base == plan(put_in(doc, ["rules", Access.at(0), "reading"], "First")).fingerprint
    refute base == plan(update_in(doc, ["rules"], &Enum.reverse/1)).fingerprint
    refute base == plan(Map.put(doc, "normalize", %{"downcase" => ["tier"]})).fingerprint
    refute base == plan(doc, %{limits: %{work: 10}}).fingerprint
  end

  test "a resolved roster and predicate version are evaluation dependencies" do
    rules = [
      %{
        "id" => "r",
        "conditions" => [%{"op" => "pred", "name" => "p"}, %{"op" => "roster", "roster" => "x"}]
      }
    ]

    doc = %{"rules" => rules, "rosters" => %{"x" => [%{"member" => "a", "category" => "c"}]}}
    contract = %{predicates: %{"p" => %{version: "1", function: fn _, _ -> true end, arity: 0}}}
    base = plan(doc, contract).fingerprint
    refute base == plan(put_in(doc, ["rosters", "x"], []), contract).fingerprint
    refute base == plan(doc, put_in(contract, [:predicates, "p", :version], "2")).fingerprint
  end

  if Expression.available?() do
    alias RuleMatch.{Reading, Plan}

    test "changing a referenced formula affects only dependent readings" do
      doc = %{
        "format" => 2,
        "formulas" => true,
        "derived" => %{"n" => %{"type" => "integer", "expression" => "x + 1"}},
        "rules" => [
          %{
            "id" => "uses_n",
            "reading" => "Increment",
            "outcome" => %{"y" => %{"$formula" => "n"}}
          },
          %{"id" => "plain", "reading" => "No result"}
        ]
      }

      contract = %{inputs: %{"x" => :integer}}
      sealed = plan(doc, contract).ruleset |> Ruleset.seal_readings() |> Ruleset.to_map()
      changed = plan(put_in(sealed, ["derived", "n", "expression"], "x + 2"), contract)

      assert [:stale, :fresh] ==
               Enum.map(changed.ruleset.rules, &Reading.status(changed.ruleset, &1))

      assert {:ok, %{outcome: %{"y" => 4}}} = RuleMatch.evaluate(changed, %{x: 2})
    end

    test "pinned function changes fail replay and stale only affected readings" do
      f = %{
        name: "double",
        version: 1,
        args: [:integer],
        returns: :integer,
        description: "twice",
        cost: 1,
        params: ["x"],
        body: "x * 2"
      }

      c = %{inputs: %{"n" => :integer}, functions: [f]}
      expr = %{"op" => "expr", "language_version" => 2, "expression" => "double(n) > 0"}

      doc = %{
        "format" => 2,
        "rules" => [
          %{"id" => "first", "reading" => "Positive", "conditions" => [expr]},
          %{"id" => "second", "reading" => "Always"}
        ]
      }

      initial = plan(doc, c)

      assert %{
               fields: ["n"],
               field_types: %{"n" => :integer},
               language_versions: [2],
               functions: %{"double" => 1} = pins
             } = Plan.dependencies(initial)

      sealed = Ruleset.seal_readings(initial.ruleset)
      altered = plan(Ruleset.to_map(sealed), %{c | functions: [%{f | body: "x * 3"}]})
      assert Reading.status(altered.ruleset, hd(altered.ruleset.rules)) == :stale
      refute altered.fingerprint == initial.fingerprint
      upgraded = %{c | functions: [%{f | version: 2}]}
      next = plan(Ruleset.to_map(sealed), upgraded)
      refute initial.fingerprint == next.fingerprint
      assert [:stale, :fresh] == Enum.map(next.ruleset.rules, &Reading.status(next.ruleset, &1))

      assert {:error, [%{code: :version_mismatch}]} =
               RuleMatch.prepare(sealed, Map.put(upgraded, :required_functions, pins))

      assert {:error, _} = Ruleset.to_json(sealed, format: 1)
      assert %{expression_versions: [1, 2], formulas: true} = RuleMatch.capabilities()
    end
  else
    test "native capabilities remain available without expression support" do
      assert %{formats: [1, 2], expression_versions: [], formulas: false} =
               RuleMatch.capabilities()
    end
  end
end
