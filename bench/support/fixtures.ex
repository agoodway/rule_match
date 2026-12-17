defmodule RuleMatch.Bench.Fixtures do
  @moduledoc false

  alias RuleMatch.{Roster, Rule, Ruleset}

  @decision_contract %{inputs: %{"category" => :string, "price" => :decimal}}
  @decision_candidate %{"category" => "billing", "price" => "0.10"}

  @doc "Contract and candidate matching bench/decisions.exs for cross-version continuity."
  def decision_contract, do: @decision_contract
  def decision_candidate, do: @decision_candidate

  @doc "Format 2 JSON document matching bench/decisions.exs (:native | :strict | :formula)."
  def decision_json(mode, size) when mode in [:native, :strict, :formula] do
    condition =
      if mode == :strict do
        %{"op" => "expr", "language_version" => 1, "expression" => "category == 'billing'"}
      else
        %{"op" => "eq", "field" => "category", "value" => "billing"}
      end

    total = if mode == :formula, do: %{"$formula" => "amount + 0.10"}, else: "0.30"

    rules =
      for i <- 1..size do
        %{"id" => "rule_#{i}", "conditions" => [condition], "outcome" => %{"total" => total}}
      end

    doc = %{"format" => 2, "strategy" => "all", "rules" => rules}

    doc =
      if mode == :formula do
        Map.merge(doc, %{
          "formulas" => true,
          "derived" => %{"amount" => %{"type" => "decimal", "expression" => "price + 0.10"}}
        })
      else
        doc
      end

    JSON.encode!(doc)
  end

  @doc "Prepare a format 2 plan directly from a JSON document and contract."
  def prepare_json!(json, contract \\ %{}) do
    {:ok, ruleset} = Ruleset.from_json(json, mode: :safe, contract: contract)
    {:ok, plan} = RuleMatch.prepare(ruleset, contract)
    {ruleset, plan}
  end

  @doc "Prepare a format 2 plan directly from a map document and contract."
  def prepare_map!(doc, contract \\ %{}) do
    {:ok, ruleset} = Ruleset.from_map(doc, mode: :safe, contract: contract)
    {:ok, plan} = RuleMatch.prepare(ruleset, contract)
    {ruleset, plan}
  end

  @doc """
  Candidate ingestion + normalization fixture: 1-rule plan with 20 typed inputs,
  nested object paths, downcase fields, and date fields.
  """
  def candidate_ingestion_fixture do
    inputs = %{
      "organization" => %{type: :string, required: true},
      "tier" => %{type: :string, required: true},
      "region" => :string,
      "category" => :string,
      "as_of" => :date,
      "renewal_date" => :date,
      "submitted_at" => :datetime,
      "amount" => :decimal,
      "discount" => :decimal,
      "seats" => :integer,
      "score" => :number,
      "active" => :boolean,
      "tags" => {:list, :string},
      "flags" => {:list, :string},
      "account.id" => :string,
      "account.country" => :string,
      "account.segment" => :string,
      "account.age_days" => :integer,
      "billing.currency" => :string,
      "billing.auto_pay" => :boolean
    }

    contract = %{inputs: inputs}

    doc = %{
      "format" => 2,
      "strategy" => "best",
      "normalize" => %{
        "downcase" => ["organization", "tier", "region", "category"],
        "dates" => ["as_of", "renewal_date"]
      },
      "rules" => [
        %{
          "id" => "match_one",
          "priority" => 10,
          "conditions" => [
            %{"op" => "eq", "field" => "organization", "value" => "acme"},
            %{"op" => "eq", "field" => "tier", "value" => "enterprise"}
          ],
          "outcome" => %{"route" => "vip"}
        }
      ]
    }

    {_ruleset, plan} = prepare_map!(doc, contract)

    candidate_strings = %{
      "organization" => "  ACME  ",
      "tier" => "Enterprise",
      "region" => "US-EAST",
      "category" => "Billing",
      "as_of" => "2026-07-03",
      "renewal_date" => "2027-01-15",
      "submitted_at" => "2026-07-03T14:30:00Z",
      "amount" => "1499.95",
      "discount" => "150.00",
      "seats" => 42,
      "score" => 98.5,
      "active" => true,
      "tags" => ["priority", "annual", "verified"],
      "flags" => ["beta", "sso"],
      "account" => %{
        "id" => "acct_9921",
        "country" => "US",
        "segment" => "midmarket",
        "age_days" => 410
      },
      "billing" => %{
        "currency" => "USD",
        "auto_pay" => true
      }
    }

    candidate_atoms = %{
      organization: "  ACME  ",
      tier: "Enterprise",
      region: "US-EAST",
      category: "Billing",
      as_of: "2026-07-03",
      renewal_date: "2027-01-15",
      submitted_at: "2026-07-03T14:30:00Z",
      amount: "1499.95",
      discount: "150.00",
      seats: 42,
      score: 98.5,
      active: true,
      tags: ["priority", "annual", "verified"],
      flags: ["beta", "sso"],
      account: %{
        id: "acct_9921",
        country: "US",
        segment: "midmarket",
        age_days: 410
      },
      billing: %{
        currency: "USD",
        auto_pay: true
      }
    }

    %{
      plan: plan,
      contract: contract,
      candidate_strings: candidate_strings,
      candidate_atoms: candidate_atoms
    }
  end

  @doc """
  Selectivity fixture with `size` ranked rules (strategy `:best` or `:all`).
  Each rule matches a distinct `bucket_<i>` plus shared `tier == "enterprise"`.
  """
  def selectivity_fixture(size, opts \\ []) do
    strategy = Keyword.get(opts, :strategy, "best")
    stop_at = Keyword.get(opts, :stop_at, nil)
    match_every = Keyword.get(opts, :match_every, nil)

    contract = %{
      inputs: %{
        "tier" => :string,
        "bucket" => :string,
        "score" => :integer,
        "region" => :string
      }
    }

    rules =
      for i <- 1..size do
        priority = size - i + 1

        conditions =
          if match_every != nil and rem(i, match_every) == 0 do
            [
              %{"op" => "eq", "field" => "tier", "value" => "enterprise"},
              %{"op" => "gte", "field" => "score", "value" => 50}
            ]
          else
            [
              %{"op" => "eq", "field" => "tier", "value" => "enterprise"},
              %{"op" => "eq", "field" => "bucket", "value" => "bucket_#{i}"}
            ]
          end

        base = %{
          "id" => "rule_#{i}",
          "priority" => priority,
          "conditions" => conditions,
          "outcome" => %{"assigned" => "queue_#{i}", "weight" => i}
        }

        if stop_at == i and strategy == "all" do
          Map.put(base, "stop_processing", true)
        else
          base
        end
      end

    doc = %{"format" => 2, "strategy" => strategy, "rules" => rules}
    {_ruleset, plan} = prepare_map!(doc, contract)
    %{plan: plan, size: size}
  end

  @doc "Operator microbenchmark: string eq/neq/in/not_in (case-insensitive)."
  def op_string_membership_fixture(rule_count \\ 200) do
    values_25 = Enum.map(1..25, &"region_#{&1}")
    excluded_10 = Enum.map(100..109, &"blocked_#{&1}")

    contract = %{
      inputs: %{
        "region" => :string,
        "org" => :string,
        "status" => :string
      }
    }

    rules =
      for i <- 1..rule_count do
        %{
          "id" => "mem_#{i}",
          "conditions" => [
            %{"op" => "eq", "field" => "org", "value" => "Acme Corp"},
            %{"op" => "neq", "field" => "status", "value" => "suspended"},
            %{"op" => "in", "field" => "region", "values" => values_25},
            %{"op" => "not_in", "field" => "status", "values" => excluded_10}
          ],
          "outcome" => %{"ok" => true}
        }
      end

    {_rs, plan} = prepare_map!(%{"format" => 2, "strategy" => "all", "rules" => rules}, contract)
    candidate = %{"org" => "  acme corp ", "status" => "active", "region" => "REGION_25"}
    %{plan: plan, candidate: candidate, expected_count: rule_count}
  end

  @doc "Operator microbenchmark: contains, starts_with, ends_with."
  def op_string_matching_fixture(rule_count \\ 200) do
    contract = %{inputs: %{"code" => :string, "note" => :string}}

    rules =
      for i <- 1..rule_count do
        %{
          "id" => "str_#{i}",
          "conditions" => [
            %{"op" => "starts_with", "field" => "code", "value" => "INV-2026"},
            %{"op" => "ends_with", "field" => "code", "value" => "USD"},
            %{"op" => "contains", "field" => "note", "value" => "expedited"}
          ],
          "outcome" => %{"ok" => true}
        }
      end

    {_rs, plan} = prepare_map!(%{"format" => 2, "strategy" => "all", "rules" => rules}, contract)

    candidate = %{
      "code" => "inv-2026-009842-usd",
      "note" => "Customer requested EXPEDITED handling for Q4 invoice"
    }

    %{plan: plan, candidate: candidate, expected_count: rule_count}
  end

  @doc "Operator microbenchmark: ordered numeric and decimal comparisons (gt/gte/lt/lte/between)."
  def op_decimal_ordered_fixture(rule_count \\ 200) do
    contract = %{
      inputs: %{
        "price" => :decimal,
        "tax_rate" => :decimal,
        "quantity" => :integer
      }
    }

    rules =
      for i <- 1..rule_count do
        %{
          "id" => "dec_#{i}",
          "conditions" => [
            %{"op" => "gte", "field" => "price", "value" => "10.50"},
            %{"op" => "lt", "field" => "price", "value" => "5000.00"},
            %{"op" => "between", "field" => "tax_rate", "from" => "0.05", "to" => "0.125"},
            %{"op" => "between", "field" => "quantity", "from" => 1, "to" => 500}
          ],
          "outcome" => %{"ok" => true}
        }
      end

    {_rs, plan} = prepare_map!(%{"format" => 2, "strategy" => "all", "rules" => rules}, contract)
    candidate = %{"price" => "249.99", "tax_rate" => "0.0825", "quantity" => 12}
    %{plan: plan, candidate: candidate, expected_count: rule_count}
  end

  @doc "Operator microbenchmark: ISO dates, timestamps, and interval overlaps."
  def op_temporal_fixture(rule_count \\ 200) do
    contract = %{
      inputs: %{
        "effective_on" => :date,
        "submitted_at" => :datetime,
        "window_start" => :date,
        "window_end" => :date
      }
    }

    rules =
      for i <- 1..rule_count do
        %{
          "id" => "time_#{i}",
          "conditions" => [
            %{
              "op" => "between",
              "field" => "effective_on",
              "from" => "2026-01-01",
              "to" => "2026-12-31"
            },
            %{
              "op" => "timestamp",
              "field" => "submitted_at",
              "comparison" => "gte",
              "value" => "2026-06-01T00:00:00Z"
            },
            %{
              "op" => "overlaps",
              "start_field" => "window_start",
              "end_field" => "window_end",
              "from" => "2026-06-15",
              "to" => "2026-08-15"
            }
          ],
          "outcome" => %{"ok" => true}
        }
      end

    {_rs, plan} = prepare_map!(%{"format" => 2, "strategy" => "all", "rules" => rules}, contract)

    candidate = %{
      "effective_on" => "2026-07-03",
      "submitted_at" => "2026-07-03T15:45:00Z",
      "window_start" => "2026-07-01",
      "window_end" => "2026-09-01"
    }

    %{plan: plan, candidate: candidate, expected_count: rule_count}
  end

  @doc "Operator microbenchmark: collections (has/has_any/has_all/length), compare_fields, approx, exists/missing/is_null."
  def op_collections_and_fields_fixture(rule_count \\ 200) do
    contract = %{
      inputs: %{
        "codes" => {:list, :string},
        "paid" => :number,
        "billed" => :number,
        "ratio" => :number,
        "note" => %{type: :string, nullable: true},
        "optional_field" => :string
      }
    }

    rules =
      for i <- 1..rule_count do
        %{
          "id" => "col_#{i}",
          "conditions" => [
            %{"op" => "has", "field" => "codes", "value" => "c8"},
            %{"op" => "has_any", "field" => "codes", "values" => ["z1", "z2", "c9"]},
            %{"op" => "has_all", "field" => "codes", "values" => ["c1", "c5", "c10"]},
            %{"op" => "length", "field" => "codes", "comparison" => "gte", "value" => 5},
            %{
              "op" => "compare_fields",
              "field" => "paid",
              "comparison" => "lte",
              "other_field" => "billed"
            },
            %{"op" => "approx", "field" => "ratio", "value" => 1.0, "tolerance" => 0.05},
            %{"op" => "is_null", "field" => "note"},
            %{"op" => "missing", "field" => "optional_field"}
          ],
          "outcome" => %{"ok" => true}
        }
      end

    {_rs, plan} = prepare_map!(%{"format" => 2, "strategy" => "all", "rules" => rules}, contract)

    candidate = %{
      "codes" => Enum.map(1..12, &"C#{&1}"),
      "paid" => 100,
      "billed" => 125,
      "ratio" => 1.02,
      "note" => nil
    }

    %{plan: plan, candidate: candidate, expected_count: rule_count}
  end

  @doc "Operator microbenchmark: nested compound boolean trees (all/any/none/not)."
  def op_compound_trees_fixture(rule_count \\ 200) do
    contract = %{
      inputs: %{
        "tier" => :string,
        "region" => :string,
        "risk" => :string,
        "amount" => :integer,
        "vip" => :boolean
      }
    }

    tree = %{
      "op" => "all",
      "conditions" => [
        %{
          "op" => "any",
          "conditions" => [
            %{"op" => "eq", "field" => "tier", "value" => "starter"},
            %{"op" => "eq", "field" => "tier", "value" => "growth"},
            %{
              "op" => "all",
              "conditions" => [
                %{"op" => "eq", "field" => "tier", "value" => "enterprise"},
                %{"op" => "gte", "field" => "amount", "value" => 1_000}
              ]
            }
          ]
        },
        %{
          "op" => "none",
          "conditions" => [
            %{"op" => "eq", "field" => "risk", "value" => "blocked"},
            %{"op" => "eq", "field" => "region", "value" => "embargoed"}
          ]
        },
        %{
          "op" => "not",
          "condition" => %{"op" => "eq", "field" => "vip", "value" => false}
        }
      ]
    }

    rules =
      for i <- 1..rule_count do
        %{"id" => "tree_#{i}", "conditions" => [tree], "outcome" => %{"ok" => true}}
      end

    {_rs, plan} = prepare_map!(%{"format" => 2, "strategy" => "all", "rules" => rules}, contract)

    candidate = %{
      "tier" => "enterprise",
      "region" => "us-west",
      "risk" => "low",
      "amount" => 5_000,
      "vip" => true
    }

    %{plan: plan, candidate: candidate, expected_count: rule_count}
  end

  @doc "Operator microbenchmark: roster lookups against a 1,000-member date-bounded roster."
  def op_roster_fixture(member_count \\ 1_000, rule_count \\ 100) do
    entries =
      for i <- 1..member_count do
        categories =
          if rem(i, 5) == 0, do: ["*"], else: ["read", "write", "admin"]

        %{
          "member" => "member_#{i}",
          "categories" => categories,
          "effective_on" => "2024-01-01",
          "terminates_on" => "2028-01-01"
        }
      end

    contract = %{
      inputs: %{
        "member_id" => :string,
        "category" => :string,
        "as_of" => :date
      }
    }

    rules =
      for i <- 1..rule_count do
        %{
          "id" => "roster_#{i}",
          "conditions" => [
            %{
              "op" => "roster",
              "roster" => "entitlements",
              "member_field" => "member_id",
              "category_field" => "category",
              "as_of_field" => "as_of"
            }
          ],
          "outcome" => %{"allowed" => true}
        }
      end

    doc = %{
      "format" => 2,
      "strategy" => "all",
      "normalize" => %{"dates" => ["as_of"]},
      "rosters" => %{"entitlements" => entries},
      "rules" => rules
    }

    {_rs, plan} = prepare_map!(doc, contract)

    candidate_hit = %{
      "member_id" => "MEMBER_500",
      "category" => "billing",
      "as_of" => "2026-07-03"
    }

    candidate_miss = %{
      "member_id" => "unknown_member",
      "category" => "read",
      "as_of" => "2026-07-03"
    }

    %{
      plan: plan,
      doc_json: JSON.encode!(doc),
      contract: contract,
      candidate_hit: candidate_hit,
      candidate_miss: candidate_miss,
      expected_count: rule_count
    }
  end

  @doc "Operator microbenchmark: Predicated v1 compound boolean expressions."
  def op_predicated_v1_fixture(rule_count \\ 200) do
    contract = %{
      inputs: %{
        "tier" => :string,
        "category" => :string,
        "seats" => :integer,
        "active" => :boolean
      }
    }

    expr = "tier == 'enterprise' AND category == 'billing' AND seats >= 10 AND active == true"

    rules =
      for i <- 1..rule_count do
        %{
          "id" => "expr_#{i}",
          "conditions" => [
            %{"op" => "expr", "language_version" => 1, "expression" => expr}
          ],
          "outcome" => %{"ok" => true}
        }
      end

    {_rs, plan} = prepare_map!(%{"format" => 2, "strategy" => "all", "rules" => rules}, contract)

    candidate = %{
      "tier" => "enterprise",
      "category" => "billing",
      "seats" => 25,
      "active" => true
    }

    %{plan: plan, candidate: candidate, expected_count: rule_count}
  end

  @doc "Operator microbenchmark: 5-level derived DAG + Predicated v2 decimal formula outcomes."
  def op_derived_formulas_fixture(rule_count \\ 200) do
    contract = %{
      inputs: %{
        "unit_price" => :decimal,
        "quantity" => :integer,
        "discount_rate" => :decimal,
        "tax_rate" => :decimal,
        "shipping" => :decimal,
        "tier" => :string
      }
    }

    derived = %{
      "subtotal" => %{"type" => "decimal", "expression" => "unit_price * quantity"},
      "discount_amt" => %{"type" => "decimal", "expression" => "subtotal * discount_rate"},
      "net_subtotal" => %{"type" => "decimal", "expression" => "subtotal - discount_amt"},
      "tax_amt" => %{"type" => "decimal", "expression" => "net_subtotal * tax_rate"},
      "grand_total" => %{"type" => "decimal", "expression" => "net_subtotal + tax_amt + shipping"}
    }

    rules =
      for i <- 1..rule_count do
        %{
          "id" => "formula_#{i}",
          "conditions" => [
            %{"op" => "eq", "field" => "tier", "value" => "enterprise"},
            %{"op" => "gte", "field" => "grand_total", "value" => "100.00"}
          ],
          "outcome" => %{
            "final_total" => %{"$formula" => "grand_total + 1.50"},
            "tax_portion" => %{"$formula" => "tax_amt"}
          }
        }
      end

    doc = %{
      "format" => 2,
      "strategy" => "all",
      "formulas" => true,
      "derived" => derived,
      "rules" => rules
    }

    {_rs, plan} = prepare_map!(doc, contract)

    candidate = %{
      "unit_price" => "49.95",
      "quantity" => 4,
      "discount_rate" => "0.10",
      "tax_rate" => "0.08",
      "shipping" => "12.00",
      "tier" => "enterprise"
    }

    %{plan: plan, candidate: candidate, expected_count: rule_count}
  end

  @doc "Composition benchmark fixtures for collect, merge, aggregate (numeric+decimal / collections), and custom reducer."
  def composition_fixture(mode, rule_count \\ 250) do
    contract_base = %{inputs: %{"tier" => :string, "price" => :decimal}}

    {doc, contract} =
      case mode do
        :collect ->
          rules =
            for i <- 1..rule_count do
              %{
                "id" => "c_#{i}",
                "conditions" => [%{"op" => "eq", "field" => "tier", "value" => "enterprise"}],
                "outcome" => %{"queue" => "q_#{rem(i, 10)}", "score" => i}
              }
            end

          {%{
             "format" => 2,
             "strategy" => "all",
             "composition" => %{"mode" => "collect"},
             "rules" => rules
           }, contract_base}

        :merge ->
          rules =
            for i <- 1..rule_count do
              %{
                "id" => "m_#{i}",
                "conditions" => [%{"op" => "eq", "field" => "tier", "value" => "enterprise"}],
                "outcome" => %{
                  "shared" => "v_#{i}",
                  "group_#{rem(i, 20)}" => i,
                  "unique_#{i}" => true
                }
              }
            end

          {%{
             "format" => 2,
             "strategy" => "all",
             "composition" => %{"mode" => "merge"},
             "rules" => rules
           }, contract_base}

        :aggregate_decimal ->
          rules =
            for i <- 1..rule_count do
              %{
                "id" => "ad_#{i}",
                "conditions" => [%{"op" => "eq", "field" => "tier", "value" => "enterprise"}],
                "outcome" => %{
                  "total" => %{"$formula" => "price + 0.10"},
                  "peak" => %{"$formula" => "price + 0.25"},
                  "avg_price" => %{"$formula" => "price + 0.05"},
                  "hits" => 1
                }
              }
            end

          doc = %{
            "format" => 2,
            "strategy" => "all",
            "formulas" => true,
            "composition" => %{
              "mode" => "aggregate",
              "fields" => %{
                "total" => "sum",
                "peak" => "max",
                "avg_price" => %{"op" => "average", "scale" => 4, "rounding" => "half_even"},
                "hits" => "count"
              }
            },
            "rules" => rules
          }

          {doc, contract_base}

        :aggregate_collections ->
          rules =
            for i <- 1..rule_count do
              %{
                "id" => "ac_#{i}",
                "conditions" => [%{"op" => "eq", "field" => "tier", "value" => "enterprise"}],
                "outcome" => %{
                  "tags" => ["tag_#{rem(i, 30)}", "common"],
                  "all_tags" => ["item_#{i}"],
                  "approved" => true,
                  "flagged" => rem(i, 50) == 0,
                  "first_owner" => "owner_#{i}",
                  "last_owner" => "owner_#{i}"
                }
              }
            end

          doc = %{
            "format" => 2,
            "strategy" => "all",
            "composition" => %{
              "mode" => "aggregate",
              "fields" => %{
                "tags" => "unique",
                "all_tags" => "append",
                "approved" => "all",
                "flagged" => "any",
                "first_owner" => "first",
                "last_owner" => "last"
              }
            },
            "rules" => rules
          }

          {doc, contract_base}

        :custom ->
          reducer = fn selected ->
            %{
              "count" => length(selected),
              "sum" => Enum.reduce(selected, 0, fn row, acc -> acc + row.outcome["points"] end),
              "winner" => hd(selected).rule_id
            }
          end

          rules =
            for i <- 1..rule_count do
              %{
                "id" => "cu_#{i}",
                "conditions" => [%{"op" => "eq", "field" => "tier", "value" => "enterprise"}],
                "outcome" => %{"points" => rem(i, 10) + 1}
              }
            end

          contract =
            Map.put(contract_base, :reducers, %{
              "rollup" => %{version: "1", function: reducer}
            })

          doc = %{
            "format" => 2,
            "strategy" => "all",
            "composition" => %{"mode" => "custom", "name" => "rollup", "version" => "1"},
            "rules" => rules
          }

          {doc, contract}
      end

    {_rs, plan} = prepare_map!(doc, contract)
    candidate = %{"tier" => "enterprise", "price" => "10.25"}
    %{plan: plan, candidate: candidate, expected_count: rule_count}
  end

  @doc "Format 1 trusted ruleset with rosters, normalization, regex, and readings."
  def legacy_ruleset_fixture(rule_count \\ 250) do
    rosters =
      Enum.reduce(1..200, Roster.new(), fn i, book ->
        Roster.put(book, "access", "member_#{i}", "read",
          effective_on: ~D[2024-01-01],
          terminates_on: ~D[2028-01-01]
        )
      end)

    rules =
      for i <- 1..rule_count do
        conds =
          if rem(i, 5) == 0 do
            [
              {:eq, "organization", "acme"},
              {:roster, "access", [member: "member_id", category: "category", as_of: "as_of"]},
              {:gte, "score", 50}
            ]
          else
            [
              {:eq, "organization", "acme"},
              {:eq, "segment", "seg_#{rem(i, 20)}"},
              {:between, "as_of", ~D[2025-01-01], ~D[2027-12-31]}
            ]
          end

        Rule.new(
          id: "legacy_#{i}",
          priority: rem(i, 50),
          conditions: conds,
          outcome: %{route: "queue_#{rem(i, 10)}", rule_idx: i},
          reading: "Matches rule #{i} for acme members."
        )
      end

    ruleset =
      Ruleset.new(
        name: "legacy_bench",
        version: "1.0.0",
        normalize: %{downcase: ["organization", "segment"], dates: ["as_of"]},
        rules: rules,
        rosters: rosters
      )

    candidate = %{
      "organization" => " ACME ",
      "segment" => "SEG_0",
      "member_id" => "member_42",
      "category" => "read",
      "as_of" => "2026-07-03",
      "score" => 80
    }

    %{ruleset: ruleset, json: Ruleset.to_json(ruleset), candidate: candidate}
  end

  @doc "Real-world format 1 batch selection fixture using hypertension_rules.json + cleveland.csv."
  def hypertension_batch_fixture do
    root = Path.expand("../..", __DIR__)
    ruleset = Ruleset.load!(Path.join(root, "test/fixtures/hypertension_rules.json"))

    candidates =
      root
      |> Path.join("test/fixtures/cleveland.csv")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> tl()
      |> Enum.map(fn line ->
        [age_s, bp_s] = String.split(line, ",")
        {age, _} = Float.parse(age_s)
        {systolic, _} = Float.parse(bp_s)
        %{age: trunc(age), systolic: trunc(systolic), diastolic: 78}
      end)

    %{ruleset: ruleset, candidates: candidates, count: length(candidates)}
  end

  @doc "Format 1 regex ruleset comparing precompiled %Regex{} vs string pattern."
  def legacy_regex_fixture(kind, rule_count \\ 200) when kind in [:compiled, :string] do
    pattern =
      case kind do
        :compiled -> Regex.compile!("^ORD-[0-9]{4}-[A-Z]{3}$", [:caseless])
        :string -> "^ORD-[0-9]{4}-[A-Z]{3}$"
      end

    rules =
      for i <- 1..rule_count do
        Rule.new(
          id: "rx_#{i}",
          conditions: [{:matches, "order_id", pattern}],
          outcome: %{matched: true}
        )
      end

    %{
      rules: RuleMatch.compile(rules),
      candidate: %{"order_id" => "ord-2026-usd"},
      count: rule_count
    }
  end
end
