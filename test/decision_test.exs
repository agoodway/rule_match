defmodule RuleMatch.DecisionTest do
  use ExUnit.Case, async: true
  alias RuleMatch.{Codec, Ruleset}

  defp prepare(doc, contract \\ %{}) do
    assert {:ok, ruleset} = Ruleset.from_map(doc, mode: :safe, contract: contract)
    assert {:ok, plan} = RuleMatch.prepare(ruleset, contract)
    plan
  end

  test "known keys, nested values and author metadata stay separate from engine evidence" do
    data = %{"rule_id" => "author", "priority" => false, "explanation" => [%{"id" => nil}]}

    rule = %{
      "id" => "engine",
      "conditions" => [%{"op" => "eq", "field" => "id", "value" => "x"}],
      "outcome" => data
    }

    plan = prepare(%{"rules" => [rule], "normalize" => %{"downcase" => ["id"]}})

    assert {:ok, %{winner_id: "engine", outcome: ^data, explanations: nil} = result} =
             RuleMatch.evaluate(plan, %{id: " X ", secret: "private"})

    refute inspect(result) =~ "private"
    refute Map.has_key?(hd(result.matches), :rule)

    assert {:error, [%{code: :ambiguous_key, pointer: "/list/0/id"}]} =
             RuleMatch.evaluate(plan, %{list: [%{"id" => 1, id: 2}]})
  end

  test "required, nullable, optional and normalized date inputs fail distinctly" do
    contract = %{
      inputs: %{
        "day" => %{type: :date, required: true},
        "user.name" => %{type: :string, nullable: true}
      }
    }

    plan = prepare(%{"rules" => [], "normalize" => %{"dates" => ["day"]}}, contract)
    assert {:error, [%{code: :required}]} = RuleMatch.evaluate(plan, %{})
    assert {:error, [%{code: :invalid_date}]} = RuleMatch.evaluate(plan, %{day: "bad"})

    assert {:error, [%{code: :unknown_field, pointer: "/user/password"}]} =
             RuleMatch.evaluate(plan, %{day: "2026-01-01", user: %{password: 5}})

    assert {:ok,
            %{status: :no_match, selected_ids: [], skipped_ids: [], matches: [], outcome: nil}} =
             RuleMatch.evaluate(plan, %{day: "2026-01-01", user: %{name: nil}})
  end

  test "generated defaults do not break a minimal document at its transport ceiling" do
    doc = %{"rules" => [%{"id" => "r"}]}

    plan =
      prepare(doc, %{
        limits: %{bytes: byte_size(JSON.encode!(doc)), nodes: 4, depth: 3, string_bytes: 5}
      })

    assert {:ok, %{winner_id: "r"}} = RuleMatch.evaluate(plan, %{})
  end

  test "format 2 native rules round trip and lossy writes leave existing files intact", %{
    test: name
  } do
    rule = %{"id" => "x", "stop_processing" => true}

    doc = %{
      "format" => 2,
      "strategy" => "all",
      "rules" => [rule],
      "composition" => %{"mode" => "merge"}
    }

    ruleset = prepare(doc).ruleset
    assert_raise ArgumentError, ~r/prepare/, fn -> RuleMatch.decide(ruleset, %{}) end
    assert {:ok, json} = Ruleset.to_json(ruleset, format: 2)
    assert {:ok, ^ruleset} = Ruleset.from_json(json, mode: :safe)
    assert {:error, [%{code: :lossy_downgrade}]} = Ruleset.to_map(ruleset, format: 1)
    assert_raise ArgumentError, fn -> Codec.rule_to_map(hd(ruleset.rules)) end
    path = Path.join(System.tmp_dir!(), "#{name}-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm(path) end)
    File.write!(path, "original")
    assert {:error, _} = Ruleset.save(ruleset, path)
    assert File.read!(path) == "original"

    assert {:ok, %{"format" => 1}} =
             Ruleset.to_map(prepare(%{"format" => 2, "rules" => []}).ruleset, format: 1)
  end

  test "a custom reducer cannot return undeclared data" do
    registry = %{"build" => %{version: "1", function: fn _ -> %{"other" => 1} end}}

    doc = %{
      "format" => 2,
      "strategy" => "all",
      "composition" => %{"mode" => "custom", "name" => "build", "version" => "1"},
      "rules" => [%{"id" => "r"}]
    }

    plan = prepare(doc, %{outcomes: %{}, reducers: registry})
    assert {:error, [%{pointer: "/outcome/other"}]} = RuleMatch.evaluate(plan, %{})
  end

  test "formula-like objects are inert unless explicitly enabled" do
    object = %{"$formula" => "1/0"}

    for format <- [1, 2] do
      plan =
        prepare(%{"format" => format, "rules" => [%{"id" => "r", "outcome" => %{"x" => object}}]})

      assert {:ok, %{outcome: %{"x" => ^object}}} = RuleMatch.evaluate(plan, %{})
    end
  end
end

defmodule RuleMatch.StorageBoundaryTest do
  use RuleMatch.DataCase
  alias RuleMatch.Store

  test "Store rejects new syntax without persisting truncated rules", %{
    repo: repo,
    prefix: prefix
  } do
    opts = [repo: repo, prefix: prefix]
    assert {:ok, _} = Store.create_ruleset(%{key: "guard"}, opts)
    assert {:error, _} = Store.update_ruleset("guard", %{strategy: "all"}, opts)

    assert {:error, _} =
             Store.create_rule("guard", %{rule_id: "stop", stop_processing: true}, opts)

    assert {:ok, []} = Store.list_rules("guard", opts)
  end
end
