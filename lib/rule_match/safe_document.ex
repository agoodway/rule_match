defmodule RuleMatch.SafeDocument do
  @moduledoc false

  # Decode with a bounded stack. A duplicate marker survives until the walk
  # below, where its full JSON pointer is known.
  def decode(json, limits) when is_binary(json) and byte_size(json) <= limits.bytes do
    # Reserve one node for the root. Each container passes its remaining
    # allowance back to the parent before the next sibling is decoded.
    start = fn {depth, _, _, left} ->
      if depth >= limits.depth, do: reject("", :depth_limit)
      {depth + 1, 0, [], left}
    end

    push = fn item, {depth, size, items, left} ->
      if left == 0, do: reject("", :node_limit)
      if size >= limits.collection, do: reject("", :collection_limit)
      {depth, size + 1, [item | items], left - 1}
    end

    decoders = [
      array_start: start,
      object_start: start,
      array_push: push,
      object_push: fn key, item, acc -> push.({key, item}, acc) end,
      array_finish: fn {_, _, items, left}, parent ->
        {Enum.reverse(items), put_elem(parent, 3, left)}
      end,
      object_finish: fn {_, _, items, left}, parent ->
        object =
          Enum.reduce(items, %{}, fn {key, value}, acc ->
            Map.update(acc, key, value, fn _ -> :duplicate end)
          end)

        {object, put_elem(parent, 3, left)}
      end,
      integer: fn digits ->
        if byte_size(digits) > 1024, do: reject("", :number_limit)
        String.to_integer(digits)
      end
    ]

    case JSON.decode(json, {0, 0, [], limits.nodes - 1}, decoders) do
      {value, _, ""} -> {:ok, value}
      _ -> error("", :invalid_json)
    end
  rescue
    _ in [ArgumentError, SystemLimitError] -> error("", :invalid_json)
  catch
    {:document, path, code} -> error(path, code)
  end

  def decode(json, _limits) when is_binary(json), do: error("", :byte_limit)
  def decode(_, _), do: error("", :invalid_json)

  def validate(value, limits) do
    walk(value, [], 0, {limits.nodes, limits.bytes}, limits)
    :ok
  catch
    {:document, path, code} -> error(path, code)
  end

  def pointer(parent, field) do
    escaped = field |> to_string() |> String.replace("~", "~0") |> String.replace("/", "~1")
    parent <> "/" <> escaped
  end

  defp walk(_, path, _, {0, _}, _), do: reject(path, :node_limit)

  defp walk(value, path, depth, _, limits)
       when (is_list(value) or is_map(value)) and depth >= limits.depth,
       do: reject(path, :depth_limit)

  defp walk(map, path, depth, left, limits) when is_map(map) do
    if map_size(map) > limits.collection, do: reject(path, :collection_limit)
    if Map.has_key?(map, :__struct__), do: reject(path, :invalid_json)

    initial = charge_node(left, path, 2)

    Enum.reduce(map, initial, fn {key, value}, remaining ->
      string(key, path, limits)
      separator = if remaining == initial, do: 1, else: 2
      next = charge(remaining, path, encoded_size(key) + separator)
      walk(value, [key | path], depth + 1, next, limits)
    end)
  end

  defp walk(list, path, depth, left, limits) when is_list(list),
    do: items(list, path, depth + 1, charge_node(left, path, 2), 0, limits)

  defp walk(:duplicate, path, _, _, _), do: reject(path, :duplicate_key)

  defp walk(value, path, _, left, limits) when is_binary(value) do
    string(value, path, limits)
    charge_node(left, path, encoded_size(value))
  end

  defp walk(value, path, _, left, _) when is_integer(value) do
    if byte_size(:binary.encode_unsigned(abs(value))) > 426 or
         byte_size(Integer.to_string(value)) > 1024,
       do: reject(path, :number_limit)

    charge_node(left, path, encoded_size(value))
  end

  defp walk(value, path, _, left, _) when is_float(value) or is_boolean(value) or is_nil(value),
    do: charge_node(left, path, encoded_size(value))

  defp walk(_, path, _, _, _), do: reject(path, :invalid_json)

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

  defp encoded_size(value), do: IO.iodata_length(JSON.encode_to_iodata!(value))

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
