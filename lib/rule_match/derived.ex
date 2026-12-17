defmodule RuleMatch.Derived do
  @moduledoc false

  alias RuleMatch.{Contract, Expression}
  import RuleMatch.SafeDocument, only: [pointer: 2]

  @types Map.new(~w(integer decimal string boolean date datetime)a, &{Atom.to_string(&1), &1})

  def prepare(doc, contract) do
    fields = Map.get(doc, "derived", %{})
    contract = Map.put(contract, :formulas, Map.get(doc, "formulas", false))

    with :ok <- supported(fields, contract.formulas),
         {:ok, inputs} <- schema(fields, contract.inputs),
         effective = %{contract | inputs: inputs},
         {:ok, programs} <- compile_fields(fields, effective),
         {:ok, ordered} <- order(programs),
         {:ok, results} <- compile_outcomes(doc["rules"], effective) do
      definitions = RuleMatch.Fingerprint.functions(contract.functions)
      {:ok, effective, %{derived: ordered, outcomes: results, definitions: definitions}}
    end
  end

  defp supported(fields, false) when map_size(fields) == 0, do: :ok

  defp supported(fields, _) do
    if Expression.formulas_available?() do
      :ok
    else
      failure(
        if(map_size(fields) == 0, do: "/formulas", else: "/derived"),
        :predicated_unavailable
      )
    end
  end

  defp schema(fields, inputs) when map_size(fields) == 0, do: {:ok, inputs}
  defp schema(fields, :any) when map_size(fields) > 0, do: failure("/derived", :schema_required)

  defp schema(fields, inputs) do
    names =
      MapSet.new(Map.keys(inputs), &hd(String.split(&1, ".", parts: 2)))

    Enum.reduce_while(fields, {:ok, inputs}, fn {name, spec}, {:ok, acc} ->
      path = pointer("/derived", name)

      cond do
        not Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, name) ->
          {:halt, failure(path, :invalid_derived_name)}

        MapSet.member?(names, name) ->
          {:halt, failure(path, :shadowed_input)}

        not is_map(spec) or map_size(spec) != 2 or not is_binary(spec["expression"]) ->
          {:halt, failure(path, :invalid_derived)}

        not Map.has_key?(@types, spec["type"]) ->
          {:halt, failure(path <> "/type", :invalid_type)}

        true ->
          {:cont, {:ok, Map.put(acc, name, @types[spec["type"]])}}
      end
    end)
  end

  defp compile_fields(fields, contract) do
    compile_all(fields, fn {name, spec} ->
      with {:ok, program} <-
             compile(spec["expression"], contract, contract.inputs[name], field_path(name)) do
        {:ok, {name, program}}
      end
    end)
  end

  defp field_path(name), do: pointer("/derived", name) <> "/expression"

  defp order(pairs) do
    graph = Map.new(pairs)

    {_, ordered} =
      Enum.reduce(Enum.sort(Map.keys(graph)), {MapSet.new(), []}, fn key, acc ->
        visit(key, graph, MapSet.new(), acc)
      end)

    {:ok, Enum.reverse(ordered)}
  catch
    {:cycle, key} -> failure(field_path(key), :derived_cycle)
  end

  defp visit(key, graph, visiting, {done, _} = acc) do
    cond do
      not Map.has_key?(graph, key) or MapSet.member?(done, key) ->
        acc

      MapSet.member?(visiting, key) ->
        throw({:cycle, key})

      true ->
        program = graph[key]
        visiting = MapSet.put(visiting, key)
        {seen, ordered} = Enum.reduce(paths(program), acc, &visit(&1, graph, visiting, &2))
        {MapSet.put(seen, key), [{key, program} | ordered]}
    end
  end

  defp compile_outcomes(_, %{formulas: false}), do: {:ok, %{}}

  defp compile_outcomes(rules, contract) do
    tagged =
      for {rule, i} <- Enum.with_index(rules),
          is_map(rule["outcome"]),
          {key, value} <- rule["outcome"],
          is_map(value) and (is_map_key(value, "$literal") or is_map_key(value, "$formula")),
          do: {rule["id"], i, key, value}

    if tagged == [] do
      {:ok, %{}}
    else
      env = %{
        fields: Expression.typed_fields(contract.inputs),
        functions: contract.functions,
        available?: Expression.available?()
      }

      {values, errors, _cache} =
        Enum.reduce(tagged, {[], [], %{}}, fn {id, index, key, node}, {vals, errs, cache} ->
          path = "/rules/#{index}/outcome"

          case compile_node(node, key, contract, path, env, cache) do
            {:ok, entry, cache} -> {[{id, key, entry} | vals], errs, cache}
            {:error, details, cache} -> {vals, details ++ errs, cache}
          end
        end)

      if errors == [] do
        {:ok,
         values
         |> Enum.reverse()
         |> Enum.group_by(&elem(&1, 0), fn {_, key, entry} -> {key, entry} end)}
      else
        {:error, errors}
      end
    end
  end

  defp compile_node(%{"$literal" => value} = node, key, contract, path, _env, cache)
       when map_size(node) == 1 do
    schema = if contract.outcomes == :any, do: :any, else: Map.take(contract.outcomes, [key])

    case Contract.errors(%{key => value}, schema, path) do
      [] -> {:ok, {:literal, value}, cache}
      errors -> {:error, errors, cache}
    end
  end

  defp compile_node(%{"$formula" => source} = node, key, contract, path, env, cache)
       when map_size(node) == 1 do
    path = pointer(path, key) <> "/$formula"
    spec = if contract.outcomes == :any, do: :any, else: Map.get(contract.outcomes, key)
    type = if is_map(spec), do: spec.type, else: spec

    {compiled, cache} = compile_cached(source, env, cache)

    case compiled do
      {:ok, program} ->
        if type in [:any, program.type] or
             (type == :number and program.type in [:integer, :decimal]) or
             (type == :list and match?({:list, _}, program.type)) do
          {:ok, {:formula, program, path, is_map(spec) and Map.get(spec, :nullable, false)},
           cache}
        else
          {:error, [%{pointer: path, code: :unexpected_type}], cache}
        end

      {:error, error} ->
        {:error, elem(located(error, path), 1), cache}
    end
  end

  defp compile_node(_, key, _, path, _env, cache),
    do: {:error, [%{pointer: pointer(path, key), code: :invalid_formula}], cache}

  defp compile_cached(source, env, cache) do
    case Map.fetch(cache, source) do
      {:ok, result} ->
        {result, cache}

      :error ->
        result =
          Expression.compile_prepared(source, 2, env.fields, env.functions, :any, env.available?)

        {result, Map.put(cache, source, result)}
    end
  end

  defp compile(source, contract, type, path) do
    case Expression.compile(source, 2, contract, type) do
      {:error, error} -> located(error, path)
      ok -> ok
    end
  end

  # Walk backwards through the validated topological order so each referenced
  # field adds its own prerequisites before those prerequisites are considered.
  def finalize(%{programs: %{derived: []}} = ruleset), do: ruleset

  def finalize(ruleset) do
    {ordered, _, _} = referenced(ruleset, ruleset.rules)
    put_in(ruleset.programs.derived, ordered)
  end

  defp referenced(ruleset, rules) do
    formulas =
      for rule <- rules,
          {_, {:formula, program, _, _}} <- Map.get(ruleset.programs.outcomes, rule.id, []),
          do: program

    refs = Enum.flat_map(rules, &Enum.flat_map(&1.conditions, fn node -> references(node) end))
    conditions = Enum.flat_map(rules, &RuleMatch.Plan.programs(&1.conditions))
    needed = MapSet.new(refs ++ Enum.flat_map(formulas, &paths/1))

    Enum.reduce(
      Enum.reverse(ruleset.programs.derived),
      {[], needed, conditions ++ formulas},
      &include_field/2
    )
  end

  defp include_field({name, program} = pair, {order, fields, all} = acc) do
    if MapSet.member?(fields, name) do
      {[pair | order], MapSet.union(fields, MapSet.new(paths(program))), [program | all]}
    else
      acc
    end
  end

  defp references({:expr, program}), do: paths(program)
  defp references({:not, node}), do: references(node)

  defp references({op, children}) when op in [:all, :any, :none],
    do: Enum.flat_map(children, &references/1)

  defp references({:pred, _, _}), do: []
  defp references({:roster, _, opts}), do: for({_, field} <- opts, is_binary(field), do: field)
  defp references({:compare_fields, left, _, right}), do: [left, right]
  defp references({:overlaps, start, stop, _, _}), do: [start, stop]
  defp references(node), do: [elem(node, 1)]
  defp paths(program), do: Enum.map(program.paths, &elem(&1, 1))

  def dependencies(ruleset) do
    {_, fields, programs} = referenced(ruleset, ruleset.rules)
    deps(fields, programs)
  end

  def dependencies(ruleset, rule) do
    {ordered, fields, programs} = referenced(ruleset, [rule])
    derived = Map.take(ruleset.derived, Enum.map(ordered, &elem(&1, 0)))
    Map.put(deps(fields, programs), :derived, derived)
  end

  defp deps(fields, programs) do
    %{fields: Enum.sort(fields), functions: Enum.reduce(programs, %{}, &Map.merge(&2, &1.pins))}
  end

  def count(ruleset) do
    outcomes =
      for {_, entries} <- ruleset.programs.outcomes, {_, {:formula, _, _, _}} <- entries, do: 1

    length(ruleset.programs.derived) + length(outcomes)
  end

  def evaluate(plan, candidate) do
    Enum.reduce_while(plan.ruleset.programs.derived, {:ok, candidate}, fn {name, program},
                                                                          {:ok, values} ->
      case run(program, values, plan.expression_budget, field_path(name), false) do
        {:ok, value} -> {:cont, {:ok, Map.put(values, name, value)}}
        error -> {:halt, error}
      end
    end)
  end

  def outcomes(plan, selected, candidate) do
    outcome_programs = plan.ruleset.programs.outcomes

    if map_size(outcome_programs) == 0 do
      {:ok, selected}
    else
      budget = plan.expression_budget

      map_ok(selected, fn result ->
        case Map.fetch(outcome_programs, result.rule_id) do
          :error ->
            {:ok, result}

          {:ok, []} ->
            {:ok, result}

          {:ok, entries} ->
            with {:ok, outcome} <-
                   apply_outcome_entries(entries, result.outcome, candidate, budget) do
              {:ok, %{result | outcome: outcome}}
            end
        end
      end)
    end
  end

  defp apply_outcome_entries([], outcome, _candidate, _budget), do: {:ok, outcome}

  defp apply_outcome_entries([{key, {:literal, value}} | rest], outcome, candidate, budget) do
    apply_outcome_entries(rest, Map.put(outcome, key, value), candidate, budget)
  end

  defp apply_outcome_entries(
         [{key, {:formula, program, path, nullable}} | rest],
         outcome,
         candidate,
         budget
       ) do
    case run(program, candidate, budget, path, nullable) do
      {:ok, value} -> apply_outcome_entries(rest, Map.put(outcome, key, value), candidate, budget)
      error -> error
    end
  end

  defp run(program, candidate, budget, path, nullable) do
    case Expression.evaluate(program, candidate, budget, false) do
      {:ok, nil, _} when not nullable -> failure(path, :unexpected_null)
      {:ok, value, _} -> {:ok, value}
      {:error, detail} -> located(detail, path)
    end
  end

  defp compile_all(items, fun) do
    {values, errors} =
      Enum.reduce(items, {[], []}, fn item, {values, errors} ->
        case fun.(item) do
          {:ok, value} -> {[value | values], errors}
          {:error, details} -> {values, details ++ errors}
        end
      end)

    if errors == [], do: {:ok, Enum.reverse(values)}, else: {:error, errors}
  end

  defp map_ok(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  defp located(detail, path) when is_map(detail), do: {:error, [Map.put(detail, :pointer, path)]}
  defp located(code, path), do: failure(path, code)
  defp failure(path, code), do: {:error, [%{pointer: path, code: code}]}
end
