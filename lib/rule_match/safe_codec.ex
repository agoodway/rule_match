defmodule RuleMatch.SafeCodec do
  @moduledoc false

  alias RuleMatch.{Codec, Composition, Contract, Derived, Expression, Rule, Ruleset, SafeDocument}
  import RuleMatch.SafeDocument, only: [pointer: 2]

  @root ~w(format name version description normalize rules rosters meta)
  @rule ~w(id priority description tags conditions outcome meta reading reading_fingerprint)
  @groups %{"all" => :all, "any" => :any, "none" => :none}
  @shapes Enum.into(
            [
              {~w(eq neq contains gt gte lt lte has starts_with ends_with), ~w(field value)},
              {~w(in not_in has_any has_all), ~w(field values)},
              {~w(present blank exists missing is_null), ~w(field)},
              {~w(compare_fields), ~w(field comparison other_field)},
              {~w(timestamp length), ~w(field comparison value)},
              {~w(approx), ~w(field value tolerance)},
              {~w(overlaps), ~w(start_field end_field from to)},
              {~w(between), ~w(field from to)},
              {~w(all any none), ~w(conditions)},
              {~w(not), ~w(condition)},
              {~w(pred), ~w(name args)},
              {~w(expr), ~w(expression language_version)},
              {~w(roster), ~w(roster category category_field member_field as_of_field)}
            ]
            |> Enum.flat_map(fn {ops, keys} -> Enum.map(ops, &{&1, keys}) end),
            %{}
          )

  def operators,
    do: Enum.sort(Map.keys(@shapes) -- if(Expression.available?(), do: [], else: ["expr"]))

  def from_json(json, contract) do
    with {:ok, doc} <- SafeDocument.decode(json, contract.limits), do: from_map(doc, contract)
  end

  def from_map(doc, contract) do
    with :ok <- SafeDocument.validate(doc, contract.limits),
         {:error, errors} <- build(doc, contract) do
      Contract.diagnostics(errors, contract.limits.errors)
    end
  end

  defp build(doc, contract) when is_map(doc) do
    format = Map.get(doc, "format", 1)
    rules = doc["rules"]
    normalize = Map.get(doc, "normalize", %{})
    rosters = Map.get(doc, "rosters", %{})
    derived = Map.get(doc, "derived", %{})
    formulas = Map.get(doc, "formulas", false)
    strategy = Map.get(doc, "strategy", "best")
    extra = if format == 2, do: ~w(strategy composition derived formulas), else: []

    rule_errors =
      cond do
        not is_list(rules) ->
          error("/rules", :expected_array)

        length(rules) > contract.limits.rules ->
          error("/rules", :rule_limit)

        true ->
          for {rule, i} <- Enum.with_index(rules),
              not is_map(rule),
              do: %{pointer: "/rules/#{i}", code: :expected_object}
      end

    shape =
      check(format in [1, 2], "/format", :unsupported_format) ++
        rule_errors ++
        check(is_map(normalize), "/normalize") ++
        check(is_map(rosters), "/rosters") ++
        check(is_map(derived), "/derived") ++ check(is_boolean(formulas), "/formulas")

    if shape == [] do
      {effective, programs, compilation_errors} =
        case Derived.prepare(doc, contract) do
          {:ok, effective, programs} -> {effective, programs, []}
          {:error, errors} -> {%{contract | formulas: formulas}, nil, errors}
        end

      context = %{contract: effective, format: format, strategy: strategy, rosters: rosters}
      {decoded, errors} = decode_rules(rules, context)

      errors =
        compilation_errors ++
          errors ++
          unknown(doc, @root ++ extra, "") ++
          optional(doc, "", ~w(name version description), &is_binary/1) ++
          optional(doc, "", ["meta"], &is_map/1) ++
          check(strategy in ["all", "best"], "/strategy") ++
          check(strategy == "all" or is_nil(doc["composition"]), "/composition", :requires_all) ++
          Composition.validate(doc["composition"], contract.reducers) ++
          normalization(normalize, contract) ++ roster_errors(rosters, contract.limits.bytes)

      if errors == [] do
        ruleset = %Ruleset{
          format: format,
          strategy: if(strategy == "all", do: :all, else: :best),
          composition: doc["composition"],
          derived: derived,
          formulas: formulas,
          programs: programs,
          name: doc["name"],
          version: doc["version"],
          description: doc["description"],
          normalize: %{
            downcase: Map.get(normalize, "downcase", []),
            dates: Map.get(normalize, "dates", [])
          },
          rules: decoded,
          rosters: Codec.rosters_from_map(rosters),
          meta: Map.get(doc, "meta", %{})
        }

        {:ok, Derived.finalize(ruleset)}
      else
        {:error, errors}
      end
    else
      {:error, shape}
    end
  end

  defp build(_, _), do: {:error, error("", :expected_object)}

  defp decode_rules(rules, context) do
    {decoded, {_, errors}} =
      rules
      |> Enum.with_index()
      |> Enum.map_reduce({MapSet.new(), []}, fn {rule, i}, {seen, acc} ->
        path = "/rules/#{i}"
        id = rule["id"]
        stop = Map.get(rule, "stop_processing", false)
        outcome = Map.get(rule, "outcome", %{})
        extra = if context.format == 2, do: ["stop_processing"], else: []

        {conditions, errors} =
          conditions(Map.get(rule, "conditions", []), path <> "/conditions", context)

        errors =
          errors ++
            unknown(rule, @rule ++ extra, path) ++
            check(identifier?(id), path <> "/id", :invalid_id) ++
            check(not MapSet.member?(seen, id), path <> "/id", :duplicate_id) ++
            check(
              is_boolean(stop) and (not stop or context.strategy == "all"),
              path <> "/stop_processing"
            ) ++
            optional(rule, path, ["priority"], &is_integer/1) ++
            optional(rule, path, ["meta"], &is_map/1) ++
            optional(
              rule,
              path,
              ~w(description reading reading_fingerprint),
              &(is_nil(&1) or is_binary(&1))
            ) ++
            optional(
              rule,
              path,
              ["tags"],
              &(is_list(&1) and Enum.all?(&1, fn tag -> is_binary(tag) end))
            ) ++
            outcome_errors(outcome, context.contract, path <> "/outcome")

        decoded =
          if errors == [] do
            reading = if identifier?(rule["reading"]), do: rule["reading"]

            %Rule{
              id: id,
              conditions: conditions,
              outcome: outcome,
              priority: Map.get(rule, "priority", 0),
              description: rule["description"],
              reading: reading,
              reading_fingerprint:
                if(reading && rule["reading_fingerprint"] != "", do: rule["reading_fingerprint"]),
              tags: Map.get(rule, "tags", []),
              meta: Map.get(rule, "meta", %{}),
              stop_processing: stop
            }
          end

        {decoded, {MapSet.put(seen, id), errors ++ acc}}
      end)

    {decoded, errors}
  end

  defp outcome_errors(value, contract, path) when is_map(value),
    do: Contract.outcome_errors(value, contract, path)

  defp outcome_errors(_, _, path), do: error(path, :expected_object)

  defp conditions(items, path, context) when is_list(items) do
    items
    |> Enum.with_index()
    |> Enum.map_reduce([], fn {item, i}, acc ->
      {node, errors} = condition(item, pointer(path, i), context)
      {node, errors ++ acc}
    end)
  end

  defp conditions(_, path, _), do: {nil, error(path, :expected_array)}

  defp condition(%{"op" => op} = item, path, context) when is_map_key(@shapes, op) do
    contract = context.contract
    allowed = contract.operators == :any or op in contract.operators

    if allowed and (op != "expr" or context.format == 2) do
      fields = Enum.filter(@shapes[op], &(&1 == "field" or String.ends_with?(&1, "_field")))
      fields = if op == "roster", do: [], else: fields

      errors =
        unknown(item, ["op" | @shapes[op]], path) ++
          Enum.flat_map(fields, &input(item[&1], contract, pointer(path, &1)))

      {result, other} = node(op, item, path, context)
      {result, errors ++ other}
    else
      {nil, error(path <> "/op", :operator_not_allowed)}
    end
  end

  defp condition(%{}, path, _), do: {nil, error(path <> "/op", :unsupported_operator)}
  defp condition(_, path, _), do: {nil, error(path, :expected_object)}

  defp node(op, item, path, context) when is_map_key(@groups, op) do
    {nodes, errors} = conditions(item["conditions"], path <> "/conditions", context)
    {{@groups[op], nodes}, errors}
  end

  defp node("not", item, path, context) do
    {child, errors} = condition(item["condition"], path <> "/condition", context)
    {{:not, child}, errors}
  end

  defp node("expr", item, path, context) do
    version = Map.get(item, "language_version", Expression.version())

    if identifier?(item["expression"]) do
      case Expression.compile(item["expression"], version, context.contract) do
        {:ok, program} ->
          {{:expr, program}, []}

        {:error, detail} when is_map(detail) ->
          {nil, [Map.put(detail, :pointer, path <> "/expression")]}

        {:error, code} ->
          {nil, error(path <> "/expression", code)}
      end
    else
      {nil, error(path <> "/expression", :invalid_expression)}
    end
  end

  defp node("pred", item, path, context) do
    name = item["name"]
    args = Map.get(item, "args", [])

    errors =
      case context.contract.predicates[name] do
        %{arity: arity, function: fun, version: version}
        when is_function(fun, 2) and is_binary(version) and version != "" ->
          check(identifier?(name), path <> "/name", :invalid_id) ++
            check(is_list(args) and length(args) == arity, path <> "/args", :invalid_arguments)

        _ ->
          error(path <> "/name", :unknown_predicate)
      end

    {{:pred, name, args}, errors}
  end

  defp node("roster", item, path, context) do
    category = if Map.has_key?(item, "category"), do: [], else: [{"category_field", "category"}]
    fields = [{"member_field", "member_id"}, {"as_of_field", "as_of"} | category]

    errors =
      check(
        identifier?(item["roster"]) and Map.has_key?(context.rosters, item["roster"]),
        path <> "/roster",
        :unknown_roster
      ) ++
        check(
          not (Map.has_key?(item, "category") and Map.has_key?(item, "category_field")),
          path <> "/category_field"
        ) ++
        optional(item, path, ["category"], &identifier?/1) ++
        Enum.flat_map(fields, fn {key, default} ->
          input(Map.get(item, key, default), context.contract, pointer(path, key))
        end)

    if errors == [], do: {Codec.condition_from_map(item), []}, else: {nil, errors}
  end

  # Only validated leaf shapes reach the native tuple decoder. Compound
  # children and regex cannot bypass the operator allowlist through it.
  defp node(op, item, path, context) do
    errors =
      cond do
        op in ~w(eq neq has) ->
          check(Map.has_key?(item, "value"), path <> "/value", :required)

        op in ~w(in not_in has_any has_all) ->
          check(is_list(item["values"]), path <> "/values", :expected_array)

        op in ~w(contains starts_with ends_with) ->
          check(is_binary(item["value"]), path <> "/value")

        op in ~w(gt gte lt lte) ->
          check(is_number(item["value"]) or is_binary(item["value"]), path <> "/value")

        op in ~w(timestamp length compare_fields) ->
          check(item["comparison"] in ~w(eq neq gt gte lt lte), path <> "/comparison") ++
            check(
              op != "length" or (is_integer(item["value"]) and item["value"] >= 0),
              path <> "/value"
            ) ++
            check(
              op != "timestamp" or
                (is_binary(item["value"]) and RuleMatch.Comparison.valid_timestamp?(item["value"])),
              path <> "/value"
            )

        op == "approx" ->
          check(is_number(item["value"]), path <> "/value") ++
            check(is_number(item["tolerance"]) and item["tolerance"] >= 0, path <> "/tolerance")

        op == "overlaps" ->
          check(Map.has_key?(item, "from"), path <> "/from", :required) ++
            check(Map.has_key?(item, "to"), path <> "/to", :required) ++
            check(
              RuleMatch.Comparison.interval?(item["from"], item["to"]),
              path,
              :invalid_interval
            )

        op == "between" ->
          inputs = context.contract.inputs
          spec = if is_map(inputs), do: Map.get(inputs, item["field"])

          check(
            (Map.has_key?(item, "from") or Map.has_key?(item, "to")) and
              RuleMatch.Comparison.interval?(item["from"], item["to"], spec),
            path
          )

        true ->
          []
      end

    if errors == [], do: {Codec.condition_from_map(item), []}, else: {nil, errors}
  rescue
    ArgumentError -> {nil, error(path, :invalid_arguments)}
  end

  defp normalization(spec, contract) do
    dates = if is_list(spec["dates"]), do: MapSet.new(spec["dates"]), else: MapSet.new()

    unknown(spec, ~w(dates downcase), "/normalize") ++
      Enum.flat_map(Map.take(spec, ~w(dates downcase)), fn {key, values} ->
        path = pointer("/normalize", key)

        if is_list(values) do
          values
          |> Enum.with_index()
          |> Enum.flat_map(fn {field, i} ->
            field_path = pointer(path, i)

            input(field, contract, field_path) ++
              check(
                key != "downcase" or not MapSet.member?(dates, field),
                field_path,
                :conflicting_normalization
              )
          end)
        else
          error(path, :expected_array)
        end
      end)
  end

  defp input(field, contract, path) do
    check(
      identifier?(field) and (contract.inputs == :any or Map.has_key?(contract.inputs, field)),
      path,
      :unknown_input
    )
  end

  # A compact category array expands to one lookup key per member/category.
  # Bound the repeated bytes before folding or constructing any of those keys.
  defp roster_errors(rosters, budget) do
    {_, errors} =
      Enum.reduce_while(rosters, {budget, []}, fn {name, entries}, {left, errors} ->
        path = pointer("/rosters", name)

        cost =
          if is_list(entries) do
            Enum.reduce(entries, 0, fn
              %{"member" => member, "categories" => categories}, total
              when is_binary(member) and is_list(categories) ->
                total + max(length(categories), 1) * (byte_size(name) + byte_size(member))

              _, total ->
                total + byte_size(name)
            end)
          else
            0
          end

        if cost > left do
          {:halt, {0, error(path, :byte_limit) ++ errors}}
        else
          issues = check(identifier?(name), path, :invalid_id) ++ roster_entries(entries, path)
          {:cont, {left - cost, issues ++ errors}}
        end
      end)

    errors
  end

  defp roster_entries(entries, path) when is_list(entries) do
    {_, errors} =
      entries
      |> Enum.with_index()
      |> Enum.reduce({MapSet.new(), []}, fn {entry, i}, acc ->
        roster_entry(entry, pointer(path, i), acc)
      end)

    errors
  end

  defp roster_entries(_, path), do: error(path, :expected_array)

  defp roster_entry(entry, path, {seen, errors}) when is_map(entry) do
    categories = Map.get(entry, "categories", [entry["category"]])
    member = entry["member"]
    dates = ~w(effective_on terminates_on)

    issues =
      unknown(entry, ~w(member category categories effective_on terminates_on meta), path) ++
        check(identifier?(member), path <> "/member") ++
        check(
          Map.has_key?(entry, "categories") != Map.has_key?(entry, "category") and
            is_list(categories) and categories != [] and Enum.all?(categories, &category?/1),
          path <> "/categories"
        ) ++
        optional(entry, path, ["meta"], &is_map/1) ++
        optional(
          entry,
          path,
          dates,
          &(is_nil(&1) or (is_binary(&1) and match?({:ok, _}, Date.from_iso8601(&1))))
        )

    if issues == [] do
      from = entry["effective_on"]
      until = entry["terminates_on"]

      valid =
        is_nil(from) or is_nil(until) or
          Date.compare(Date.from_iso8601!(from), Date.from_iso8601!(until)) == :lt

      member = fold(member)

      Enum.reduce(
        categories,
        {seen, check(valid, path, :invalid_interval) ++ errors},
        fn category, {set, acc} ->
          key = {member, fold(category)}

          {MapSet.put(set, key),
           check(not MapSet.member?(set, key), path, :duplicate_cell) ++ acc}
        end
      )
    else
      {seen, issues ++ errors}
    end
  end

  defp roster_entry(_, path, {seen, errors}), do: {seen, error(path, :expected_object) ++ errors}

  # A padded wildcard becomes an ordinary star cell on import but a wildcard on export.
  defp category?(value), do: identifier?(value) and (value == "*" or fold(value) != "*")
  defp fold(value), do: value |> String.trim() |> String.downcase()
  defp identifier?(value), do: is_binary(value) and String.trim(value) != ""

  defp unknown(map, keys, path) do
    for key <- Map.keys(map),
        key not in keys,
        do: %{pointer: pointer(path, key), code: :unknown_key}
  end

  defp optional(map, path, keys, valid?) do
    for key <- keys,
        Map.has_key?(map, key),
        not valid?.(map[key]),
        do: %{pointer: pointer(path, key), code: :invalid_value}
  end

  defp check(ok, path, code \\ :invalid_value)
  defp check(true, _, _), do: []
  defp check(false, path, code), do: error(path, code)
  defp error(path, code), do: [%{pointer: path, code: code}]
end
