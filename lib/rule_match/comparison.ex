defmodule RuleMatch.Comparison do
  @moduledoc false

  @operators [:eq, :neq, :gt, :gte, :lt, :lte]
  @decimal_max_coef 1_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000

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
        with {:ok, a} <- parse_decimal(left),
             {:ok, b} <- parse_decimal(right),
             do: Decimal.compare(a, b)
      else
        order(value(left), value(right))
      end

    if result == :invalid, do: :invalid, else: accepts?(op, result)
  end

  @doc false
  def checked_decimal_parsed(op, left, {:ok, right_dec}) do
    case parse_decimal(left) do
      {:ok, left_dec} -> accepts?(op, Decimal.compare(left_dec, right_dec))
      :invalid -> :invalid
    end
  end

  def checked_decimal_parsed(_op, _left, :invalid), do: :invalid

  @doc false
  def checked_value_parsed(op, %Decimal{} = left, _right_parsed, raw_right) do
    case parse_decimal(raw_right) do
      {:ok, right_dec} -> accepts?(op, Decimal.compare(left, right_dec))
      :invalid -> :invalid
    end
  end

  def checked_value_parsed(op, left, right_parsed, _raw_right) do
    case order(value(left), right_parsed) do
      :invalid -> :invalid
      ord -> accepts?(op, ord)
    end
  end

  @doc false
  def parse_decimal(%Decimal{} = n), do: {:ok, n}
  def parse_decimal(n) when is_integer(n), do: {:ok, Decimal.new(n)}

  # Keep the same bounded fixed-point representation across Decimal 2 and 3.
  def parse_decimal(text)
      when is_binary(text) and byte_size(text) > 0 and byte_size(text) <= 146 do
    case text do
      <<"-", rest::binary>> -> scan_whole(rest, -1, 0, false)
      rest -> scan_whole(rest, 1, 0, false)
    end
  end

  def parse_decimal(_), do: :invalid

  @doc false
  def valid_decimal_text?(text) when is_binary(text) and byte_size(text) > 0 do
    case text do
      <<"-", rest::binary>> -> valid_dec_whole?(rest, false)
      rest -> valid_dec_whole?(rest, false)
    end
  end

  def valid_decimal_text?(_), do: false

  defp valid_dec_whole?(<<c, rest::binary>>, _) when c in ?0..?9,
    do: valid_dec_whole?(rest, true)

  defp valid_dec_whole?(<<".", rest::binary>>, true), do: valid_dec_frac?(rest, false)
  defp valid_dec_whole?(<<>>, true), do: true
  defp valid_dec_whole?(_, _), do: false

  defp valid_dec_frac?(<<c, rest::binary>>, _) when c in ?0..?9,
    do: valid_dec_frac?(rest, true)

  defp valid_dec_frac?(<<>>, true), do: true
  defp valid_dec_frac?(_, _), do: false

  defp scan_whole(<<c, rest::binary>>, sign, coef, _) when c in ?0..?9 do
    scan_whole(rest, sign, coef * 10 + (c - ?0), true)
  end

  defp scan_whole(<<".", rest::binary>>, sign, coef, true) do
    scan_frac(rest, sign, coef, 0)
  end

  defp scan_whole(<<>>, sign, coef, true) do
    if coef < @decimal_max_coef do
      {:ok, Decimal.new(sign, coef, 0)}
    else
      :invalid
    end
  end

  defp scan_whole(_, _, _, _), do: :invalid

  defp scan_frac(<<c, rest::binary>>, sign, coef, frac_len)
       when c in ?0..?9 and frac_len < 48 do
    scan_frac(rest, sign, coef * 10 + (c - ?0), frac_len + 1)
  end

  defp scan_frac(<<>>, sign, coef, frac_len) when frac_len > 0 do
    if coef < @decimal_max_coef do
      {:ok, Decimal.new(sign, coef, -frac_len)}
    else
      :invalid
    end
  end

  defp scan_frac(_, _, _, _), do: :invalid

  def fields(op, left, right, context) when op in [:eq, :neq] do
    case {value(left), value(right)} do
      {{:string, left}, {:string, right}} ->
        equal =
          if Map.get(context, :case_sensitive, false),
            do: left == right,
            else: fold_trim(left) == fold_trim(right)

        if op == :eq, do: equal, else: not equal

      {:invalid, :invalid} ->
        compatible =
          (is_boolean(left) and is_boolean(right)) or
            (is_list(left) and is_list(right)) or
            (is_map(left) and not is_struct(left) and is_map(right) and not is_struct(right))

        compatible and if(op == :eq, do: left == right, else: left != right)

      {lval, rval} ->
        case order(lval, rval) do
          :invalid -> false
          ord -> accepts?(op, ord)
        end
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

  @doc false
  def timestamp_parsed(op, left, right_parsed) when op in @operators do
    case order(timestamp_value(left), right_parsed) do
      :invalid -> false
      ord -> accepts?(op, ord)
    end
  end

  def timestamp_parsed(_, _, _), do: false

  def valid_timestamp?(value), do: timestamp_value(value) != :invalid

  def interval?(from, to, %{type: type}), do: interval?(from, to, type)
  def interval?(nil, nil, :decimal), do: true
  def interval?(nil, to, :decimal), do: match?({:ok, _}, parse_decimal(to))
  def interval?(from, nil, :decimal), do: match?({:ok, _}, parse_decimal(from))
  def interval?(from, to, :decimal), do: checked(:lte, from, to, :decimal) == true
  def interval?(from, to, _), do: interval?(from, to)

  def interval?(from, to) do
    l = if is_nil(from), do: :nil_bound, else: value(from)
    r = if is_nil(to), do: :nil_bound, else: value(to)
    interval_parsed?(l, r)
  end

  defp interval_parsed?(:invalid, _), do: false
  defp interval_parsed?(_, :invalid), do: false
  defp interval_parsed?(:nil_bound, _), do: true
  defp interval_parsed?(_, :nil_bound), do: true
  defp interval_parsed?(l, r), do: accepts?(:lte, order(l, r))

  def overlaps?(start, finish, from, to) do
    f_val = if is_nil(from), do: :nil_bound, else: value(from)
    t_val = if is_nil(to), do: :nil_bound, else: value(to)
    interval_parsed?(f_val, t_val) and overlaps_parsed?(start, finish, f_val, t_val)
  end

  @doc false
  def overlaps_parsed?(start, finish, from_val, to_val) do
    s_val = if is_nil(start), do: :nil_bound, else: value(start)
    e_val = if is_nil(finish), do: :nil_bound, else: value(finish)

    interval_parsed?(s_val, e_val) and
      compatible_parsed_bounds?(s_val, e_val, from_val, to_val) and
      (s_val == :nil_bound or to_val == :nil_bound or accepts?(:lte, order(s_val, to_val))) and
      (from_val == :nil_bound or e_val == :nil_bound or accepts?(:lte, order(from_val, e_val)))
  end

  def length_of(value) when is_list(value), do: {:ok, length(value)}
  def length_of(value) when is_binary(value), do: {:ok, String.length(value)}
  def length_of(value) when is_map(value) and not is_struct(value), do: {:ok, map_size(value)}
  def length_of(_), do: :invalid

  defp compatible_parsed_bounds?(a, b, c, d) do
    first = first_bound(a, b, c, d)

    case first do
      :nil_bound ->
        true

      {tag, _} ->
        same_domain?(a, tag) and same_domain?(b, tag) and same_domain?(c, tag) and
          same_domain?(d, tag)
    end
  end

  defp first_bound(:nil_bound, b, c, d), do: first_bound(b, c, d)
  defp first_bound(a, _, _, _), do: a
  defp first_bound(:nil_bound, c, d), do: first_bound(c, d)
  defp first_bound(b, _, _), do: b
  defp first_bound(:nil_bound, d), do: d
  defp first_bound(c, _), do: c

  defp same_domain?(:nil_bound, _tag), do: true
  defp same_domain?({tag, _}, tag), do: true
  defp same_domain?(_, _), do: false

  @doc false
  def parse_value(v), do: value(v)

  @doc false
  def parse_timestamp(v), do: timestamp_value(v)

  defp value(%Date{} = date), do: {:date, date}
  defp value(%DateTime{} = datetime), do: {:datetime, datetime}
  defp value(%NaiveDateTime{} = datetime), do: {:naive_datetime, datetime}
  defp value(value) when is_number(value), do: {:number, value}

  defp value(value) when is_binary(value) do
    trimmed = fast_trim(value)

    if byte_size(trimmed) >= 10 and iso_date_prefix?(trimmed) do
      case Date.from_iso8601(trimmed) do
        {:ok, date} ->
          {:date, date}

        _ ->
          case parse_trimmed_timestamp(trimmed) do
            :invalid -> {:string, value}
            datetime -> datetime
          end
      end
    else
      {:string, value}
    end
  end

  defp value(_), do: :invalid

  defp timestamp_value(%DateTime{} = datetime), do: {:datetime, datetime}
  defp timestamp_value(%NaiveDateTime{} = datetime), do: {:naive_datetime, datetime}

  defp timestamp_value(value) when is_binary(value) do
    trimmed = fast_trim(value)

    if byte_size(trimmed) >= 10 and iso_date_prefix?(trimmed) do
      parse_trimmed_timestamp(trimmed)
    else
      :invalid
    end
  end

  defp timestamp_value(_), do: :invalid

  defp iso_date_prefix?(<<c, _::binary>>) when c in ?0..?9 or c == ?- or c == ?+, do: true
  defp iso_date_prefix?(_), do: false

  defp parse_trimmed_timestamp(trimmed) do
    case DateTime.from_iso8601(trimmed) do
      {:ok, datetime, _offset} ->
        {:datetime, datetime}

      {:error, :missing_offset} ->
        case NaiveDateTime.from_iso8601(trimmed) do
          {:ok, datetime} -> {:naive_datetime, datetime}
          _ -> :invalid
        end

      _ ->
        :invalid
    end
  end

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

  defp accepts?(_, :invalid), do: false
  defp accepts?(:eq, order), do: order == :eq
  defp accepts?(:neq, order), do: order != :eq
  defp accepts?(:gt, order), do: order == :gt
  defp accepts?(:gte, order), do: order in [:gt, :eq]
  defp accepts?(:lt, order), do: order == :lt
  defp accepts?(:lte, order), do: order in [:lt, :eq]

  @doc false
  def fast_trim(<<>>), do: <<>>

  def fast_trim(bin) when is_binary(bin) do
    first = :binary.first(bin)
    last = :binary.last(bin)

    if first > 32 and first < 127 and last > 32 and last < 127 do
      bin
    else
      String.trim(bin)
    end
  end

  @doc false
  def fast_downcase(<<>>), do: <<>>

  def fast_downcase(bin) when is_binary(bin) do
    case scan_ascii_case(bin, 0) do
      :already_lower -> bin
      :ascii_upper -> downcase_ascii(bin, <<>>)
      :unicode -> String.downcase(bin)
    end
  end

  @doc false
  def fold_trim(bin) when is_binary(bin) do
    bin |> fast_trim() |> fast_downcase()
  end

  defp scan_ascii_case(<<>>, 0), do: :already_lower
  defp scan_ascii_case(<<>>, 1), do: :ascii_upper

  defp scan_ascii_case(<<c, rest::binary>>, _flag) when c >= ?A and c <= ?Z do
    scan_ascii_case(rest, 1)
  end

  defp scan_ascii_case(<<c, rest::binary>>, flag) when c < 128 do
    scan_ascii_case(rest, flag)
  end

  defp scan_ascii_case(_, _), do: :unicode

  defp downcase_ascii(<<>>, acc), do: acc

  defp downcase_ascii(<<c, rest::binary>>, acc) when c >= ?A and c <= ?Z do
    downcase_ascii(rest, <<acc::binary, c + 32>>)
  end

  defp downcase_ascii(<<c, rest::binary>>, acc) do
    downcase_ascii(rest, <<acc::binary, c>>)
  end
end
