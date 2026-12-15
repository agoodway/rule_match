defmodule RuleMatch.DecisionBench do
  alias RuleMatch.Ruleset

  @contract %{inputs: %{"category" => :string, "price" => :decimal}}
  @candidate %{"category" => "billing", "price" => "0.10"}
  @native %{"op" => "eq", "field" => "category", "value" => "billing"}
  @strict %{"op" => "expr", "language_version" => 1, "expression" => "category == 'billing'"}

  def run do
    %{expression_versions: [1, 2], formulas: true} = RuleMatch.capabilities()

    IO.puts(
      "Elixir #{System.version()} OTP #{System.otp_release()} · p50/p95 in µs · process memory in bytes"
    )

    for {size, runs} <- [{2, 500}, {100, 100}, {5_000, 25}],
        mode <- [:native, :strict, :formula] do
      benchmark(mode, size, runs)
    end
  end

  defp benchmark(mode, size, runs) do
    json = document(mode, size)
    IO.puts("#{mode} · #{size} rules · #{byte_size(json)} bytes")

    build = fn ->
      {:ok, ruleset} = Ruleset.from_json(json, mode: :safe, contract: @contract)
      {:ok, plan} = RuleMatch.prepare(ruleset, @contract)
      plan
    end

    plan = build.()
    measure("decode+prepare", 25, build)
    expected = List.duplicate(%{"total" => "0.30"}, size)

    for trace <- [false, true] do
      eval = fn -> {:ok, _} = RuleMatch.evaluate(plan, @candidate, explain: trace) end
      {:ok, %{outcome: ^expected, selected_ids: ids, explanations: explanations}} = eval.()
      ^size = length(ids)
      ^trace = is_list(explanations)
      measure("evaluate trace=#{trace}", runs, eval)
    end
  end

  defp document(mode, size) do
    condition = if mode == :strict, do: @strict, else: @native
    total = if mode == :formula, do: %{"$formula" => "amount + 0.10"}, else: "0.30"

    rules =
      for i <- 1..size do
        %{"id" => "rule_#{i}", "conditions" => [condition], "outcome" => %{"total" => total}}
      end

    doc = %{"format" => 2, "strategy" => "all", "rules" => rules}

    if mode == :formula do
      Map.merge(doc, %{
        "formulas" => true,
        "derived" => %{"amount" => %{"type" => "decimal", "expression" => "price + 0.10"}}
      })
    else
      doc
    end
    |> JSON.encode!()
  end

  defp measure(label, runs, fun) do
    times = Enum.sort(for _ <- 1..runs, do: elem(:timer.tc(fun), 0))
    {:memory, bytes} = Process.info(self(), :memory)
    p50 = Enum.at(times, ceil(runs * 0.50) - 1)
    p95 = Enum.at(times, ceil(runs * 0.95) - 1)
    IO.puts("  #{label} · n=#{runs} · #{p50}/#{p95} µs · #{bytes} B")
  end
end

RuleMatch.DecisionBench.run()
