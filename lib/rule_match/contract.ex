defmodule RuleMatch.Contract do
  @moduledoc """
  Host-only constraints for external definitions. Schemas are string-keyed
  type maps or :any. Fields are optional unless declared required. Limits
  can tighten the built-in ceilings. Registries never come from documents.
  """
  alias RuleMatch.{Comparison, SafeDocument}

  @small_int_limit 999_999_999_999_999_999

  @limits %{
    bytes: 2_000_000,
    depth: 48,
    nodes: 100_000,
    string_bytes: 65_536,
    collection: 10_000,
    rules: 5_000,
    errors: 100,
    work: 100_000
  }
  @defaults %{
    inputs: :any,
    outcomes: :any,
    operators: :any,
    predicates: %{},
    reducers: %{},
    functions: [],
    required_functions: nil,
    limits: %{}
  }

  def new(opts) when is_map(opts) do
    c = Map.merge(@defaults, opts)

    if Map.keys(opts) -- Map.keys(@defaults) == [] and is_map(c.limits) and
         Enum.all?(c.limits, fn {k, n} -> Map.has_key?(@limits, k) and is_integer(n) and n > 0 end) and
         schema?(c.inputs) and schema?(c.outcomes) and registry?(c.predicates, 2) and
         registry?(c.reducers, 1) and
         (is_nil(c.required_functions) or is_map(c.required_functions)) and
         is_list(c.functions) and
         Enum.all?(c.functions, &match?(%{name: name, version: _} when is_binary(name), &1)) and
         (c.operators == :any or (is_list(c.operators) and Enum.all?(c.operators, &is_binary/1))) do
      limits = Map.merge(@limits, c.limits, fn _, cap, n -> min(cap, n) end)
      {:ok, Map.put(%{c | limits: limits}, :formulas, false)}
    else
      invalid()
    end
  end

  def new(_), do: invalid()
  defp invalid, do: {:error, [%{pointer: "", code: :invalid_contract}]}

  defp registry?(entries, arity) when is_map(entries) and not is_struct(entries) do
    Enum.all?(entries, fn
      {key, %{function: f, version: v} = entry} ->
        is_binary(key) and is_function(f, arity) and is_binary(v) and v != "" and
          (arity == 1 or (is_integer(entry[:arity]) and entry.arity >= 0))

      _ ->
        false
    end)
  end

  defp registry?(_, _), do: false

  defp schema?(:any), do: true

  defp schema?(map) when is_map(map) and not is_struct(map),
    do: Enum.all?(map, fn {key, t} -> is_binary(key) and valid_type?(t) end)

  defp schema?(_), do: false

  defp valid_type?(%{type: t} = spec),
    do:
      valid_type?(t) and Map.keys(spec) -- [:type, :required, :nullable] == [] and
        is_boolean(Map.get(spec, :nullable, false)) and
        is_boolean(Map.get(spec, :required, false))

  defp valid_type?({:list, t}), do: valid_type?(t)

  defp valid_type?(t),
    do: t in [:any, :string, :integer, :number, :decimal, :boolean, :map, :list, :date, :datetime]

  @doc false
  def compile_input_schema(:any), do: :any

  def compile_input_schema(schema) when is_map(schema) do
    groups = Enum.group_by(schema, fn {key, _} -> hd(String.split(key, ".", parts: 2)) end)

    entries =
      Map.new(groups, fn
        {key, [{k, spec}]} when k == key ->
          {key, {:leaf, spec}}

        {key, fields} ->
          if Map.has_key?(schema, key) do
            {key, :conflict}
          else
            prefix = key <> "."

            sub_schema =
              Map.new(fields, fn {k, t} -> {String.replace_prefix(k, prefix, ""), t} end)

            {key, {:nested, compile_input_schema(sub_schema)}}
          end
      end)

    required_leaves =
      for {key, {:leaf, %{required: true}}} <- entries, do: key

    nested_keys =
      for {key, {:nested, _}} <- entries, do: key

    conflict_keys =
      for {key, :conflict} <- entries, do: key

    %{
      entries: entries,
      required_leaves: required_leaves,
      nested_keys: nested_keys,
      conflict_keys: conflict_keys
    }
  end

  def outcome_errors(value, %{formulas: true, outcomes: schema}, path) when is_map(schema) do
    schema =
      Enum.reduce(value, schema, fn
        {key, %{"$formula" => _}}, acc ->
          if Map.has_key?(acc, key), do: Map.put(acc, key, :any), else: acc

        {key, %{"$literal" => _}}, acc ->
          if Map.has_key?(acc, key), do: Map.put(acc, key, :any), else: acc

        _, acc ->
          acc
      end)

    errors(value, schema, path)
  end

  def outcome_errors(value, c, path), do: errors(value, c.outcomes, path)

  def errors(_, :any, _), do: []

  def errors(value, schema, path) do
    missing =
      for {name, %{required: true}} <- schema,
          not Map.has_key?(value, name),
          do: %{pointer: SafeDocument.pointer(path, name), code: :required}

    missing ++
      Enum.flat_map(value, fn {key, item} ->
        case Map.fetch(schema, key) do
          :error ->
            [%{pointer: SafeDocument.pointer(path, key), code: :unknown_field}]

          {:ok, spec} ->
            if fits?(item, spec),
              do: [],
              else: [%{pointer: SafeDocument.pointer(path, key), code: :type_mismatch}]
        end
      end)
  end

  defp fits?(_, :any), do: true
  defp fits?(nil, %{nullable: true}), do: true
  defp fits?(value, %{type: type}), do: fits?(value, type)
  defp fits?(v, :integer), do: is_integer(v)
  defp fits?(v, :number), do: is_number(v)
  defp fits?(v, :boolean), do: is_boolean(v)
  defp fits?(v, :string), do: is_binary(v)

  defp fits?(v, :decimal),
    do: is_struct(v, Decimal) or Comparison.valid_decimal_text?(v)

  defp fits?(v, :date),
    do: is_struct(v, Date) or (is_binary(v) and match?({:ok, _}, Date.from_iso8601(v)))

  defp fits?(v, :datetime),
    do: is_struct(v, DateTime) or (is_binary(v) and match?({:ok, _, _}, DateTime.from_iso8601(v)))

  defp fits?(v, :list), do: is_list(v)
  defp fits?(v, {:list, type}), do: is_list(v) and Enum.all?(v, &fits?(&1, type))
  defp fits?(v, :map), do: is_map(v) and not is_struct(v)

  def candidate(value, plan) when is_map(value) and not is_struct(value) do
    limits = plan.contract.limits

    {value, _changed?, _remaining} =
      prepare_value(value, [], limits.depth, limits.nodes, limits.bytes, limits)

    downcase_fields = Map.get(plan, :norm_downcase) || Enum.uniq(plan.ruleset.normalize.downcase)
    date_fields = Map.get(plan, :norm_dates) || Enum.uniq(plan.ruleset.normalize.dates)

    with {:ok, value} <- downcase(value, downcase_fields, limits) do
      value = apply_dates(date_fields, value)

      compiled_schema =
        case Map.fetch(plan, :input_schema) do
          {:ok, schema} when schema != nil -> schema
          _ -> compile_input_schema(plan.contract.inputs)
        end

      case check_compiled_inputs(value, compiled_schema, "", []) do
        [] -> {:ok, value}
        errors -> diagnostics(errors, limits.errors)
      end
    end
  catch
    {:candidate, path, code} -> {:error, [%{pointer: path, code: code}]}
  end

  def candidate(_, _), do: {:error, [%{pointer: "", code: :invalid_candidate}]}

  def diagnostics(errors, limit) do
    errors = Enum.sort_by(Enum.uniq(errors), &{&1.pointer, &1.code})

    if length(errors) > limit do
      {:error, List.update_at(Enum.take(errors, limit), -1, &Map.put(&1, :truncated, true))}
    else
      {:error, errors}
    end
  end

  defp downcase(value, [], _), do: {:ok, value}

  defp downcase(value, fields, limits) do
    {normalized, grew?} = apply_downcase(fields, value, false)

    if grew? do
      with :ok <- SafeDocument.validate(normalized, limits), do: {:ok, normalized}
    else
      {:ok, normalized}
    end
  end

  defp apply_downcase([], map, grew?), do: {map, grew?}

  defp apply_downcase([key | rest], map, grew?) do
    case Map.fetch(map, key) do
      :error ->
        apply_downcase(rest, map, grew?)

      {:ok, nil} ->
        apply_downcase(rest, map, grew?)

      {:ok, v} when is_binary(v) ->
        folded = Comparison.fold_trim(v)

        if folded === v do
          apply_downcase(rest, map, grew?)
        else
          # Only non-ASCII expansions (e.g. Unicode case folding) can increase byte size.
          expanded? = grew? or byte_size(folded) > byte_size(v)
          apply_downcase(rest, Map.put(map, key, folded), expanded?)
        end

      _ ->
        reject(SafeDocument.pointer("", key), :type_mismatch)
    end
  end

  defp apply_dates([], map), do: map

  defp apply_dates([key | rest], map) do
    case Map.fetch(map, key) do
      :error ->
        apply_dates(rest, map)

      {:ok, nil} ->
        apply_dates(rest, map)

      {:ok, v} when is_binary(v) ->
        case Date.from_iso8601(Comparison.fast_trim(v)) do
          {:ok, date} -> apply_dates(rest, Map.put(map, key, date))
          _ -> reject(SafeDocument.pointer("", key), :invalid_date)
        end

      _ ->
        reject(SafeDocument.pointer("", key), :type_mismatch)
    end
  end

  defp check_compiled_inputs(_value, :any, _path, acc), do: acc

  defp check_compiled_inputs(value, schema, path, acc) do
    entries = schema.entries

    acc =
      check_candidate_entries(:maps.next(:maps.iterator(value)), entries, path, acc)

    acc =
      check_missing_required(schema.required_leaves, value, path, acc)

    acc =
      check_missing_nested(schema.nested_keys, entries, value, path, acc)

    check_missing_conflicts(schema.conflict_keys, value, path, acc)
  end

  defp check_candidate_entries(:none, _entries, _path, acc), do: acc

  defp check_candidate_entries({key, item, iter}, entries, path, acc) do
    acc =
      case Map.fetch(entries, key) do
        :error ->
          [%{pointer: SafeDocument.pointer(path, key), code: :unknown_field} | acc]

        {:ok, {:leaf, spec}} ->
          if fits?(item, spec) do
            acc
          else
            [%{pointer: SafeDocument.pointer(path, key), code: :type_mismatch} | acc]
          end

        {:ok, {:nested, child_schema}} ->
          p = SafeDocument.pointer(path, key)

          if is_map(item) and not is_struct(item) do
            check_compiled_inputs(item, child_schema, p, acc)
          else
            [%{pointer: p, code: :type_mismatch} | acc]
          end

        {:ok, :conflict} ->
          [%{pointer: SafeDocument.pointer(path, key), code: :type_mismatch} | acc]
      end

    check_candidate_entries(:maps.next(iter), entries, path, acc)
  end

  defp check_missing_required([], _value, _path, acc), do: acc

  defp check_missing_required([key | rest], value, path, acc) do
    acc =
      if :maps.is_key(key, value) do
        acc
      else
        [%{pointer: SafeDocument.pointer(path, key), code: :required} | acc]
      end

    check_missing_required(rest, value, path, acc)
  end

  defp check_missing_nested([], _entries, _value, _path, acc), do: acc

  defp check_missing_nested([key | rest], entries, value, path, acc) do
    acc =
      if :maps.is_key(key, value) do
        acc
      else
        {:nested, child_schema} = Map.fetch!(entries, key)
        check_compiled_inputs(%{}, child_schema, SafeDocument.pointer(path, key), acc)
      end

    check_missing_nested(rest, entries, value, path, acc)
  end

  defp check_missing_conflicts([], _value, _path, acc), do: acc

  defp check_missing_conflicts([key | rest], value, path, acc) do
    acc =
      if :maps.is_key(key, value) do
        acc
      else
        [%{pointer: SafeDocument.pointer(path, key), code: :type_mismatch} | acc]
      end

    check_missing_conflicts(rest, value, path, acc)
  end

  # Single-pass candidate stringify + SafeDocument validation.
  # Preserves original maps/lists without allocation when keys are already strings.
  defp prepare_value(_, path, _depth, nodes, _bytes, _limits) when nodes <= 0,
    do: reject(path, :node_limit)

  defp prepare_value(v, path, depth, _nodes, _bytes, _limits)
       when depth <= 0 and (is_list(v) or is_map(v)),
       do: reject(path, :depth_limit)

  defp prepare_value(map, path, depth, nodes, bytes, limits) when is_map(map) do
    if :maps.is_key(:__struct__, map), do: reject(path, :invalid_json)
    if map_size(map) > limits.collection, do: reject(path, :collection_limit)

    bytes = bytes - 2
    if bytes < 0, do: reject(path, :byte_limit)

    prepare_map(
      :maps.next(:maps.iterator(map)),
      map,
      path,
      depth - 1,
      nodes - 1,
      bytes,
      true,
      false,
      [],
      limits
    )
  end

  defp prepare_value(list, path, depth, nodes, bytes, limits) when is_list(list) do
    bytes = bytes - 2
    if bytes < 0, do: reject(path, :byte_limit)
    prepare_list(list, list, path, depth - 1, nodes - 1, bytes, 0, false, [], limits)
  end

  defp prepare_value(:duplicate, path, _depth, _nodes, _bytes, _limits),
    do: reject(path, :duplicate_key)

  defp prepare_value(v, path, _depth, nodes, bytes, limits) when is_binary(v) do
    if byte_size(v) > limits.string_bytes, do: reject(path, :string_limit)
    if not String.valid?(v), do: reject(path, :invalid_json)
    bytes = bytes - SafeDocument.encoded_size(v)
    if bytes < 0, do: reject(path, :byte_limit)
    {v, false, {nodes - 1, bytes}}
  end

  defp prepare_value(v, path, _depth, nodes, bytes, _limits)
       when is_integer(v) and v >= -@small_int_limit and v <= @small_int_limit do
    bytes = bytes - SafeDocument.encoded_size(v)
    if bytes < 0, do: reject(path, :byte_limit)
    {v, false, {nodes - 1, bytes}}
  end

  defp prepare_value(v, path, _depth, nodes, bytes, _limits) when is_integer(v) do
    if byte_size(:binary.encode_unsigned(abs(v))) > 426 or
         byte_size(Integer.to_string(v)) > 1024,
       do: reject(path, :number_limit)

    bytes = bytes - SafeDocument.encoded_size(v)
    if bytes < 0, do: reject(path, :byte_limit)
    {v, false, {nodes - 1, bytes}}
  end

  defp prepare_value(true, path, _depth, nodes, bytes, _limits) do
    bytes = bytes - 4
    if bytes < 0, do: reject(path, :byte_limit)
    {true, false, {nodes - 1, bytes}}
  end

  defp prepare_value(false, path, _depth, nodes, bytes, _limits) do
    bytes = bytes - 5
    if bytes < 0, do: reject(path, :byte_limit)
    {false, false, {nodes - 1, bytes}}
  end

  defp prepare_value(nil, path, _depth, nodes, bytes, _limits) do
    bytes = bytes - 4
    if bytes < 0, do: reject(path, :byte_limit)
    {nil, false, {nodes - 1, bytes}}
  end

  defp prepare_value(v, path, _depth, nodes, bytes, _limits) when is_float(v) do
    bytes = bytes - SafeDocument.encoded_size(v)
    if bytes < 0, do: reject(path, :byte_limit)
    {v, false, {nodes - 1, bytes}}
  end

  defp prepare_value(_v, path, _depth, _nodes, _bytes, _limits), do: reject(path, :invalid_json)

  defp prepare_map(:none, orig, _path, _depth, nodes, bytes, _first?, false, _pairs, _limits) do
    {orig, false, {nodes, bytes}}
  end

  defp prepare_map(:none, _orig, _path, _depth, nodes, bytes, _first?, true, pairs, _limits) do
    {:maps.from_list(pairs), true, {nodes, bytes}}
  end

  defp prepare_map(
         {raw_key, raw_item, iter},
         orig,
         path,
         depth,
         nodes,
         bytes,
         first?,
         changed?,
         pairs,
         limits
       ) do
    {key, key_changed?} =
      cond do
        is_binary(raw_key) ->
          {raw_key, false}

        is_atom(raw_key) ->
          str = Atom.to_string(raw_key)
          if :maps.is_key(str, orig), do: reject([str | path], :ambiguous_key)
          {str, true}

        true ->
          reject(path, :invalid_key)
      end

    if byte_size(key) > limits.string_bytes or not String.valid?(key) do
      reject(path, :invalid_key)
    end

    sep = if first?, do: 1, else: 2
    bytes = bytes - (SafeDocument.encoded_size(key) + sep)
    if bytes < 0, do: reject(path, :byte_limit)

    {val, val_changed?, {nodes, bytes}} =
      prepare_value(raw_item, [key | path], depth, nodes, bytes, limits)

    now_changed? = changed? or key_changed? or val_changed?

    pairs =
      if now_changed? do
        if changed? do
          [{key, val} | pairs]
        else
          # Materialize previously unchanged entries before this point only if something changed.
          materialize_prior(orig, raw_key, key, val)
        end
      else
        pairs
      end

    prepare_map(
      :maps.next(iter),
      orig,
      path,
      depth,
      nodes,
      bytes,
      false,
      now_changed?,
      pairs,
      limits
    )
  end

  defp materialize_prior(orig, current_raw_key, new_key, new_val) do
    materialize_until(:maps.next(:maps.iterator(orig)), current_raw_key, [{new_key, new_val}])
  end

  defp materialize_until(:none, _stop_key, acc), do: acc
  defp materialize_until({stop_key, _v, _iter}, stop_key, acc), do: acc

  defp materialize_until({k, v, iter}, stop_key, acc) do
    materialize_until(:maps.next(iter), stop_key, [{k, v} | acc])
  end

  defp prepare_list([], orig, _path, _depth, nodes, bytes, _idx, false, _acc, _limits) do
    {orig, false, {nodes, bytes}}
  end

  defp prepare_list([], _orig, _path, _depth, nodes, bytes, _idx, true, acc, _limits) do
    {Enum.reverse(acc), true, {nodes, bytes}}
  end

  defp prepare_list(
         [raw_item | rest],
         orig,
         path,
         depth,
         nodes,
         bytes,
         idx,
         changed?,
         acc,
         limits
       ) do
    if idx >= limits.collection, do: reject(path, :collection_limit)
    bytes = if idx == 0, do: bytes, else: bytes - 1
    if bytes < 0, do: reject(path, :byte_limit)

    {val, val_changed?, {nodes, bytes}} =
      prepare_value(raw_item, [idx | path], depth, nodes, bytes, limits)

    now_changed? = changed? or val_changed?

    acc =
      if now_changed? do
        if changed? do
          [val | acc]
        else
          [val | Enum.reverse(Enum.take(orig, idx))]
        end
      else
        acc
      end

    prepare_list(rest, orig, path, depth, nodes, bytes, idx + 1, now_changed?, acc, limits)
  end

  defp prepare_list(_, _orig, path, _depth, _nodes, _bytes, _idx, _changed?, _acc, _limits) do
    reject(path, :invalid_json)
  end

  defp reject(segments, code) when is_list(segments),
    do: reject(SafeDocument.path(segments), code)

  defp reject(path, code), do: throw({:candidate, path, code})
end
