defmodule RuleMatch.FormulaOutcomeTest do
  use ExUnit.Case, async: true
  alias RuleMatch.{Expression, Ruleset}

  defp doc(derived, outcome) do
    %{
      "format" => 2,
      "formulas" => true,
      "derived" => derived,
      "rules" => [%{"id" => "first", "outcome" => outcome}]
    }
  end

  defp import_doc(doc, contract), do: Ruleset.from_map(doc, mode: :safe, contract: contract)

  if Expression.available?() do
    alias RuleMatch.Derived

    defp plan(doc, contract) do
      assert {:ok, ruleset} = import_doc(doc, contract)
      assert {:ok, plan} = RuleMatch.prepare(ruleset, contract)
      plan
    end

    defp int(source), do: %{"type" => "integer", "expression" => source}

    test "derived graph validates unreachable cycles, shadowing, name and type errors" do
      for {fields, code} <- [
            {%{"a" => int("a")}, :derived_cycle},
            {%{"a" => int("b"), "b" => int("a")}, :derived_cycle},
            {%{"x" => int("1")}, :shadowed_input},
            {%{"a" => int("missing + 1")}, :unknown_path},
            {%{"a" => int("unknown_fn(x)")}, :unknown_function},
            {%{"a" => int("true")}, :unexpected_type},
            {%{"a.b" => int("1")}, :invalid_derived_name}
          ] do
        assert {:error, errors} = import_doc(doc(fields, %{}), %{inputs: %{"x" => :integer}})
        assert Enum.any?(errors, &(&1.code == code))
      end
    end

    test "only referenced fields run, once and in dependency order" do
      fun = %{
        name: "check",
        args: [:integer],
        returns: :integer,
        version: "v1",
        description: "probe",
        cost: 1,
        callback: fn n ->
          send(self(), {:checked, n})
          n
        end
      }

      contract = %{inputs: %{"x" => :integer}, functions: [fun]}

      document =
        doc(
          %{"a" => int("b + 1"), "b" => int("check(x)"), "unused" => int("check(99)")},
          %{"final" => %{"$formula" => "a + b"}}
        )

      rule = hd(document["rules"])
      condition = %{"op" => "eq", "field" => "a", "value" => 4}

      document =
        Map.put(document, "rules", [
          Map.put(rule, "conditions", [condition]),
          %{
            "id" => "other",
            "conditions" => [condition],
            "outcome" => %{"bad" => %{"$formula" => "1/0"}}
          }
        ])

      plan = plan(document, contract)

      assert %{functions: %{"check" => "v1"}, fields: ["a", "b", "x"]} =
               Derived.dependencies(plan.ruleset)

      assert {:ok, %{outcome: %{"final" => 7}}} =
               RuleMatch.evaluate(plan, %{"x" => 3}, diagnostics: true)

      assert_received {:checked, 3}
      refute_received {:checked, _}
    end

    test "small aggregate cannot conceal oversized individual results" do
      document = doc(%{}, %{"label" => %{"$formula" => "name"}})
      rules = for i <- 1..3, do: %{hd(document["rules"]) | "id" => to_string(i)}

      document =
        Map.merge(document, %{
          "rules" => rules,
          "strategy" => "all",
          "composition" => %{"mode" => "aggregate", "fields" => %{"label" => "count"}}
        })

      prepared = plan(document, %{inputs: %{"name" => :string}, limits: %{bytes: 600}})
      assert {:ok, %{outcome: %{"label" => 3}}} = RuleMatch.evaluate(prepared, %{"name" => "abc"})

      assert {:error, [%{code: :byte_limit}]} =
               RuleMatch.evaluate(prepared, %{"name" => String.duplicate("a", 250)})
    end

    test "native conditions compare derived decimals exactly" do
      document =
        doc(%{"amount" => %{"type" => "decimal", "expression" => "price + 0.20"}}, %{})
        |> put_in(["rules", Access.at(0), "conditions"], [
          %{"op" => "gte", "field" => "amount", "value" => "0.30"}
        ])

      prepared = plan(document, %{inputs: %{"price" => :decimal}})
      assert {:ok, %{status: :matched}} = RuleMatch.evaluate(prepared, %{"price" => "0.10"})
      assert {:ok, %{status: :no_match}} = RuleMatch.evaluate(prepared, %{"price" => "0.09"})
    end

    test "decimal formulas retain exact scale through composition" do
      document =
        doc(%{"amount" => %{"type" => "decimal", "expression" => "price + 0.20"}}, %{
          "total" => %{"$formula" => "amount"}
        })

      contract = %{inputs: %{"price" => :decimal}, outcomes: %{"total" => :decimal}}

      assert {:ok, %{outcome: %{"total" => "0.30"}}} =
               RuleMatch.evaluate(plan(document, contract), %{"price" => "0.10"}, [])

      both =
        Map.merge(document, %{
          "strategy" => "all",
          "composition" => %{"mode" => "aggregate", "fields" => %{"total" => "sum"}},
          "rules" =>
            document["rules"] ++
              [%{"id" => "second", "outcome" => %{"total" => %{"$formula" => "0.10"}}}]
        })

      assert {:ok, %{outcome: %{"total" => "0.40"}}} =
               RuleMatch.evaluate(plan(both, contract), %{"price" => "0.10"}, [])
    end

    test "typed outcomes and literal escapes cannot bypass validation" do
      contract = %{inputs: %{}, outcomes: %{"x" => :integer}}

      for value <- [
            %{"$formula" => "true"},
            %{"$literal" => "bad"},
            %{"$formula" => "1", "other" => true}
          ] do
        assert {:error, [%{pointer: "/rules/0/outcome/x" <> _} | _]} =
                 import_doc(doc(%{}, %{"x" => value}), contract)
      end

      literal = %{"$formula" => "1/0"}
      document = doc(%{}, %{"x" => %{"$literal" => literal}})

      assert {:ok, %{outcome: %{"x" => ^literal}}} =
               RuleMatch.evaluate(plan(document, %{inputs: %{}}), %{}, [])
    end

    test "derived fields referenced only by conditions respect normalization and work budgets" do
      document = doc(%{"name_size" => int("length(name)")}, %{"result" => true})

      document =
        put_in(document, ["rules", Access.at(0), "conditions"], [
          %{"op" => "expr", "expression" => "name_size == 3"}
        ])
        |> Map.put("normalize", %{"downcase" => ["name"]})

      contract = %{inputs: %{"name" => :string}}
      prepared = plan(document, contract)
      assert {:ok, %{status: :matched}} = RuleMatch.evaluate(prepared, %{"name" => " ABC "}, [])
      assert {:ok, %{status: :no_match}} = RuleMatch.evaluate(prepared, %{"name" => " AB "}, [])

      assert {:error, [%{code: :budget_exhausted, pointer: "/derived/name_size/expression"}]} =
               RuleMatch.evaluate(
                 plan(document, Map.put(contract, :limits, %{work: 3})),
                 %{"name" => "ABC"},
                 []
               )
    end

    test "multiple formula errors use precise escaped pointers" do
      document = doc(%{}, %{"a/b" => %{"$formula" => "missing"}, "~x" => %{"$formula" => "f()"}})

      assert {:error,
              [
                %{pointer: "/rules/0/outcome/a~1b/$formula"},
                %{pointer: "/rules/0/outcome/~0x/$formula"}
              ]} = import_doc(document, %{inputs: %{}})
    end

    test "a literal is validated independently of other required fields" do
      document = doc(%{}, %{"x" => %{"$literal" => 2}, "y" => true})

      contract = %{
        inputs: %{},
        outcomes: %{"x" => :integer, "y" => %{type: :boolean, required: true}}
      }

      assert {:ok, %{outcome: %{"x" => 2, "y" => true}}} =
               RuleMatch.evaluate(plan(document, contract), %{}, [])
    end

    test "selected formula errors abort the decision and preserve location" do
      for {source, code} <- [
            {"1/0", :division_by_zero},
            {"1/3", :rounding_required},
            {String.duplicate("9", 96) <> "+1", :overflow}
          ] do
        plan = plan(doc(%{}, %{"total" => %{"$formula" => source}}), %{inputs: %{}})

        assert {:error, [%{pointer: "/rules/0/outcome/total/$formula", code: ^code}]} =
                 RuleMatch.evaluate(plan, %{}, [])
      end
    end
  else
    test "programs cannot be activated without Predicated" do
      assert {:error, [%{code: :predicated_unavailable}]} =
               import_doc(doc(%{}, %{"total" => %{"$formula" => "1 + 2"}}), %{inputs: %{}})
    end
  end
end
