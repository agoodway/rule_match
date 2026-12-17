defmodule RuleMatch.Composition do
  @moduledoc """
  Combines selected results in rank order. Aggregate fields map names to operator
  strings, except averages which use a map with op, scale (0..28) and rounding.
  Append and unique concatenate arrays one level. Count includes explicit nulls.
  Decimal aggregates and averages return normal decimal strings.
  """

  @operators ~w(sum min max count any all append unique first last)
  @rounding Map.new(
              ~w(up down ceiling floor half_up half_down half_even)a,
              &{Atom.to_string(&1), &1}
            )

  def validate(nil, _registry), do: []

  def validate(%{"mode" => mode} = spec, _) when mode in ["collect", "merge"] do
    extra_keys(spec, ["mode"])
  end

  def validate(%{"mode" => "aggregate"} = spec, _) do
    errors =
      case spec["fields"] do
        fields when is_map(fields) and not is_struct(fields) and map_size(fields) > 0 ->
          for {field, op} <- Enum.sort(fields), not valid_field?(field, op) do
            error(field_path(field), :invalid_aggregate)
          end

        _ ->
          [error("/composition/fields", :invalid_fields)]
      end

    extra_keys(spec, ["mode", "fields"]) ++ errors
  end

  def validate(%{"mode" => "custom"} = spec, registry) do
    name = spec["name"]
    version = spec["version"]

    errors =
      case Map.get(registry, name) do
        %{version: ^version, function: fun}
        when is_binary(name) and name != "" and is_binary(version) and version != "" and
               is_function(fun, 1) ->
          []

        _ ->
          [error("/composition/name", :invalid_reducer)]
      end

    extra_keys(spec, ["mode", "name", "version"]) ++ errors
  end

  def validate(_, _), do: [error("/composition/mode", :invalid_composition)]

  defp valid_field?(field, _) when not is_binary(field) or field == "", do: false

  defp valid_field?(_, %{"op" => "average", "scale" => scale, "rounding" => mode} = policy),
    do: map_size(policy) == 3 and scale in 0..28 and Map.has_key?(@rounding, mode)

  defp valid_field?(_, op), do: op in @operators

  defp extra_keys(spec, allowed) do
    for key <- Enum.sort(Map.keys(spec) -- allowed) do
      error("/composition" <> segment(key), :unknown_field)
    end
  end

  defp error(pointer, code), do: %{pointer: pointer, code: code}
  defp field_path(field), do: "/composition/fields" <> segment(field)

  defp segment(key) when is_binary(key),
    do: "/" <> (key |> String.replace("~", "~0") |> String.replace("/", "~1"))

  defp segment(_), do: ""

  def compose(spec, selected, registry) do
    case validate(spec, registry) do
      [] -> reduce_selected(spec || %{"mode" => "collect"}, selected, registry)
      errors -> {:error, errors}
    end
  end

  @doc false
  def compose_validated(nil, selected, registry),
    do: reduce_selected(%{"mode" => "collect"}, selected, registry)

  def compose_validated(spec, selected, registry),
    do: reduce_selected(spec, selected, registry)

  defp reduce_selected(%{"mode" => "collect"}, selected, _),
    do: {:ok, Enum.map(selected, & &1.outcome)}

  defp reduce_selected(%{"mode" => "merge"}, selected, _),
    do: {:ok, Enum.reduce(selected, %{}, fn row, acc -> Map.merge(row.outcome, acc) end)}

  defp reduce_selected(%{"mode" => "custom", "name" => name}, selected, registry) do
    result = registry[name].function.(selected)

    if is_map(result) and not is_struct(result) and json_value?(result),
      do: {:ok, result},
      else: reducer_error()
  catch
    _, _ -> reducer_error()
  end

  defp reduce_selected(%{"mode" => "aggregate", "fields" => fields}, selected, _) do
    contributions = collect_contributions(selected, fields, %{})

    Enum.reduce_while(Enum.sort(contributions), {:ok, %{}}, fn {field, rev_values}, {:ok, acc} ->
      case aggregate(Map.fetch!(fields, field), Enum.reverse(rev_values)) do
        {:ok, value} -> {:cont, {:ok, Map.put(acc, field, value)}}
        :invalid -> {:halt, {:error, [error(field_path(field), :incompatible_values)]}}
      end
    end)
  end

  defp collect_contributions([], _fields, acc), do: acc

  defp collect_contributions([%{outcome: outcome} | rest], fields, acc) do
    acc =
      add_outcome_fields(:maps.next(:maps.iterator(outcome)), fields, acc)

    collect_contributions(rest, fields, acc)
  end

  defp add_outcome_fields(:none, _fields, acc), do: acc

  defp add_outcome_fields({field, value, iter}, fields, acc) do
    acc =
      if :maps.is_key(field, fields) do
        case acc do
          %{^field => existing} -> Map.put(acc, field, [value | existing])
          _ -> Map.put(acc, field, [value])
        end
      else
        acc
      end

    add_outcome_fields(:maps.next(iter), fields, acc)
  end

  defp reducer_error, do: {:error, [error("/composition", :invalid_reducer_result)]}

  defp json_value?(map) when is_map(map) and not is_struct(map),
    do:
      Enum.all?(map, fn {key, value} ->
        is_binary(key) and String.valid?(key) and json_value?(value)
      end)

  defp json_value?(list) when is_list(list), do: Enum.all?(list, &json_value?/1)
  defp json_value?(s) when is_binary(s), do: String.valid?(s)
  defp json_value?(value), do: is_number(value) or is_boolean(value) or is_nil(value)

  defp aggregate("first", [value | _]), do: {:ok, value}
  defp aggregate("last", values), do: {:ok, List.last(values)}
  defp aggregate("count", values), do: {:ok, length(values)}

  defp aggregate(op, values) when op in ["any", "all"] do
    if Enum.all?(values, &is_boolean/1) do
      {:ok, if(op == "any", do: Enum.any?(values), else: Enum.all?(values))}
    else
      :invalid
    end
  end

  defp aggregate(op, values) when op in ["append", "unique"] do
    if Enum.all?(values, &is_list/1) do
      flat = Enum.concat(values)
      {:ok, if(op == "unique", do: Enum.uniq(flat), else: flat)}
    else
      :invalid
    end
  end

  defp aggregate(op, values) do
    case classify_numeric(values, false, false) do
      :invalid ->
        :invalid

      {true, true} ->
        :invalid

      {has_decimal?, _has_float?} ->
        cond do
          is_map(op) or has_decimal? -> decimal_result(op, values)
          op == "sum" -> {:ok, Enum.sum(values)}
          op == "min" -> {:ok, Enum.min(values)}
          op == "max" -> {:ok, Enum.max(values)}
        end
    end
  rescue
    _ in [ArithmeticError, Decimal.Error, ArgumentError] -> :invalid
  end

  defp classify_numeric([], has_dec?, has_flt?), do: {has_dec?, has_flt?}

  defp classify_numeric([%Decimal{coef: coef, exp: exp} | rest], _has_dec?, has_flt?)
       when is_integer(coef) and abs(exp) <= 1_000 do
    if has_flt?, do: :invalid, else: classify_numeric(rest, true, false)
  end

  defp classify_numeric([v | rest], has_dec?, _has_flt?) when is_float(v) do
    if has_dec?, do: :invalid, else: classify_numeric(rest, false, true)
  end

  defp classify_numeric([v | rest], has_dec?, has_flt?) when is_integer(v) do
    classify_numeric(rest, has_dec?, has_flt?)
  end

  defp classify_numeric(_, _, _), do: :invalid

  defp numeric?(%Decimal{coef: coef, exp: exp}), do: is_integer(coef) and abs(exp) <= 1_000
  defp numeric?(value), do: is_number(value)

  defp decimal_result(op, values) do
    {decimals_rev, count, max_digits, max_places} =
      convert_decimals(values, [], 0, 0, 0)

    decimals = Enum.reverse(decimals_rev)

    # Allow all aligned digits and carry digits, plus guard digits for division
    # by the contribution count before rounding once to the requested scale.
    precision = max_digits + max_places + 2 * digit_count(count) + 30

    Decimal.Context.with(%Decimal.Context{precision: precision}, fn ->
      value =
        case op do
          "min" ->
            Enum.min(decimals, Decimal)

          "max" ->
            Enum.max(decimals, Decimal)

          "sum" ->
            Enum.reduce(decimals, &Decimal.add/2)

          %{"op" => "average", "scale" => scale, "rounding" => rounding} ->
            decimals
            |> Enum.reduce(&Decimal.add/2)
            |> Decimal.div(count)
            |> Decimal.round(scale, Map.fetch!(@rounding, rounding))
        end

      if numeric?(value), do: {:ok, Decimal.to_string(value, :normal)}, else: :invalid
    end)
  end

  defp convert_decimals([], acc, count, max_d, max_p), do: {acc, count, max_d, max_p}

  defp convert_decimals([v | rest], acc, count, max_d, max_p) do
    d =
      case v do
        %Decimal{} = dec -> dec
        f when is_float(f) -> Decimal.from_float(f)
        n -> Decimal.new(n)
      end

    digits = digit_count(d.coef) + max(0, d.exp)
    places = max(0, -d.exp)

    convert_decimals(
      rest,
      [d | acc],
      count + 1,
      max(max_d, digits),
      max(max_p, places)
    )
  end

  defp digit_count(n) when n < 10, do: 1
  defp digit_count(n) when n < 100, do: 2
  defp digit_count(n) when n < 1_000, do: 3
  defp digit_count(n) when n < 10_000, do: 4
  defp digit_count(n) when n < 100_000, do: 5
  defp digit_count(n) when n < 1_000_000, do: 6
  defp digit_count(n) when n < 10_000_000, do: 7
  defp digit_count(n) when n < 100_000_000, do: 8
  defp digit_count(n) when n < 1_000_000_000, do: 9
  defp digit_count(n), do: 9 + digit_count(div(n, 1_000_000_000))
end
