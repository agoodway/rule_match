defmodule RuleMatch.Comparison do
  @moduledoc false

  @operators [:eq, :neq, :gt, :gte, :lt, :lte]
  def operators, do: @operators

  # Unlike Erlang term ordering, comparisons only apply within compatible domains.
  def compare(op, left, right) when op in @operators do
    case order(value(left), value(right)) do
      :invalid -> false
      order -> accepts?(op, order)
    end
  end

  def compare(_, _, _), do: false

  # Managed ordering distinguishes incompatible domains from a false predicate.
  def checked(op, left, right, spec) do
    result =
      if spec == :decimal or match?(%{type: :decimal}, spec) or is_struct(left, Decimal) do
        with {:ok, a} <- decimal(left), {:ok, b} <- decimal(right), do: Decimal.compare(a, b)
      else
        order(value(left), value(right))
      end

    if result == :invalid, do: :invalid, else: accepts?(op, result)
  end

  defp decimal(%Decimal{} = n), do: {:ok, n}
  defp decimal(n) when is_integer(n), do: {:ok, Decimal.new(n)}

  # Keep the same bounded fixed-point representation across Decimal 2 and 3.
  defp decimal(text) when is_binary(text) and byte_size(text) <= 146 do
    case Regex.run(~r/\A(-?)([0-9]+)(?:\.([0-9]{1,48}))?\z/, text, capture: :all_but_first) do
      [sign, whole] -> decimal_parts(sign, whole, "")
      [sign, whole, fraction] -> decimal_parts(sign, whole, fraction)
      _ -> :invalid
    end
  end

  defp decimal(_), do: :invalid

  defp decimal_parts(sign, whole, fraction) do
    coefficient = String.to_integer(whole <> fraction)

    if coefficient < Integer.pow(10, 96) do
      {:ok, Decimal.new(if(sign == "-", do: -1, else: 1), coefficient, -byte_size(fraction))}
    else
      :invalid
    end
  end

  def fields(op, left, right, context) when op in [:eq, :neq] do
    case {value(left), value(right)} do
      {{:string, left}, {:string, right}} ->
        equal =
          if Map.get(context, :case_sensitive, false),
            do: left == right,
            else: String.downcase(String.trim(left)) == String.downcase(String.trim(right))

        if op == :eq, do: equal, else: not equal

      {:invalid, :invalid} ->
        compatible =
          (is_boolean(left) and is_boolean(right)) or
            (is_list(left) and is_list(right)) or
            (is_map(left) and not is_struct(left) and is_map(right) and not is_struct(right))

        compatible and if(op == :eq, do: left == right, else: left != right)

      _ ->
        compare(op, left, right)
    end
  end

  def fields(op, left, right, _context), do: compare(op, left, right)

  def timestamp(op, left, right) when op in @operators do
    case order(timestamp_value(left), timestamp_value(right)) do
      :invalid -> false
      order -> accepts?(op, order)
    end
  end

  def timestamp(_, _, _), do: false

  def valid_timestamp?(value), do: timestamp_value(value) != :invalid

  def interval?(from, to, %{type: type}), do: interval?(from, to, type)
  def interval?(nil, nil, :decimal), do: true
  def interval?(nil, to, :decimal), do: match?({:ok, _}, decimal(to))
  def interval?(from, nil, :decimal), do: match?({:ok, _}, decimal(from))
  def interval?(from, to, :decimal), do: checked(:lte, from, to, :decimal) == true
  def interval?(from, to, _), do: interval?(from, to)

  def interval?(from, to) do
    valid_bound?(from) and valid_bound?(to) and
      (is_nil(from) or is_nil(to) or compare(:lte, from, to))
  end

  def overlaps?(start, finish, from, to) do
    interval?(start, finish) and interval?(from, to) and
      compatible_bounds?([start, finish, from, to]) and
      (is_nil(start) or is_nil(to) or compare(:lte, start, to)) and
      (is_nil(from) or is_nil(finish) or compare(:lte, from, finish))
  end

  def length_of(value) when is_list(value), do: {:ok, length(value)}
  def length_of(value) when is_binary(value), do: {:ok, String.length(value)}
  def length_of(value) when is_map(value) and not is_struct(value), do: {:ok, map_size(value)}
  def length_of(_), do: :invalid

  defp valid_bound?(nil), do: true
  defp valid_bound?(bound), do: value(bound) != :invalid

  defp compatible_bounds?(bounds) do
    case Enum.reject(bounds, &is_nil/1) do
      [] -> true
      [first | rest] -> Enum.all?(rest, &(order(value(first), value(&1)) != :invalid))
    end
  end

  defp value(%Date{} = date), do: {:date, date}
  defp value(%DateTime{} = datetime), do: {:datetime, datetime}
  defp value(%NaiveDateTime{} = datetime), do: {:naive_datetime, datetime}
  defp value(value) when is_number(value), do: {:number, value}

  defp value(value) when is_binary(value) do
    trimmed = String.trim(value)

    case Date.from_iso8601(trimmed) do
      {:ok, date} ->
        {:date, date}

      _ ->
        case timestamp_value(trimmed) do
          :invalid -> {:string, value}
          datetime -> datetime
        end
    end
  end

  defp value(_), do: :invalid

  defp timestamp_value(%DateTime{} = datetime), do: {:datetime, datetime}
  defp timestamp_value(%NaiveDateTime{} = datetime), do: {:naive_datetime, datetime}

  defp timestamp_value(value) when is_binary(value) do
    case DateTime.from_iso8601(String.trim(value)) do
      {:ok, datetime, _offset} ->
        {:datetime, datetime}

      {:error, :missing_offset} ->
        case NaiveDateTime.from_iso8601(String.trim(value)) do
          {:ok, datetime} -> {:naive_datetime, datetime}
          _ -> :invalid
        end

      _ ->
        :invalid
    end
  end

  defp timestamp_value(_), do: :invalid

  defp order({:date, left}, {:date, right}), do: Date.compare(left, right)
  defp order({:datetime, left}, {:datetime, right}), do: DateTime.compare(left, right)

  defp order({:naive_datetime, left}, {:naive_datetime, right}),
    do: NaiveDateTime.compare(left, right)

  defp order({type, left}, {type, right}) when type in [:number, :string] do
    cond do
      left == right -> :eq
      left < right -> :lt
      true -> :gt
    end
  end

  defp order(_, _), do: :invalid

  defp accepts?(:eq, order), do: order == :eq
  defp accepts?(:neq, order), do: order != :eq
  defp accepts?(:gt, order), do: order == :gt
  defp accepts?(:gte, order), do: order in [:gt, :eq]
  defp accepts?(:lt, order), do: order == :lt
  defp accepts?(:lte, order), do: order in [:lt, :eq]
end
