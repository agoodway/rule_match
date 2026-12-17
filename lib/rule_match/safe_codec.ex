defmodule RuleMatch.SafeCodec do
  @moduledoc false

  alias RuleMatch.{
    Codec,
    Comparison,
    Composition,
    Contract,
    Derived,
    Expression,
    Rule,
    Ruleset,
    SafeDocument
  }

  import RuleMatch.SafeDocument, only: [pointer: 2]

  @root_f1 ~w(format name version description normalize rules rosters meta)
  @root_f2 @root_f1 ++ ~w(strategy composition derived formulas)
  @root_f1_keys Map.new(@root_f1, &{&1, true})
  @root_f2_keys Map.new(@root_f2, &{&1, true})

  @rule_f1 ~w(id priority description tags conditions outcome meta reading reading_fingerprint)
  @rule_f2 ["stop_processing" | @rule_f1]
  @rule_f1_keys Map.new(@rule_f1, &{&1, true})
  @rule_f2_keys Map.new(@rule_f2, &{&1, true})

  @normalize_keys Map.new(~w(dates downcase), &{&1, true})
  @roster_entry_keys Map.new(
                       ~w(member category categories effective_on terminates_on meta),
                       &{&1, true}
                     )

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

  @shape_allowed_keys Map.new(@shapes, fn {op, keys} ->
                        {op, Map.new(["op" | keys], &{&1, true})}
                      end)

  @shape_fields Map.new(@shapes, fn
                  {"roster", _keys} ->
                    {"roster", []}

                  {op, keys} ->
                    {op, Enum.filter(keys, &(&1 == "field" or String.ends_with?(&1, "_field")))}
                end)

  def operators,
    do: Enum.sort(Map.keys(@shapes) -- if(Expression.available?(), do: [], else: ["expr"]))

  def from_json(json, contract) do
    with {:ok, doc} <- SafeDocument.decode_and_validate(json, contract.limits),
         {:error, errors} <- build(doc, contract) do
      Contract.diagnostics(errors, contract.limits.errors)
    end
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

    rule_errors =
      cond do
        not is_list(rules) ->
          error("/rules", :expected_array)

        length(rules) > contract.limits.rules ->
          error("/rules", :rule_limit)

        true ->
          non_map_rule_errors(rules, 0, [])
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

      op_set =
        case effective.operators do
          :any -> :any
          list when is_list(list) -> Map.new(list, &{&1, true})
        end

      context = %{
        contract: effective,
        operators: op_set,
        format: format,
        rule_keys: if(format == 2, do: @rule_f2_keys, else: @rule_f1_keys),
        strategy: strategy,
        rosters: rosters,
        expr_fields: Expression.typed_fields(effective.inputs),
        expr_available?: Expression.available?()
      }

      {decoded, errors} = decode_rules(rules, context)
      root_keys = if format == 2, do: @root_f2_keys, else: @root_f1_keys

      errors =
        append(compilation_errors, errors)
        |> prepend_errors(unknown(doc, root_keys, ""))
        |> prepend_errors(optional(doc, "", ~w(name version description), &is_binary/1))
        |> prepend_errors(optional(doc, "", ["meta"], &is_map/1))
        |> prepend_errors(check(strategy in ["all", "best"], "/strategy"))
        |> prepend_errors(
          check(strategy == "all" or is_nil(doc["composition"]), "/composition", :requires_all)
        )
        |> prepend_errors(Composition.validate(doc["composition"], contract.reducers))
        |> prepend_errors(normalization(normalize, contract))
        |> prepend_errors(roster_errors(rosters, contract.limits.bytes))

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

  defp non_map_rule_errors([], _idx, acc), do: Enum.reverse(acc)

  defp non_map_rule_errors([rule | rest], idx, acc) when is_map(rule),
    do: non_map_rule_errors(rest, idx + 1, acc)

  defp non_map_rule_errors([_ | rest], idx, acc),
    do:
      non_map_rule_errors(rest, idx + 1, [
        %{pointer: "/rules/#{idx}", code: :expected_object} | acc
      ])

  defp decode_rules(rules, context) do
    do_decode_rules(rules, 0, context, %{}, %{}, [], [])
  end

  defp do_decode_rules([], _i, _context, _seen, _expr_cache, decoded_rev, errors) do
    {Enum.reverse(decoded_rev), errors}
  end

  defp do_decode_rules([rule | rest], i, context, seen, expr_cache, decoded_rev, acc_errors) do
    path = "/rules/#{i}"
    id = rule["id"]
    stop = Map.get(rule, "stop_processing", false)
    outcome = Map.get(rule, "outcome", %{})

    {conds, cond_errors, expr_cache} =
      conditions(Map.get(rule, "conditions", []), path <> "/conditions", context, expr_cache)

    errors =
      cond_errors
      |> prepend_errors(unknown(rule, context.rule_keys, path))
      |> prepend_errors(check(identifier?(id), path <> "/id", :invalid_id))
      |> prepend_errors(check(not :maps.is_key(id, seen), path <> "/id", :duplicate_id))
      |> prepend_errors(
        check(
          is_boolean(stop) and (not stop or context.strategy == "all"),
          path <> "/stop_processing"
        )
      )
      |> prepend_errors(check_optional_rule_fields(rule, path))
      |> prepend_errors(outcome_errors(outcome, context.contract, path <> "/outcome"))

    decoded =
      if errors == [] do
        reading = if identifier?(rule["reading"]), do: rule["reading"]

        %Rule{
          id: id,
          conditions: conds,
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

    do_decode_rules(
      rest,
      i + 1,
      context,
      Map.put(seen, id, true),
      expr_cache,
      [decoded | decoded_rev],
      append(errors, acc_errors)
    )
  end

  defp check_optional_rule_fields(rule, path) do
    acc = []

    acc =
      case Map.fetch(rule, "priority") do
        :error -> acc
        {:ok, v} when is_integer(v) -> acc
        _ -> [%{pointer: path <> "/priority", code: :invalid_value} | acc]
      end

    acc =
      case Map.fetch(rule, "meta") do
        :error -> acc
        {:ok, v} when is_map(v) -> acc
        _ -> [%{pointer: path <> "/meta", code: :invalid_value} | acc]
      end

    acc = check_opt_str_or_nil(rule, "description", path, acc)
    acc = check_opt_str_or_nil(rule, "reading", path, acc)
    acc = check_opt_str_or_nil(rule, "reading_fingerprint", path, acc)

    case Map.fetch(rule, "tags") do
      :error ->
        acc

      {:ok, tags} when is_list(tags) ->
        if Enum.all?(tags, &is_binary/1) do
          acc
        else
          [%{pointer: path <> "/tags", code: :invalid_value} | acc]
        end

      _ ->
        [%{pointer: path <> "/tags", code: :invalid_value} | acc]
    end
  end

  defp check_opt_str_or_nil(rule, key, path, acc) do
    case Map.fetch(rule, key) do
      :error -> acc
      {:ok, nil} -> acc
      {:ok, v} when is_binary(v) -> acc
      _ -> [%{pointer: path <> "/" <> key, code: :invalid_value} | acc]
    end
  end

  defp outcome_errors(value, %{outcomes: :any}, _path) when is_map(value), do: []

  defp outcome_errors(value, contract, path) when is_map(value),
    do: Contract.outcome_errors(value, contract, path)

  defp outcome_errors(_, _, path), do: error(path, :expected_object)

  defp conditions(items, path, context, cache) when is_list(items) do
    do_conditions(items, 0, path, context, cache, [], [])
  end

  defp conditions(_, path, _, cache), do: {nil, error(path, :expected_array), cache}

  defp do_conditions([], _i, _path, _context, cache, nodes_rev, acc_errors) do
    {Enum.reverse(nodes_rev), acc_errors, cache}
  end

  defp do_conditions([item | rest], i, path, context, cache, nodes_rev, acc_errors) do
    {node, errors, cache} = condition(item, path <> "/" <> Integer.to_string(i), context, cache)

    do_conditions(
      rest,
      i + 1,
      path,
      context,
      cache,
      [node | nodes_rev],
      append(errors, acc_errors)
    )
  end

  defp condition(%{"op" => op} = item, path, context, cache) when is_map_key(@shapes, op) do
    allowed = context.operators == :any or :maps.is_key(op, context.operators)

    if allowed and (op != "expr" or context.format == 2) do
      contract = context.contract
      allowed_keys = Map.fetch!(@shape_allowed_keys, op)
      fields = Map.fetch!(@shape_fields, op)

      errors =
        unknown(item, allowed_keys, path)
        |> check_fields(fields, item, contract, path)

      {result, other, cache} = node(op, item, path, context, cache)
      {result, append(errors, other), cache}
    else
      {nil, error(path <> "/op", :operator_not_allowed), cache}
    end
  end

  defp condition(%{}, path, _, cache),
    do: {nil, error(path <> "/op", :unsupported_operator), cache}

  defp condition(_, path, _, cache), do: {nil, error(path, :expected_object), cache}

  defp check_fields(acc, [], _item, _contract, _path), do: acc

  defp check_fields(acc, [field_key | rest], item, contract, path) do
    val = Map.get(item, field_key)

    acc =
      if identifier?(val) and (contract.inputs == :any or :maps.is_key(val, contract.inputs)) do
        acc
      else
        [%{pointer: path <> "/" <> field_key, code: :unknown_input} | acc]
      end

    check_fields(acc, rest, item, contract, path)
  end

  defp node(op, item, path, context, cache) when is_map_key(@groups, op) do
    {nodes, errors, cache} = conditions(item["conditions"], path <> "/conditions", context, cache)
    {{Map.fetch!(@groups, op), nodes}, errors, cache}
  end

  defp node("not", item, path, context, cache) do
    {child, errors, cache} = condition(item["condition"], path <> "/condition", context, cache)
    {{:not, child}, errors, cache}
  end

  defp node("expr", item, path, context, cache) do
    version = Map.get(item, "language_version", Expression.version())
    source = item["expression"]

    if identifier?(source) do
      cache_key = {source, version}

      {compiled, cache} =
        case Map.fetch(cache, cache_key) do
          {:ok, hit} ->
            {hit, cache}

          :error ->
            res =
              Expression.compile_prepared(
                source,
                version,
                context.expr_fields,
                context.contract.functions,
                :boolean,
                context.expr_available?
              )

            {res, Map.put(cache, cache_key, res)}
        end

      case compiled do
        {:ok, program} ->
          {{:expr, program}, [], cache}

        {:error, detail} when is_map(detail) ->
          {nil, [Map.put(detail, :pointer, path <> "/expression")], cache}

        {:error, code} ->
          {nil, error(path <> "/expression", code), cache}
      end
    else
      {nil, error(path <> "/expression", :invalid_expression), cache}
    end
  end

  defp node("pred", item, path, context, cache) do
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

    {{:pred, name, args}, errors, cache}
  end

  defp node("roster", item, path, context, cache) do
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

    if errors == [], do: {Codec.condition_from_map(item), [], cache}, else: {nil, errors, cache}
  end

  # Only validated leaf shapes reach the native tuple decoder. Compound
  # children and regex cannot bypass the operator allowlist through it.
  defp node(op, item, path, context, cache) do
    errors =
      cond do
        op in ~w(eq neq has) ->
          if :maps.is_key("value", item), do: [], else: error(path <> "/value", :required)

        op in ~w(in not_in has_any has_all) ->
          if is_list(item["values"]), do: [], else: error(path <> "/values", :expected_array)

        op in ~w(contains starts_with ends_with) ->
          if is_binary(item["value"]), do: [], else: error(path <> "/value", :invalid_value)

        op in ~w(gt gte lt lte) ->
          val = item["value"]

          if is_number(val) or is_binary(val),
            do: [],
            else: error(path <> "/value", :invalid_value)

        op in ~w(timestamp length compare_fields) ->
          check(item["comparison"] in ~w(eq neq gt gte lt lte), path <> "/comparison") ++
            check(
              op != "length" or (is_integer(item["value"]) and item["value"] >= 0),
              path <> "/value"
            ) ++
            check(
              op != "timestamp" or
                (is_binary(item["value"]) and Comparison.valid_timestamp?(item["value"])),
              path <> "/value"
            )

        op == "approx" ->
          check(is_number(item["value"]), path <> "/value") ++
            check(is_number(item["tolerance"]) and item["tolerance"] >= 0, path <> "/tolerance")

        op == "overlaps" ->
          check(Map.has_key?(item, "from"), path <> "/from", :required) ++
            check(Map.has_key?(item, "to"), path <> "/to", :required) ++
            check(
              Comparison.interval?(item["from"], item["to"]),
              path,
              :invalid_interval
            )

        op == "between" ->
          inputs = context.contract.inputs
          spec = if is_map(inputs), do: Map.get(inputs, item["field"])

          check(
            (Map.has_key?(item, "from") or Map.has_key?(item, "to")) and
              Comparison.interval?(item["from"], item["to"], spec),
            path
          )

        true ->
          []
      end

    if errors == [], do: {Codec.condition_from_map(item), [], cache}, else: {nil, errors, cache}
  rescue
    ArgumentError -> {nil, error(path, :invalid_arguments), cache}
  end

  defp normalization(spec, _contract) when map_size(spec) == 0, do: []

  defp normalization(spec, contract) do
    dates = if is_list(spec["dates"]), do: MapSet.new(spec["dates"]), else: MapSet.new()

    unknown(spec, @normalize_keys, "/normalize") ++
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
  defp roster_errors(rosters, _budget) when map_size(rosters) == 0, do: []

  defp roster_errors(rosters, budget) do
    {_, errors} =
      Enum.reduce_while(rosters, {budget, []}, fn {name, entries}, {left, errors} ->
        path = pointer("/rosters", name)

        cost =
          if is_list(entries) do
            name_len = byte_size(name)

            Enum.reduce(entries, 0, fn
              %{"member" => member, "categories" => categories}, total
              when is_binary(member) and is_list(categories) ->
                total + max(length(categories), 1) * (name_len + byte_size(member))

              _, total ->
                total + name_len
            end)
          else
            0
          end

        if cost > left do
          {:halt, {0, error(path, :byte_limit) ++ errors}}
        else
          issues =
            append(check(identifier?(name), path, :invalid_id), roster_entries(entries, path))

          {:cont, {left - cost, append(issues, errors)}}
        end
      end)

    errors
  end

  defp roster_entries(entries, path) when is_list(entries) do
    {_, errors} = do_roster_entries(entries, 0, path, %{}, [])
    errors
  end

  defp roster_entries(_, path), do: error(path, :expected_array)

  defp do_roster_entries([], _i, _path, seen, errors), do: {seen, errors}

  defp do_roster_entries([entry | rest], i, path, seen, errors) do
    entry_path = path <> "/" <> Integer.to_string(i)
    {seen, errors} = roster_entry(entry, entry_path, seen, errors)
    do_roster_entries(rest, i + 1, path, seen, errors)
  end

  defp roster_entry(entry, path, seen, errors) when is_map(entry) do
    has_cats? = :maps.is_key("categories", entry)
    has_cat? = :maps.is_key("category", entry)

    categories =
      if has_cats?, do: Map.get(entry, "categories"), else: [Map.get(entry, "category")]

    member = Map.get(entry, "member")

    {from_date, from_err} = parse_opt_iso_date(entry, "effective_on", path)
    {to_date, to_err} = parse_opt_iso_date(entry, "terminates_on", path)

    issues =
      unknown(entry, @roster_entry_keys, path)
      |> prepend_errors(check(identifier?(member), path <> "/member"))
      |> prepend_errors(
        check(
          has_cats? != has_cat? and is_list(categories) and categories != [] and
            Enum.all?(categories, &category?/1),
          path <> "/categories"
        )
      )
      |> prepend_errors(
        case Map.fetch(entry, "meta") do
          :error -> []
          {:ok, v} when is_map(v) -> []
          _ -> error(path <> "/meta", :invalid_value)
        end
      )
      |> prepend_errors(from_err)
      |> prepend_errors(to_err)

    if issues == [] do
      valid =
        is_nil(from_date) or is_nil(to_date) or Date.compare(from_date, to_date) == :lt

      errors = if valid, do: errors, else: [%{pointer: path, code: :invalid_interval} | errors]
      folded_member = Comparison.fold_trim(member)
      register_roster_cells(categories, folded_member, path, seen, errors)
    else
      {seen, append(issues, errors)}
    end
  end

  defp roster_entry(_, path, seen, errors),
    do: {seen, [%{pointer: path, code: :expected_object} | errors]}

  defp parse_opt_iso_date(entry, key, path) do
    case Map.fetch(entry, key) do
      :error ->
        {nil, []}

      {:ok, nil} ->
        {nil, []}

      {:ok, val} when is_binary(val) ->
        case Date.from_iso8601(val) do
          {:ok, date} -> {date, []}
          _ -> {nil, error(path <> "/" <> key, :invalid_value)}
        end

      _ ->
        {nil, error(path <> "/" <> key, :invalid_value)}
    end
  end

  defp register_roster_cells([], _member, _path, seen, errors), do: {seen, errors}

  defp register_roster_cells([category | rest], member, path, seen, errors) do
    key = {member, Comparison.fold_trim(category)}

    if :maps.is_key(key, seen) do
      register_roster_cells(
        rest,
        member,
        path,
        seen,
        [%{pointer: path, code: :duplicate_cell} | errors]
      )
    else
      register_roster_cells(rest, member, path, Map.put(seen, key, true), errors)
    end
  end

  # A padded wildcard becomes an ordinary star cell on import but a wildcard on export.
  defp category?(value),
    do: identifier?(value) and (value == "*" or Comparison.fold_trim(value) != "*")

  defp identifier?(value) when is_binary(value), do: Comparison.fast_trim(value) != ""
  defp identifier?(_), do: false

  defp unknown(map, allowed_keys, path) do
    collect_unknown(:maps.next(:maps.iterator(map)), allowed_keys, path, [])
  end

  defp collect_unknown(:none, _allowed, _path, acc), do: acc

  defp collect_unknown({key, _v, iter}, allowed, path, acc) do
    acc =
      if :maps.is_key(key, allowed) do
        acc
      else
        [%{pointer: pointer(path, key), code: :unknown_key} | acc]
      end

    collect_unknown(:maps.next(iter), allowed, path, acc)
  end

  defp optional(map, path, keys, valid?) do
    for key <- keys,
        Map.has_key?(map, key),
        not valid?.(map[key]),
        do: %{pointer: pointer(path, key), code: :invalid_value}
  end

  defp append([], right), do: right
  defp append(left, []), do: left
  defp append(left, right), do: left ++ right

  defp prepend_errors(acc, []), do: acc
  defp prepend_errors([], items), do: items
  defp prepend_errors(acc, items), do: items ++ acc

  defp check(ok, path, code \\ :invalid_value)
  defp check(true, _, _), do: []
  defp check(false, path, code), do: error(path, code)
  defp error(path, code), do: [%{pointer: path, code: code}]
end
