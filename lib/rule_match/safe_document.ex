defmodule RuleMatch.SafeDocument do
  @moduledoc false

  @small_int_limit 999_999_999_999_999_999

  # Decode with a bounded stack. A duplicate marker survives until the walk
  # below, where its full JSON pointer is known.
  def decode(json, limits) do
    case decode_tagged(json, limits) do
      {:ok, value, _needs_validate?} -> {:ok, value}
      error -> error
    end
  end

  @doc false
  def decode_and_validate(json, limits) do
    case decode_tagged(json, limits) do
      {:ok, value, false} ->
        {:ok, value}

      {:ok, value, true} ->
        with :ok <- validate(value, limits), do: {:ok, value}

      error ->
        error
    end
  end

  defp decode_tagged(json, limits) when is_binary(json) and byte_size(json) <= limits.bytes do
    max_str = limits.string_bytes
    max_depth = limits.depth
    max_col = limits.collection

    # Reserve one node for the root. Each container passes its remaining
    # allowance and validation flag back to the parent before the next sibling is decoded.
    start = fn {depth, _, _, left, flagged} ->
      if depth >= max_depth, do: reject("", :depth_limit)
      {depth + 1, 0, [], left, flagged}
    end

    array_push = fn item, {depth, size, items, left, flagged} ->
      if left == 0, do: reject("", :node_limit)
      if size >= max_col, do: reject("", :collection_limit)
      flagged = flagged or needs_item_check?(item, max_str)
      {depth, size + 1, [item | items], left - 1, flagged}
    end

    object_push = fn key, item, {depth, size, items, left, flagged} ->
      if left == 0, do: reject("", :node_limit)
      if size >= max_col, do: reject("", :collection_limit)

      flagged =
        flagged or byte_size(key) > max_str or needs_item_check?(item, max_str)

      {depth, size + 1, [{key, item} | items], left - 1, flagged}
    end

    decoders = [
      array_start: start,
      object_start: start,
      array_push: array_push,
      object_push: object_push,
      array_finish: fn {_, _, items, left, flagged}, {pd, ps, pi, _pl, pf} ->
        {Enum.reverse(items), {pd, ps, pi, left, pf or flagged}}
      end,
      object_finish: fn {_, _, items, left, flagged}, {pd, ps, pi, _pl, pf} ->
        {object, dup?} = build_object(items, %{}, false)
        {object, {pd, ps, pi, left, pf or flagged or dup?}}
      end,
      integer: fn digits ->
        if byte_size(digits) > 1024, do: reject("", :number_limit)
        String.to_integer(digits)
      end
    ]

    case JSON.decode(json, {0, 0, [], limits.nodes - 1, false}, decoders) do
      {value, {_, _, _, _, flagged}, ""} ->
        {:ok, value, flagged or needs_item_check?(value, max_str)}

      _ ->
        error("", :invalid_json)
    end
  rescue
    _ in [ArgumentError, SystemLimitError] -> error("", :invalid_json)
  catch
    {:document, path, code} -> error(path, code)
  end

  defp decode_tagged(json, _limits) when is_binary(json), do: error("", :byte_limit)
  defp decode_tagged(_, _), do: error("", :invalid_json)

  defp build_object([], acc, dup?), do: {acc, dup?}

  defp build_object([{key, value} | rest], acc, dup?) do
    if :maps.is_key(key, acc) do
      build_object(rest, Map.put(acc, key, :duplicate), true)
    else
      build_object(rest, Map.put(acc, key, value), dup?)
    end
  end

  defp needs_item_check?(v, max_str) when is_binary(v), do: byte_size(v) > max_str
  defp needs_item_check?(v, _) when is_float(v), do: true

  defp needs_item_check?(v, _)
       when is_integer(v) and (v > @small_int_limit or v < -@small_int_limit),
       do: true

  defp needs_item_check?(_, _), do: false

  def validate(value, limits) do
    walk(value, [], 0, {limits.nodes, limits.bytes}, limits)
    :ok
  catch
    {:document, path, code} -> error(path, code)
  end

  def pointer(parent, field) do
    str = to_string(field)

    if needs_escape?(str) do
      escaped = str |> String.replace("~", "~0") |> String.replace("/", "~1")
      parent <> "/" <> escaped
    else
      parent <> "/" <> str
    end
  end

  defp needs_escape?(<<>>), do: false
  defp needs_escape?(<<?~, _::binary>>), do: true
  defp needs_escape?(<<?/, _::binary>>), do: true
  defp needs_escape?(<<_, rest::binary>>), do: needs_escape?(rest)

  defp walk(_, path, _, {0, _}, _), do: reject(path, :node_limit)

  defp walk(value, path, depth, _, limits)
       when (is_list(value) or is_map(value)) and depth >= limits.depth,
       do: reject(path, :depth_limit)

  defp walk(map, path, depth, left, limits) when is_map(map) do
    if map_size(map) > limits.collection, do: reject(path, :collection_limit)
    if :maps.is_key(:__struct__, map), do: reject(path, :invalid_json)

    initial = charge_node(left, path, 2)
    walk_map(:maps.next(:maps.iterator(map)), path, depth + 1, initial, true, limits)
  end

  defp walk(list, path, depth, left, limits) when is_list(list),
    do: items(list, path, depth + 1, charge_node(left, path, 2), 0, limits)

  defp walk(:duplicate, path, _, _, _), do: reject(path, :duplicate_key)

  defp walk(value, path, _, left, limits) when is_binary(value) do
    string(value, path, limits)
    charge_node(left, path, json_string_size(value, 2))
  end

  defp walk(value, path, _, left, _)
       when is_integer(value) and value >= -@small_int_limit and value <= @small_int_limit do
    charge_node(left, path, int_encoded_size(value))
  end

  defp walk(value, path, _, left, _) when is_integer(value) do
    if byte_size(:binary.encode_unsigned(abs(value))) > 426 or
         byte_size(Integer.to_string(value)) > 1024,
       do: reject(path, :number_limit)

    charge_node(left, path, byte_size(Integer.to_string(value)))
  end

  defp walk(true, path, _, left, _), do: charge_node(left, path, 4)
  defp walk(false, path, _, left, _), do: charge_node(left, path, 5)
  defp walk(nil, path, _, left, _), do: charge_node(left, path, 4)

  defp walk(value, path, _, left, _) when is_float(value),
    do: charge_node(left, path, IO.iodata_length(JSON.encode_to_iodata!(value)))

  defp walk(_, path, _, _, _), do: reject(path, :invalid_json)

  defp walk_map(:none, _path, _depth, remaining, _first?, _limits), do: remaining

  defp walk_map({key, value, iter}, path, depth, remaining, first?, limits) do
    string(key, path, limits)
    separator = if first?, do: 1, else: 2
    next = charge(remaining, path, json_string_size(key, 2) + separator)
    after_val = walk(value, [key | path], depth, next, limits)
    walk_map(:maps.next(iter), path, depth, after_val, false, limits)
  end

  defp items([], _, _, left, _, _), do: left

  defp items([value | rest], path, depth, left, index, limits) do
    if index >= limits.collection, do: reject(path, :collection_limit)
    left = if index == 0, do: left, else: charge(left, path, 1)
    remaining = walk(value, [index | path], depth, left, limits)
    items(rest, path, depth, remaining, index + 1, limits)
  end

  defp items(_, path, _, _, _, _), do: reject(path, :invalid_json)

  defp string(value, path, limits) do
    cond do
      not is_binary(value) -> reject(path, :invalid_json)
      byte_size(value) > limits.string_bytes -> reject(path, :string_limit)
      not String.valid?(value) -> reject(path, :invalid_json)
      true -> :ok
    end
  end

  @doc false
  def encoded_size(value) when is_binary(value), do: json_string_size(value, 2)
  def encoded_size(true), do: 4
  def encoded_size(false), do: 5
  def encoded_size(nil), do: 4

  def encoded_size(value)
      when is_integer(value) and value >= -@small_int_limit and value <= @small_int_limit,
      do: int_encoded_size(value)

  def encoded_size(value) when is_integer(value), do: byte_size(Integer.to_string(value))
  def encoded_size(value), do: IO.iodata_length(JSON.encode_to_iodata!(value))

  defp json_string_size(<<>>, acc), do: acc

  defp json_string_size(<<c, rest::binary>>, acc)
       when c == ?" or c == ?\\ or c == ?\b or c == ?\f or c == ?\n or c == ?\r or c == ?\t do
    json_string_size(rest, acc + 2)
  end

  defp json_string_size(<<c, rest::binary>>, acc) when c < 32 do
    json_string_size(rest, acc + 6)
  end

  defp json_string_size(<<_, rest::binary>>, acc) do
    json_string_size(rest, acc + 1)
  end

  defp int_encoded_size(n) when n < 0, do: 1 + pos_int_digits(-n)
  defp int_encoded_size(n), do: pos_int_digits(n)

  defp pos_int_digits(n) when n < 10, do: 1
  defp pos_int_digits(n) when n < 100, do: 2
  defp pos_int_digits(n) when n < 1_000, do: 3
  defp pos_int_digits(n) when n < 10_000, do: 4
  defp pos_int_digits(n) when n < 100_000, do: 5
  defp pos_int_digits(n) when n < 1_000_000, do: 6
  defp pos_int_digits(n) when n < 10_000_000, do: 7
  defp pos_int_digits(n) when n < 100_000_000, do: 8
  defp pos_int_digits(n) when n < 1_000_000_000, do: 9
  defp pos_int_digits(n), do: 9 + pos_int_digits(div(n, 1_000_000_000))

  defp charge_node({nodes, bytes}, path, size), do: charge({nodes - 1, bytes}, path, size)

  defp charge({nodes, bytes}, path, size) do
    if size > bytes, do: reject(path, :byte_limit)
    {nodes, bytes - size}
  end

  # Keep a shared list of segments during traversal. Only materialize the
  # escaped pointer when a diagnostic needs it.
  def path(segments), do: Enum.reduce(Enum.reverse(segments), "", &pointer(&2, &1))
  defp reject(segments, code) when is_list(segments), do: reject(path(segments), code)
  defp reject(path, code), do: throw({:document, path, code})
  defp error(path, code), do: {:error, [%{pointer: path, code: code}]}
end
