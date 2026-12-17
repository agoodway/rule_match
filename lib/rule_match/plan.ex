defmodule RuleMatch.Plan do
  @moduledoc "An immutable, validated snapshot with rank and dependency metadata."
  alias RuleMatch.{
    Condition,
    Contract,
    Derived,
    Evaluator,
    Fingerprint,
    Ruleset,
    SafeCodec,
    SafeDocument,
    StrictCondition
  }

  defstruct [
    :ranked,
    :ruleset,
    :contract,
    :fingerprint,
    :expression_budget,
    :native_budget,
    :dependencies,
    :input_schema,
    :norm_downcase,
    :norm_dates
  ]

  def new(%Ruleset{} = snapshot, opts) do
    with {:ok, c} <- Contract.new(opts),
         {:ok, doc} <- Ruleset.to_map(snapshot, format: snapshot.format),
         {:ok, ruleset} <- SafeCodec.from_map(compact(doc), c) do
      ranked = rank(ruleset.rules, c.inputs, ruleset.derived, ruleset.rosters)
      expressions = Enum.flat_map(ruleset.rules, &programs(&1.conditions))

      dependencies = dependencies(ruleset, c.inputs, expressions)

      count = length(expressions) + Derived.count(ruleset)
      # Predicated exposes a per-program limit but does not return remaining work.
      # Reserve at least one traversal unit per rule when the budget permits.
      # A single equal slice for all native work starves large expression rulesets.
      work = c.limits.work
      fair = div(work, count + 1)

      budget =
        if count > 0 and work >= count + length(ranked),
          do: min(fair, div(work - length(ranked), count)),
          else: fair

      plan = %__MODULE__{
        ranked: ranked,
        ruleset: ruleset,
        contract: c,
        expression_budget: budget,
        native_budget: work - count * budget,
        dependencies: dependencies,
        input_schema: Contract.compile_input_schema(c.inputs),
        norm_downcase: Enum.uniq(ruleset.normalize.downcase),
        norm_dates: Enum.uniq(ruleset.normalize.dates)
      }

      if c.required_functions == nil or c.required_functions == dependencies.functions do
        {:ok, %{plan | fingerprint: Fingerprint.decision(plan)}}
      else
        {:error, [%{pointer: "", code: :version_mismatch}]}
      end
    end
  end

  # Do not charge an imported document for optional fields added by export.
  defp compact(doc) do
    doc
    |> omit(%{
      "format" => 1,
      "strategy" => "best",
      "rosters" => %{},
      "normalize" => %{"dates" => [], "downcase" => []}
    })
    |> Map.update!("rules", fn rules ->
      Enum.map(rules, &omit(&1, %{"priority" => 0, "conditions" => [], "outcome" => %{}}))
    end)
  end

  defp omit(doc, defaults),
    do: Map.reject(doc, fn {k, v} -> Map.fetch(defaults, k) == {:ok, v} end)

  defp rank(rules, inputs, derived, rosters) do
    rules
    |> Enum.with_index(fn rule, index ->
      specificity = Enum.sum(Enum.map(rule.conditions, &Condition.specificity/1))

      %{
        rule: rule,
        index: index,
        specificity: specificity,
        score: [rule.priority, specificity],
        compiled: StrictCondition.compile_all(rule.conditions, inputs, derived, rosters)
      }
    end)
    |> Enum.sort_by(&{-&1.rule.priority, -&1.specificity, &1.index})
  end

  @doc "Field dependencies and transitive function versions required for replay."
  def dependencies(plan), do: plan.dependencies

  defp dependencies(ruleset, inputs, expressions) do
    deps = Derived.dependencies(ruleset)
    inputs = if inputs == :any, do: %{}, else: inputs

    types =
      Map.new(deps.fields, fn field ->
        type =
          case ruleset.derived[field] do
            nil -> Map.get(inputs, field, :any)
            spec -> spec["type"]
          end

        {field, type}
      end)

    versions = Enum.map(expressions, & &1.version)
    versions = if Derived.count(ruleset) > 0, do: [2 | versions], else: versions
    Map.merge(deps, %{field_types: types, language_versions: Enum.sort(Enum.uniq(versions))})
  end

  @doc false
  def programs(list) when is_list(list), do: Enum.flat_map(list, &programs/1)
  def programs({:expr, p}), do: [p]
  def programs({op, children}) when op in [:any, :all, :none, :not], do: programs(children)
  def programs(_), do: []

  def evaluate(plan, candidate, opts) do
    with {:ok, normalized} <- Contract.candidate(candidate, plan),
         {:ok, augmented} <- Derived.evaluate(plan, normalized),
         {:ok, result} <-
           Evaluator.evaluate(plan, augmented, opts) do
      finalize(result, plan)
    end
  end

  defp finalize(%{status: :no_match} = result, _plan), do: {:ok, result}

  defp finalize(result, plan) do
    with :ok <- validate_outcome(result.outcome, plan) do
      case plan.ruleset.composition do
        %{"mode" => "custom"} ->
          case Contract.errors(result.outcome, plan.contract.outcomes, "/outcome") do
            [] -> {:ok, result}
            errors -> Contract.diagnostics(errors, plan.contract.limits.errors)
          end

        _ ->
          {:ok, result}
      end
    end
  end

  # Static best/collect outcomes are subsets of an already-validated document;
  # formula best/collect outcomes were already validated in Evaluator.
  defp validate_outcome(_outcome, %{ruleset: %{strategy: :best}}), do: :ok
  defp validate_outcome(_outcome, %{ruleset: %{composition: nil}}), do: :ok
  defp validate_outcome(_outcome, %{ruleset: %{composition: %{"mode" => "collect"}}}), do: :ok

  defp validate_outcome(
         outcome,
         %{ruleset: %{formulas: false, composition: %{"mode" => "merge"}}} = plan
       )
       when is_map(outcome) do
    if map_size(outcome) > plan.contract.limits.collection do
      {:error, [%{pointer: "", code: :collection_limit}]}
    else
      :ok
    end
  end

  defp validate_outcome(outcome, plan) do
    SafeDocument.validate(outcome, plan.contract.limits)
  end

  @doc false
  def encode(%Decimal{} = v), do: Decimal.to_string(v, :normal)
  def encode(%Date{} = v), do: Date.to_iso8601(v)
  def encode(%DateTime{} = v), do: DateTime.to_iso8601(v)
  def encode(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, encode(v)} end)
  def encode(list) when is_list(list), do: Enum.map(list, &encode/1)
  def encode(v), do: v
end
