defmodule RuleMatch.SafeCodecTest do
  use ExUnit.Case, async: true

  alias RuleMatch.Ruleset

  defp load(doc, contract \\ %{}) do
    Ruleset.from_map(doc, mode: :safe, contract: contract)
  end

  defp decode(json, contract \\ %{}) do
    Ruleset.from_json(json, mode: :safe, contract: contract)
  end

  defp doc(conditions), do: %{"rules" => [%{"id" => "ok", "conditions" => conditions}]}

  test "decimal between bounds use numeric order during import, preparation and evaluation" do
    range = %{"op" => "between", "field" => "price", "from" => "2.00", "to" => "10.00"}

    for spec <- [:decimal, %{type: :decimal, required: true}] do
      contract = %{inputs: %{"price" => spec}}
      assert {:ok, snapshot} = decode(JSON.encode!(doc([range])), contract)
      assert {:ok, plan} = RuleMatch.prepare(snapshot, contract)

      for price <- ["2.0", "9.99", "10"] do
        assert {:ok, %{winner_id: "ok"}} = RuleMatch.evaluate(plan, %{"price" => price})
      end

      assert {:ok, %{status: :no_match}} = RuleMatch.evaluate(plan, %{"price" => "10.01"})
      assert {:ok, _} = load(doc([Map.delete(range, "from")]), contract)

      for {low, high} <- [{"10.00", "2.00"}, {nil, "bad"}, {"bad", nil}] do
        invalid = %{range | "from" => low, "to" => high}
        assert {:error, [%{pointer: "/rules/0/conditions/0"}]} = load(doc([invalid]), contract)
      end
    end

    assert {:error, _} = load(doc([range]), %{inputs: %{"price" => :string}})
  end

  test "both inputs preserve arbitrary outcome and roster metadata without trusted decoding" do
    long = String.duplicate("k", 300)
    outcome = %{long => [%{"rule_id" => %{"priority" => false}}]}

    doc = %{
      "format" => 1,
      "rules" => [%{"id" => "ok", "outcome" => outcome}],
      "rosters" => %{
        "members" => [%{"member" => "m", "categories" => ["a", "*"], "meta" => outcome}]
      }
    }

    assert {:ok, ruleset} = load(doc)
    assert {:ok, ^ruleset} = decode(JSON.encode!(doc))
    assert [%{outcome: ^outcome}] = ruleset.rules
    assert %{meta: ^outcome} = ruleset.rosters["members"][{"m", :any}]
    assert {:ok, ^ruleset} = decode(Ruleset.to_json(ruleset))
  end

  test "ordered errors include escaped pointers, duplicates and unknown registry entries" do
    doc = %{
      "rules" => [
        %{"id" => "x", "conditions" => [%{"op" => "pred", "name" => "not_registered"}]},
        %{
          "id" => "x",
          "outcome" => %{"a/b~c" => 1},
          "conditions" => [%{"op" => "roster", "roster" => "missing"}]
        }
      ]
    }

    contract = %{outcomes: %{}}
    assert {:error, errors} = load(doc, contract)

    assert Enum.map(errors, & &1.pointer) == [
             "/rules/0/conditions/0/name",
             "/rules/1/conditions/0/roster",
             "/rules/1/id",
             "/rules/1/outcome/a~1b~0c"
           ]

    assert {:error, [_, %{truncated: true}]} = load(doc, Map.put(contract, :limits, %{errors: 2}))
  end

  test "invalid native shapes and unsafe nested operations never reach evaluation" do
    for condition <- [
          %{"op" => "gt", "field" => "x", "value" => %{}},
          %{"op" => "length", "field" => "x", "value" => -1, "comparison" => "gt"},
          %{"op" => "contains", "field" => "x", "value" => 1},
          %{"op" => "matches", "field" => "x", "pattern" => ".*", "flags" => "i"},
          %{"op" => "in", "field" => "x", "values" => nil},
          %{"op" => "eq", "field" => "x"},
          %{"op" => "not", "condition" => %{"op" => "expr", "expression" => "true"}},
          %{"op" => "unknown"}
        ] do
      assert {:error, [%{pointer: "/rules/0/conditions/0/conditions/0" <> _} | _]} =
               load(doc([%{"op" => "all", "conditions" => [condition]}]))
    end

    condition = %{"op" => "exists", "field" => "x"}

    assert {:error, [%{code: :operator_not_allowed}]} =
             load(doc([condition]), %{operators: ["eq"]})

    assert {:error, [%{code: :unknown_input}]} = load(doc([condition]), %{inputs: %{}})

    assert {:error, [%{pointer: "/normalize/dates/0"}]} =
             load(Map.put(doc([]), "normalize", %{"dates" => ["x"]}), %{inputs: %{}})
  end

  test "predicate arguments must match the deployed registry" do
    pred = %{"op" => "pred", "name" => "p", "args" => [1]}

    contract = %{
      predicates: %{"p" => %{function: fn _, _ -> flunk() end, version: "1", arity: 1}}
    }

    assert {:ok, _} = load(doc([pred]), contract)
    assert {:error, [%{code: :invalid_arguments}]} = load(doc([%{pred | "args" => []}]), contract)
  end

  test "reject malformed JSON, duplicate nested keys and values outside the JSON domain" do
    for invalid <- ["{", "{}x", "[1,]", <<255>>, nil] do
      assert {:error, [_ | _]} = decode(invalid)
    end

    assert {:error, [%{code: :duplicate_key, pointer: "/rules/0/outcome/a~1b"}]} =
             decode(~s({"rules":[{"id":"x","outcome":{"a/b":1,"a/b":2}}]}))

    for value <- [
          %{atom: 1},
          fn -> :ok end,
          self(),
          %Date{year: 2026, month: 1, day: 1},
          [1 | 2],
          <<255>>
        ] do
      assert {:error, [_ | _]} = load(Map.put(doc([]), "meta", %{"x" => value}))
    end

    for key <- ~w(repo file path module callback adapter limits) do
      assert {:error, [%{code: :unknown_key}]} = load(Map.put(doc([]), key, "x"))
    end
  end

  test "structural ceilings apply equally to maps and JSON" do
    doc = %{"rules" => [%{"id" => "r"}]}
    json = JSON.encode!(doc)

    for {key, bound} <- [bytes: byte_size(json), depth: 3, nodes: 4, string_bytes: 5] do
      exact = %{limits: %{key => bound}}
      below = %{limits: %{key => bound - 1}}
      assert {:ok, _} = load(doc, exact)
      assert {:ok, _} = decode(json, exact)
      assert {:error, [_]} = load(doc, below)
      assert {:error, [_]} = decode(json, below)
    end

    pair = %{"rules" => [%{"id" => "a"}, %{"id" => "b"}]}

    for key <- [:rules, :collection] do
      assert {:error, [_]} = load(pair, %{limits: %{key => 1}})
      assert {:error, [_]} = decode(JSON.encode!(pair), %{limits: %{key => 1}})
    end

    assert {:error, [%{code: :depth_limit}]} = decode(String.duplicate("[", 10_000))
  end

  test "roster validation catches lossy cells and invalid dates" do
    first = %{"member" => " A ", "categories" => ["Read", "write"]}

    for invalid <- [
          %{"member" => "a", "category" => "read"},
          Map.put(first, "category", "extra"),
          Map.put(first, "categories", []),
          Map.put(first, "categories", [" * "]),
          %{"member" => "b", "category" => "read", "effective_on" => "yesterday"},
          %{
            "member" => "b",
            "category" => "read",
            "effective_on" => "2026-05-05",
            "terminates_on" => "2026-05-01"
          }
        ] do
      assert {:error, [%{pointer: "/rosters/r/1" <> _} | _]} =
               load(Map.put(doc([]), "rosters", %{"r" => [first, invalid]}))
    end
  end

  test "native format 1 conditions keep string fields through import and export" do
    json = File.read!(Path.join(__DIR__, "fixtures/hypertension_rules.json"))
    assert {:ok, ruleset} = decode(json)

    assert [{:any, [{:gte, "systolic", 180}, {:gte, "diastolic", 120}]}] =
             hd(ruleset.rules).conditions

    assert {:ok, ^ruleset} = decode(Ruleset.to_json(ruleset))

    assert {:ok, known} = load(doc([%{"op" => "exists", "field" => "priority"}]))
    assert [{:exists, "priority"}] = hd(known.rules).conditions
  end

  test "invalid top-level collections identify each malformed rule" do
    assert {:error, [%{pointer: "/rules/0"}, %{pointer: "/rules/2"}]} =
             load(%{"rules" => [false, %{"id" => "ok"}, "oops"]})
  end

  test "native format 2 features are explicit" do
    rule = %{"id" => "x", "stop_processing" => true}
    assert {:error, _} = load(%{"rules" => [rule]})
    assert {:error, _} = load(%{"format" => 2, "rules" => [rule]})

    assert {:ok, %{strategy: :all, rules: [%{stop_processing: true}]}} =
             load(%{"format" => 2, "strategy" => "all", "rules" => [rule]})

    assert {:error, _} = load(%{"format" => 1, "strategy" => "best", "rules" => []})
    assert {:error, _} = load(%{"format" => 3, "rules" => []})
  end

  test "JSON node budgets include nested containers before decoding the next sibling" do
    {:ok, contract} = RuleMatch.Contract.new(%{limits: %{nodes: 5}})
    assert {:ok, _} = RuleMatch.SafeDocument.decode(~s({"a":[1,2],"b":3}), contract.limits)

    assert {:error, [%{code: :node_limit}]} =
             RuleMatch.SafeDocument.decode(~s({"a":[1,2],"b":[3]}), contract.limits)
  end

  test "normalization rejects conflicting transforms and applies repeated date fields once" do
    document = Map.put(doc([]), "normalize", %{"dates" => ["day", "day"]})
    assert {:ok, snapshot} = load(document)
    assert {:ok, plan} = RuleMatch.prepare(snapshot, %{})
    assert {:ok, %{status: :matched}} = RuleMatch.evaluate(plan, %{"day" => "2026-12-15"})

    assert {:error, [%{code: :conflicting_normalization, pointer: "/normalize/downcase/0"}]} =
             load(put_in(document, ["normalize", "downcase"], ["day"]))
  end

  test "normalization cannot expand a string past the host limit" do
    contract = %{limits: %{string_bytes: 10}}

    assert {:ok, snapshot} =
             load(Map.put(doc([]), "normalize", %{"downcase" => ["key"]}), contract)

    assert {:ok, plan} = RuleMatch.prepare(snapshot, contract)

    assert {:error, [%{code: :string_limit, pointer: "/key"}]} =
             RuleMatch.evaluate(plan, %{"key" => String.duplicate("İ", 5)})
  end

  test "candidate error caps report truncation" do
    contract = %{inputs: %{}, limits: %{errors: 1}}
    assert {:ok, snapshot} = load(doc([]), contract)
    assert {:ok, plan} = RuleMatch.prepare(snapshot, contract)

    assert {:error, [%{pointer: "/a", truncated: true}]} =
             RuleMatch.evaluate(plan, %{"b" => 1, "a" => 2})
  end

  test "grouped roster cells cannot amplify a large member beyond the byte budget" do
    entry = %{"member" => String.duplicate("a", 200), "categories" => ~w(a b c d)}
    document = %{"rules" => [], "rosters" => %{"members" => [entry]}}

    assert {:error, [%{pointer: "/rosters/members", code: :byte_limit}]} =
             load(document, %{limits: %{bytes: 500}})
  end
end
