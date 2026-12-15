defmodule RuleMatch.Contract do
  @moduledoc """
  Host-only constraints for external definitions. Schemas are string-keyed
  type maps or :any. Fields are optional unless declared required. Limits
  can tighten the built-in ceilings. Registries never come from documents.
  """
  alias RuleMatch.SafeDocument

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
        pointer = SafeDocument.pointer(path, key)

        case Map.fetch(schema, key) do
          :error ->
            [%{pointer: pointer, code: :unknown_field}]

          {:ok, spec} ->
            if fits?(item, spec), do: [], else: [%{pointer: pointer, code: :type_mismatch}]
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
    do: is_struct(v, Decimal) or (is_binary(v) and Regex.match?(~r/\A-?[0-9]+(?:\.[0-9]+)?\z/, v))

  defp fits?(v, :date),
    do: is_struct(v, Date) or (is_binary(v) and match?({:ok, _}, Date.from_iso8601(v)))

  defp fits?(v, :datetime),
    do: is_struct(v, DateTime) or (is_binary(v) and match?({:ok, _, _}, DateTime.from_iso8601(v)))

  defp fits?(v, :list), do: is_list(v)
  defp fits?(v, {:list, type}), do: is_list(v) and Enum.all?(v, &fits?(&1, type))
  defp fits?(v, :map), do: is_map(v) and not is_struct(v)

  def candidate(value, plan) when is_map(value) and not is_struct(value) do
    limits = plan.contract.limits
    {value, _} = stringify(value, [], limits.depth, limits.nodes, limits)

    spec = plan.ruleset.normalize

    with :ok <- SafeDocument.validate(value, limits),
         {:ok, value} <- downcase(value, spec.downcase, limits) do
      value = Enum.reduce(Enum.uniq(spec.dates), value, &normalize(&1, &2, :date))

      case input_errors(value, plan.contract.inputs, "") do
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
    normalized = Enum.reduce(Enum.uniq(fields), value, &normalize(&1, &2, :downcase))
    with :ok <- SafeDocument.validate(normalized, limits), do: {:ok, normalized}
  end

  defp input_errors(_, :any, _), do: []

  defp input_errors(value, schema, path) do
    groups = Enum.group_by(schema, fn {key, _} -> hd(String.split(key, ".", parts: 2)) end)

    Enum.flat_map(Map.keys(Map.merge(value, groups)), fn key ->
      p = SafeDocument.pointer(path, key)

      case Map.get(groups, key) do
        nil ->
          [%{pointer: p, code: :unknown_field}]

        [{^key, type}] ->
          errors(Map.take(value, [key]), %{key => type}, path)

        fields ->
          child = Map.get(value, key, %{})

          if is_map(child) and not is_struct(child) and not Map.has_key?(schema, key) do
            input_errors(
              child,
              Map.new(fields, fn {k, t} -> {String.replace_prefix(k, key <> ".", ""), t} end),
              p
            )
          else
            [%{pointer: p, code: :type_mismatch}]
          end
      end
    end)
  end

  defp normalize(key, map, kind) do
    case Map.fetch(map, key) do
      :error ->
        map

      {:ok, nil} ->
        map

      {:ok, v} when is_binary(v) and kind == :downcase ->
        Map.put(map, key, String.downcase(String.trim(v)))

      {:ok, v} when is_binary(v) ->
        case Date.from_iso8601(String.trim(v)) do
          {:ok, date} -> Map.put(map, key, date)
          _ -> reject(SafeDocument.pointer("", key), :invalid_date)
        end

      _ ->
        reject(SafeDocument.pointer("", key), :type_mismatch)
    end
  end

  defp stringify(_, path, _, n, _) when n <= 0, do: reject(path, :node_limit)

  defp stringify(v, path, depth, _, _) when depth <= 0 and (is_list(v) or is_map(v)),
    do: reject(path, :depth_limit)

  defp stringify(v, path, d, n, l) when is_map(v) and not is_struct(v) do
    if map_size(v) > l.collection, do: reject(path, :collection_limit)

    Enum.reduce(v, {%{}, n - 1}, fn {key, item}, {acc, left} ->
      key = if is_atom(key), do: Atom.to_string(key), else: key

      if not is_binary(key) or byte_size(key) > l.string_bytes or not String.valid?(key),
        do: reject(path, :invalid_key)

      p = [key | path]
      if Map.has_key?(acc, key), do: reject(p, :ambiguous_key)
      {value, left} = stringify(item, p, d - 1, left, l)
      {Map.put(acc, key, value), left}
    end)
  end

  defp stringify(v, path, d, n, l) when is_list(v) do
    if not bounded?(v, l.collection), do: reject(path, :collection_limit)

    Enum.map_reduce(Enum.with_index(v), n - 1, fn {item, i}, left ->
      stringify(item, [i | path], d - 1, left, l)
    end)
  end

  defp stringify(v, _, _, n, _), do: {v, n - 1}
  defp bounded?([], _), do: true
  defp bounded?([_ | tail], n) when n > 0, do: bounded?(tail, n - 1)
  defp bounded?(_, _), do: false

  defp reject(segments, code) when is_list(segments),
    do: reject(SafeDocument.path(segments), code)

  defp reject(path, code), do: throw({:candidate, path, code})
end
