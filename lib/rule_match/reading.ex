defmodule RuleMatch.Reading do
  @moduledoc """
  Fingerprint and freshness of a rule's plain-English reading.

  The fingerprint is a checksum of the rule the sentence was accepted
  against. It does not judge the English. Matching does not call this module.
  """

  alias RuleMatch.{Codec, Rule, Ruleset}

  @type status :: :absent | :unsealed | :fresh | :stale

  @spec fingerprint(Ruleset.t(), Rule.t()) :: String.t()
  def fingerprint(%Ruleset{} = ruleset, %Rule{} = rule) do
    "sha256:" <>
      Base.encode16(
        :crypto.hash(:sha256, canonical_iodata(document(ruleset, rule, nil, nil))),
        case: :lower
      )
  end

  @doc false
  def seal_all(%Ruleset{rules: rules} = ruleset) do
    norm = %{
      "dates" => normalize_list(ruleset.normalize.dates),
      "downcase" => normalize_list(ruleset.normalize.downcase)
    }

    {sealed_rev, _cache} =
      Enum.reduce(rules, {[], %{}}, fn rule, {acc, cache} ->
        if present?(rule.reading) do
          {rosters_map, cache} = resolve_rosters(ruleset.rosters, rule.conditions, cache)
          doc = document(ruleset, rule, norm, rosters_map)

          fp =
            "sha256:" <>
              Base.encode16(:crypto.hash(:sha256, canonical_iodata(doc)), case: :lower)

          {[%{rule | reading_fingerprint: fp} | acc], cache}
        else
          {[%{rule | reading: nil, reading_fingerprint: nil} | acc], cache}
        end
      end)

    %{ruleset | rules: Enum.reverse(sealed_rev)}
  end

  @spec status(Ruleset.t(), Rule.t()) :: status()
  def status(%Ruleset{} = ruleset, %Rule{} = rule) do
    cond do
      not present?(rule.reading) -> :absent
      not present_fingerprint?(rule.reading_fingerprint) -> :unsealed
      rule.reading_fingerprint == fingerprint(ruleset, rule) -> :fresh
      true -> :stale
    end
  end

  @spec present?(term()) :: boolean()
  def present?(value) when is_binary(value), do: String.trim(value) != ""
  def present?(_), do: false

  defp present_fingerprint?(value) when is_binary(value), do: value != ""
  defp present_fingerprint?(_), do: false

  defp resolve_rosters(book, conditions, cache) do
    names = roster_names(conditions)

    Enum.reduce(names, {%{}, cache}, fn name, {out, c} ->
      case Map.fetch(c, name) do
        {:ok, encoded_val} ->
          {Map.put(out, name, encoded_val), c}

        :error ->
          val = roster_value(book, name)
          encoded_val = {:raw_json, IO.iodata_to_binary(encode(val))}
          {Map.put(out, name, encoded_val), Map.put(c, name, encoded_val)}
      end
    end)
  end

  defp document(ruleset, rule, norm_cached, rosters_cached) do
    norm =
      norm_cached ||
        %{
          "dates" => normalize_list(ruleset.normalize.dates),
          "downcase" => normalize_list(ruleset.normalize.downcase)
        }

    rosters =
      rosters_cached ||
        Map.new(roster_names(rule.conditions), fn name ->
          {name, roster_value(ruleset.rosters, name)}
        end)

    doc = %{
      "conditions" => Enum.map(rule.conditions, &Codec.condition_to_map/1),
      "normalize" => norm,
      "outcome" => Codec.to_json_value(rule.outcome),
      "priority" => rule.priority,
      "rosters" => rosters
    }

    if ruleset.format == 2 do
      deps = RuleMatch.Derived.dependencies(ruleset, rule)
      pins = deps.functions

      doc
      |> extra("derived", deps.derived, %{})
      |> extra("functions", pins, %{})
      |> extra("definitions", Map.take(ruleset.programs.definitions, Map.keys(pins)), %{})
      |> extra("stop_processing", rule.stop_processing, false)
      |> extra("formulas", Map.has_key?(ruleset.programs.outcomes, rule.id), false)
    else
      doc
    end
  end

  defp extra(doc, _, value, value), do: doc
  defp extra(doc, key, value, _), do: Map.put(doc, key, value)

  defp normalize_list(list) do
    list |> Enum.map(&to_string/1) |> Enum.sort() |> Enum.uniq()
  end

  defp roster_names(conditions) when is_list(conditions) do
    conditions |> Enum.flat_map(&roster_names/1) |> Enum.uniq()
  end

  defp roster_names({:all, conditions}), do: roster_names(conditions)
  defp roster_names({:any, conditions}), do: roster_names(conditions)
  defp roster_names({:none, conditions}), do: roster_names(conditions)
  defp roster_names({:not, condition}), do: roster_names(condition)
  defp roster_names({:roster, name, _opts}), do: [to_string(name)]
  defp roster_names(_), do: []

  defp roster_value(book, name) do
    case Map.fetch(book, name) do
      {:ok, table} ->
        table
        |> Codec.roster_table_to_list()
        |> Enum.sort_by(&entry_sort_key/1)

      :error ->
        nil
    end
  end

  defp entry_sort_key(entry) do
    meta = Map.get(entry, "meta", %{})

    {
      entry["member"],
      date_key(entry["effective_on"]),
      date_key(Map.get(entry, "terminates_on")),
      entry["categories"],
      if(meta == %{}, do: "{}", else: canonical(meta)),
      canonical(entry)
    }
  end

  defp date_key(nil), do: {0, ""}
  defp date_key(value) when is_binary(value), do: {1, value}

  @doc false
  def canonical(value), do: IO.iodata_to_binary(encode(value))

  @doc false
  def canonical_iodata(value), do: encode(value)

  defp encode({:raw_json, bin}), do: bin
  defp encode(%{} = map) when map_size(map) == 0, do: "{}"

  defp encode(%{} = map) do
    pairs = :lists.keysort(1, map_to_string_pairs(map))
    ["{", encode_pairs(pairs), "}"]
  end

  defp encode([]), do: "[]"

  defp encode(list) when is_list(list) do
    ["[", encode_list(list), "]"]
  end

  defp encode(value), do: JSON.encode_to_iodata!(value)

  defp map_to_string_pairs(map) do
    do_map_pairs(:maps.next(:maps.iterator(map)), [])
  end

  defp do_map_pairs(:none, acc), do: acc

  defp do_map_pairs({k, v, iter}, acc) when is_binary(k) do
    do_map_pairs(:maps.next(iter), [{k, v} | acc])
  end

  defp do_map_pairs({k, v, iter}, acc) do
    do_map_pairs(:maps.next(iter), [{to_string(k), v} | acc])
  end

  defp encode_pairs([{k, v}]), do: [JSON.encode_to_iodata!(k), ":", encode(v)]

  defp encode_pairs([{k, v} | rest]) do
    [JSON.encode_to_iodata!(k), ":", encode(v), "," | encode_pairs(rest)]
  end

  defp encode_list([item]), do: [encode(item)]
  defp encode_list([item | rest]), do: [encode(item), "," | encode_list(rest)]
end
