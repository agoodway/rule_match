defmodule RuleMatch.Codec do
  @moduledoc """
  Conversion between rules, conditions, and rosters and their JSON-ready
  map form (string keys, JSON scalars only).

  Conditions are tagged objects keyed by `"op"`:

      {"op": "eq", "field": "organization", "value": "acme"}
      {"op": "in", "field": "tier", "values": ["starter", "standard"]}
      {"op": "not_in", "field": "segment", "values": ["restricted"]}
      {"op": "neq", "field": "team", "value": "access_b"}
      {"op": "contains", "field": "note", "value": "example text"}
      {"op": "starts_with", "field": "identifier", "value": "ABC"}
      {"op": "ends_with", "field": "identifier", "value": "XYZ"}
      {"op": "has", "field": "codes", "value": "A"}
      {"op": "has_any", "field": "codes", "values": ["A", "B"]}
      {"op": "has_all", "field": "codes", "values": ["A", "B"]}
      {"op": "exists", "field": "answer"}
      {"op": "missing", "field": "answer"}
      {"op": "is_null", "field": "answer"}
      {"op": "compare_fields", "field": "paid", "comparison": "lte", "other_field": "billed"}
      {"op": "timestamp", "field": "submitted_at", "comparison": "lt", "value": "2026-10-09T12:00:00Z"}
      {"op": "approx", "field": "measurement", "value": 10, "tolerance": 0.01}
      {"op": "overlaps", "start_field": "start", "end_field": "finish", "from": "2026-01-01", "to": null}
      {"op": "length", "field": "codes", "comparison": "gte", "value": 2}
      {"op": "matches", "field": "member_id", "pattern": "^w\\d+$"}
      {"op": "matches", "field": "member_id", "pattern": "^W\\d+$", "flags": ""}
      {"op": "present", "field": "member_id"}
      {"op": "blank", "field": "member_id"}
      {"op": "gte", "field": "as_of", "value": "2000-02-01"}
      {"op": "between", "field": "as_of", "from": "2000-01-01", "to": null}
      {"op": "all", "conditions": [...]}
      {"op": "any", "conditions": [...]}
      {"op": "none", "conditions": [...]}
      {"op": "not", "condition": {...}}
      {"op": "pred", "name": "my_predicate", "args": [...]}
      {"op": "roster", "roster": "access_a", "category_field": "category"}
      {"op": "roster", "roster": "access_b", "category": "*"}

  `gt`, `lt` and `lte` take the same shape as `gte`. A `matches` pattern
  without `"flags"` follows the engine's case setting (case-insensitive by
  default); with `"flags"` (letters from `imsux`, `""` for none) it is
  compiled exactly as given. A roster condition reads
  the member from `"member_field"` (default `"member_id"`) and the date
  from `"as_of_field"` (default `"as_of"`). Its category is either a
  candidate field (`"category_field"`, default `"category"`), a literal
  (`"category": "read"`), or any category (`"category": "*"`).

  `comparison` is one of `eq`, `neq`, `gt`, `gte`, `lt`, or `lte`.
  Timestamp values are ISO 8601 strings with an offset for aware timestamps,
  or without an offset for naive timestamps; these domains cannot be mixed.
  Approximate equality requires a numeric value and nonnegative tolerance.
  Length requires a nonnegative integer. Overlap requires both `from` and
  `to`, using null for unbounded endpoints; bounds must be ordered and compatible.

  Dates are ISO 8601 strings. Decoding never creates atoms from field names,
  ops, or values. Outcome keys are the exception: they become atoms so that
  `result.access_status` works. Load only ruleset files you trust.
  """

  alias RuleMatch.{Comparison, Roster, Rule}

  @any_category "*"

  # `:ucp` comes along with `u`, so it has no letter of its own.
  @regex_flag_letters %{caseless: "i", unicode: "u", multiline: "m", dotall: "s", extended: "x"}
  @regex_letter_flags Map.new(@regex_flag_letters, fn {flag, letter} -> {letter, flag} end)

  @value_ops ~w(eq neq contains gt gte lt lte has starts_with ends_with)
  @list_ops ~w(in not_in has_any has_all)
  @field_ops ~w(present blank exists missing is_null)
  @compound_ops ~w(all any none)

  ## Rules

  @doc "A rule as a JSON-ready map."
  @spec rule_to_map(Rule.t()) :: map()
  def rule_to_map(%Rule{stop_processing: true}),
    do: raise(ArgumentError, "stop_processing requires format 2")

  def rule_to_map(%Rule{} = rule) do
    if RuleMatch.Plan.programs(rule.conditions) != [],
      do: raise(ArgumentError, "expressions require format 2")

    rule_to_map(rule, 1)
  end

  def rule_to_map(%Rule{} = rule, format) do
    meta = Map.delete(rule.meta, :specificity)

    %{
      "id" => rule.id,
      "priority" => rule.priority,
      "conditions" => Enum.map(rule.conditions, &condition_to_map/1),
      "outcome" => to_json_value(rule.outcome)
    }
    |> put_unless("stop_processing", format == 2 and rule.stop_processing, false)
    |> put_unless("description", rule.description, nil)
    |> put_reading(rule)
    |> put_unless("tags", Enum.map(rule.tags, &to_string/1), [])
    |> put_unless("meta", to_json_value(meta), %{})
  end

  defp put_reading(map, rule) do
    reading = present_reading(rule.reading)

    map
    |> put_unless("reading", reading, nil)
    |> put_unless("reading_fingerprint", if(reading, do: rule.reading_fingerprint), nil)
  end

  defp present_reading(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp present_reading(_), do: nil

  @doc "A rule from its map form. Raises `ArgumentError` on a malformed rule."
  @spec rule_from_map(map()) :: Rule.t()
  def rule_from_map(%{"stop_processing" => _}),
    do: raise(ArgumentError, "stop_processing requires format 2")

  def rule_from_map(%{} = map) do
    id = Map.get(map, "id")

    reading = take_reading(Map.get(map, "reading"))

    Rule.new(
      id: id,
      description: Map.get(map, "description"),
      reading: reading,
      reading_fingerprint: if(reading, do: take_fingerprint(Map.get(map, "reading_fingerprint"))),
      priority: integer!(Map.get(map, "priority", 0), "priority of rule #{inspect(id)}"),
      tags: Map.get(map, "tags", []),
      conditions:
        Enum.map(list!(Map.get(map, "conditions", []), "conditions"), &condition_from_map/1),
      outcome: atomize_keys(map!(Map.get(map, "outcome", %{}), "outcome of rule #{inspect(id)}")),
      meta: Map.get(map, "meta", %{})
    )
  end

  def rule_from_map(other),
    do: raise(ArgumentError, "rule must be an object, got: #{inspect(other)}")

  defp take_reading(nil), do: nil
  defp take_reading(value) when is_binary(value), do: present_reading(value)

  defp take_reading(other),
    do: raise(ArgumentError, "reading must be a string, got: #{inspect(other)}")

  defp take_fingerprint(nil), do: nil
  defp take_fingerprint(""), do: nil
  defp take_fingerprint(value) when is_binary(value), do: value

  defp take_fingerprint(other),
    do: raise(ArgumentError, "reading_fingerprint must be a string, got: #{inspect(other)}")

  ## Conditions

  @doc "A condition tuple as a JSON-ready map."
  @spec condition_to_map(RuleMatch.Condition.t()) :: map()
  def condition_to_map({:expr, program}),
    do: %{"op" => "expr", "expression" => program.source, "language_version" => program.version}

  def condition_to_map({op, field, value})
      when op in [:eq, :neq, :contains, :gt, :gte, :lt, :lte, :has, :starts_with, :ends_with] do
    %{"op" => Atom.to_string(op), "field" => to_string(field), "value" => to_json_value(value)}
  end

  def condition_to_map({op, field, values}) when op in [:in, :not_in, :has_any, :has_all] do
    %{"op" => Atom.to_string(op), "field" => to_string(field), "values" => to_json_value(values)}
  end

  def condition_to_map({:matches, field, %Regex{} = regex}) do
    flags =
      regex |> Regex.opts() |> Enum.map(&Map.get(@regex_flag_letters, &1, "")) |> Enum.join()

    %{
      "op" => "matches",
      "field" => to_string(field),
      "pattern" => Regex.source(regex),
      "flags" => flags
    }
  end

  def condition_to_map({:matches, field, source}) when is_binary(source) do
    %{"op" => "matches", "field" => to_string(field), "pattern" => source}
  end

  def condition_to_map({op, field}) when op in [:present, :blank, :exists, :missing, :is_null] do
    %{"op" => Atom.to_string(op), "field" => to_string(field)}
  end

  def condition_to_map({:between, field, from, to}) do
    %{
      "op" => "between",
      "field" => to_string(field),
      "from" => to_json_value(from),
      "to" => to_json_value(to)
    }
  end

  def condition_to_map({op, conds}) when op in [:all, :any, :none] and is_list(conds) do
    %{"op" => Atom.to_string(op), "conditions" => Enum.map(conds, &condition_to_map/1)}
  end

  def condition_to_map({:not, cond}) do
    %{"op" => "not", "condition" => condition_to_map(cond)}
  end

  def condition_to_map({:pred, name, args}) do
    %{"op" => "pred", "name" => to_string(name), "args" => to_json_value(args)}
  end

  def condition_to_map({:roster, name, opts}) do
    base = %{"op" => "roster", "roster" => to_string(name)}

    base =
      case Keyword.get(opts, :category, :category) do
        :any -> Map.put(base, "category", @any_category)
        {:literal, value} -> Map.put(base, "category", to_json_value(value))
        field -> put_unless(base, "category_field", to_string(field), "category")
      end

    base
    |> put_unless(
      "member_field",
      to_string(Keyword.get(opts, :member, :member_id)),
      "member_id"
    )
    |> put_unless(
      "as_of_field",
      to_string(Keyword.get(opts, :as_of, :as_of)),
      "as_of"
    )
  end

  def condition_to_map({:compare_fields, field, comparison, other_field}) do
    %{
      "op" => "compare_fields",
      "field" => to_string(field),
      "comparison" => Atom.to_string(comparison),
      "other_field" => to_string(other_field)
    }
  end

  def condition_to_map({op, field, comparison, value}) when op in [:timestamp, :length] do
    %{
      "op" => Atom.to_string(op),
      "field" => to_string(field),
      "comparison" => Atom.to_string(comparison),
      "value" => to_json_value(value)
    }
  end

  def condition_to_map({:approx, field, value, tolerance}) do
    %{
      "op" => "approx",
      "field" => to_string(field),
      "value" => to_json_value(value),
      "tolerance" => tolerance
    }
  end

  def condition_to_map({:overlaps, start_field, end_field, from, to}) do
    %{
      "op" => "overlaps",
      "start_field" => to_string(start_field),
      "end_field" => to_string(end_field),
      "from" => to_json_value(from),
      "to" => to_json_value(to)
    }
  end

  def condition_to_map(other),
    do: raise(ArgumentError, "cannot encode condition: #{inspect(other)}")

  @doc "A condition tuple from its map form. Raises `ArgumentError` on a malformed condition."
  @spec condition_from_map(map()) :: RuleMatch.Condition.t()
  def condition_from_map(%{"op" => "compare_fields"} = map) do
    {:compare_fields, field!(map), comparison!(map),
     string!(required!(map, "other_field"), "other_field")}
  end

  def condition_from_map(%{"op" => "timestamp"} = map) do
    value = required!(map, "value")

    unless is_binary(value) and Comparison.valid_timestamp?(value),
      do: raise(ArgumentError, "timestamp value must be an ISO 8601 timestamp")

    {:timestamp, field!(map), comparison!(map), value}
  end

  def condition_from_map(%{"op" => "length"} = map) do
    value = required!(map, "value")

    unless is_integer(value) and value >= 0,
      do: raise(ArgumentError, "length value must be a nonnegative integer")

    {:length, field!(map), comparison!(map), value}
  end

  def condition_from_map(%{"op" => "approx"} = map) do
    value = required!(map, "value")
    tolerance = required!(map, "tolerance")

    unless is_number(value) and is_number(tolerance) and tolerance >= 0,
      do: raise(ArgumentError, "approx requires a numeric value and nonnegative tolerance")

    {:approx, field!(map), value, tolerance}
  end

  def condition_from_map(%{"op" => "overlaps"} = map) do
    from = required!(map, "from")
    to = required!(map, "to")

    unless Comparison.interval?(from, to),
      do: raise(ArgumentError, "overlaps bounds must be compatible and ordered")

    {:overlaps, string!(required!(map, "start_field"), "start_field"),
     string!(required!(map, "end_field"), "end_field"), from, to}
  end

  def condition_from_map(%{"op" => op} = map) when op in @value_ops do
    value = required!(map, "value")

    if op in ["starts_with", "ends_with"] and not is_binary(value),
      do: raise(ArgumentError, "#{op} value must be a string")

    {op_atom(op), field!(map), value}
  end

  def condition_from_map(%{"op" => op} = map) when op in @list_ops do
    {op_atom(op), field!(map), list!(required!(map, "values"), "values")}
  end

  def condition_from_map(%{"op" => "matches"} = map) do
    pattern = required!(map, "pattern")
    unless is_binary(pattern), do: raise(ArgumentError, "matches pattern must be a string")

    case Map.fetch(map, "flags") do
      :error -> {:matches, field!(map), pattern}
      {:ok, flags} -> {:matches, field!(map), compile_regex!(pattern, flags)}
    end
  end

  def condition_from_map(%{"op" => op} = map) when op in @field_ops do
    {op_atom(op), field!(map)}
  end

  def condition_from_map(%{"op" => "between"} = map) do
    {:between, field!(map), Map.get(map, "from"), Map.get(map, "to")}
  end

  def condition_from_map(%{"op" => op} = map) when op in @compound_ops do
    conds = list!(required!(map, "conditions"), "conditions")
    {op_atom(op), Enum.map(conds, &condition_from_map/1)}
  end

  def condition_from_map(%{"op" => "not"} = map) do
    {:not, condition_from_map(required!(map, "condition"))}
  end

  def condition_from_map(%{"op" => "pred"} = map) do
    {:pred, string!(required!(map, "name"), "pred name"), Map.get(map, "args")}
  end

  def condition_from_map(%{"op" => "roster"} = map) do
    category =
      case Map.fetch(map, "category") do
        {:ok, @any_category} -> :any
        {:ok, value} -> {:literal, value}
        :error -> string!(Map.get(map, "category_field", "category"), "category_field")
      end

    opts = [
      member: string!(Map.get(map, "member_field", "member_id"), "member_field"),
      category: category,
      as_of: string!(Map.get(map, "as_of_field", "as_of"), "as_of_field")
    ]

    {:roster, string!(required!(map, "roster"), "roster"), opts}
  end

  def condition_from_map(%{"op" => op}),
    do: raise(ArgumentError, "unknown condition op: #{inspect(op)}")

  def condition_from_map(other),
    do: raise(ArgumentError, "condition must be an object with \"op\", got: #{inspect(other)}")

  ## Rosters

  @doc """
  A roster book as a JSON-ready map: roster name to a list of entries.

  Cells for one member that share dates and meta are grouped into one
  entry with a `"categories"` list.
  """
  @spec rosters_to_map(Roster.t()) :: map()
  def rosters_to_map(book) when map_size(book) == 0, do: %{}

  def rosters_to_map(book) do
    Map.new(book, fn {name, table} ->
      {to_string(name), roster_table_to_list(table)}
    end)
  end

  @doc false
  def roster_table_to_list(table) when map_size(table) == 0, do: []

  def roster_table_to_list(table) do
    table
    |> Enum.group_by(
      fn {{member, _category}, cell} ->
        {member, cell.effective_on, cell.terminates_on, cell.meta}
      end,
      fn {{_member, category}, _cell} -> category end
    )
    |> Enum.map(fn {{member, from, to, meta}, categories} ->
      %{
        "member" => member,
        "categories" => categories |> Enum.map(&category_to_json/1) |> Enum.sort(),
        "effective_on" => to_json_value(from)
      }
      |> put_unless("terminates_on", to_json_value(to), nil)
      |> put_unless("meta", to_json_value(meta), %{})
    end)
    |> Enum.sort_by(&{&1["member"], &1["categories"]})
  end

  @doc "A roster book from its map form."
  @spec rosters_from_map(map()) :: Roster.t()
  def rosters_from_map(map) when is_map(map) and map_size(map) == 0, do: %{}

  def rosters_from_map(%{} = map) do
    Map.new(map, fn {name, entries} ->
      name = to_string(name)
      table = build_roster_table(list!(entries, "roster #{inspect(name)}"), name, %{})
      {name, table}
    end)
  end

  def rosters_from_map(other),
    do: raise(ArgumentError, "rosters must be an object, got: #{inspect(other)}")

  defp build_roster_table([], _name, table), do: table

  defp build_roster_table([%{} = entry | rest], name, table) do
    member = string!(required!(entry, "member"), "roster member")

    categories =
      case entry do
        %{"categories" => categories} ->
          list!(categories, "categories")

        %{"category" => category} ->
          [category]

        _ ->
          raise ArgumentError,
                "roster entry for #{inspect(member)} needs \"category\" or \"categories\""
      end

    cell = %{
      effective_on: date!(Map.get(entry, "effective_on")),
      terminates_on: date!(Map.get(entry, "terminates_on")),
      meta: Map.get(entry, "meta", %{})
    }

    member_key = Comparison.fold_trim(member)
    table = put_roster_categories(categories, member_key, cell, table)
    build_roster_table(rest, name, table)
  end

  defp build_roster_table([other | _], name, _table) do
    raise ArgumentError, "roster #{inspect(name)} entry must be an object, got: #{inspect(other)}"
  end

  defp put_roster_categories([], _member_key, _cell, table), do: table

  defp put_roster_categories([category | rest], member_key, cell, table) do
    cat_key = normalize_roster_category(category_from_json(category))
    put_roster_categories(rest, member_key, cell, Map.put(table, {member_key, cat_key}, cell))
  end

  defp normalize_roster_category(:any), do: :any
  defp normalize_roster_category(nil), do: nil
  defp normalize_roster_category(v) when is_binary(v), do: Comparison.fold_trim(v)

  defp normalize_roster_category(v) when is_atom(v),
    do: v |> Atom.to_string() |> Comparison.fold_trim()

  defp normalize_roster_category(v), do: v

  defp category_to_json(:any), do: @any_category
  defp category_to_json(category), do: to_json_value(category)

  defp category_from_json(@any_category), do: :any
  defp category_from_json(category), do: category

  ## Values

  @doc "Convert a term to JSON-ready data: dates to ISO strings, atoms to strings, string keys."
  @spec to_json_value(term()) :: term()
  def to_json_value(%Date{} = date), do: Date.to_iso8601(date)
  def to_json_value(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  def to_json_value(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt)
  def to_json_value(%Regex{} = regex), do: Regex.source(regex)
  def to_json_value(%_{} = struct), do: raise(ArgumentError, "cannot encode #{inspect(struct)}")

  def to_json_value(%{} = map),
    do: Map.new(map, fn {k, v} -> {to_string(k), to_json_value(v)} end)

  def to_json_value(list) when is_list(list), do: Enum.map(list, &to_json_value/1)
  def to_json_value(value) when is_boolean(value) or is_nil(value), do: value
  def to_json_value(value) when is_atom(value), do: Atom.to_string(value)
  def to_json_value(value), do: value

  @doc """
  Pretty-printed JSON with stable key order.

  Known ruleset keys come first in a fixed order; the rest are alphabetical.
  """
  @spec pretty(term()) :: String.t()
  def pretty(term), do: IO.iodata_to_binary([pretty(term, 0), ?\n])

  @key_order ~w(
    format id name version description reading reading_fingerprint normalize downcase dates
    priority tags op field value values pattern from to args roster
    flags category category_field member_field as_of_field condition conditions outcome
    member categories effective_on terminates_on meta rules rosters
  )
  @key_rank @key_order |> Enum.uniq() |> Enum.with_index() |> Map.new()

  @inline_width 100

  defp pretty(%{} = map, _indent) when map_size(map) == 0, do: "{}"

  defp pretty(%{} = map, indent) do
    pairs = Enum.sort_by(map, fn {k, _} -> {Map.get(@key_rank, k, map_size(@key_rank)), k} end)

    # A flat object (a leaf condition, a roster entry) fits on one line.
    inline =
      if Enum.all?(pairs, fn {_k, v} ->
           scalar?(v) or (is_list(v) and Enum.all?(v, &scalar?/1))
         end) do
        iodata = [
          "{",
          pairs
          |> Enum.map(fn {k, v} ->
            [JSON.encode_to_iodata!(k), ": ", JSON.encode_to_iodata!(v)]
          end)
          |> Enum.intersperse(", "),
          "}"
        ]

        if IO.iodata_length(iodata) + indent * 2 <= @inline_width do
          iodata
        else
          line = IO.iodata_to_binary(iodata)
          if String.length(line) + indent * 2 <= @inline_width, do: line
        end
      end

    inline || pretty_block(pairs, indent)
  end

  defp pretty([], _indent), do: "[]"

  defp pretty(list, indent) when is_list(list) do
    if Enum.all?(list, &scalar?/1) and length(list) <= 12 do
      ["[", list |> Enum.map(&JSON.encode_to_iodata!/1) |> Enum.intersperse(", "), "]"]
    else
      pad = String.duplicate("  ", indent + 1)
      items = list |> Enum.map(&[pad, pretty(&1, indent + 1)]) |> Enum.intersperse(",\n")
      ["[\n", items, "\n", String.duplicate("  ", indent), "]"]
    end
  end

  defp pretty(value, _indent), do: JSON.encode_to_iodata!(value)

  defp pretty_block(pairs, indent) do
    pad = String.duplicate("  ", indent + 1)

    entries =
      pairs
      |> Enum.map(fn {k, v} -> [pad, JSON.encode_to_iodata!(k), ": ", pretty(v, indent + 1)] end)
      |> Enum.intersperse(",\n")

    ["{\n", entries, "\n", String.duplicate("  ", indent), "}"]
  end

  defp scalar?(value), do: not is_map(value) and not is_list(value)

  ## Helpers

  defp comparison!(map) do
    comparison = required!(map, "comparison")

    case Enum.find(Comparison.operators(), &(Atom.to_string(&1) == comparison)) do
      nil -> raise ArgumentError, "comparison must be eq, neq, gt, gte, lt, or lte"
      op -> op
    end
  end

  defp op_atom(op), do: String.to_existing_atom(op)

  defp field!(map), do: string!(required!(map, "field"), "field")

  defp required!(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> raise ArgumentError, "#{inspect(map["op"])} condition is missing #{inspect(key)}"
    end
  end

  defp string!(value, _what) when is_binary(value) and value != "", do: value

  defp string!(value, what),
    do: raise(ArgumentError, "#{what} must be a non-empty string, got: #{inspect(value)}")

  defp list!(value, _what) when is_list(value), do: value

  defp list!(value, what),
    do: raise(ArgumentError, "#{what} must be a list, got: #{inspect(value)}")

  defp map!(value, _what) when is_map(value), do: value

  defp map!(value, what),
    do: raise(ArgumentError, "#{what} must be an object, got: #{inspect(value)}")

  defp integer!(value, _what) when is_integer(value), do: value

  defp integer!(value, what),
    do: raise(ArgumentError, "#{what} must be an integer, got: #{inspect(value)}")

  defp compile_regex!(pattern, flags) when is_binary(flags) do
    opts =
      flags
      |> String.graphemes()
      |> Enum.map(fn letter ->
        Map.get(@regex_letter_flags, letter) ||
          raise ArgumentError, "unknown regex flag #{inspect(letter)}"
      end)

    case Regex.compile(pattern, opts) do
      {:ok, regex} -> regex
      {:error, reason} -> raise ArgumentError, "bad regex #{inspect(pattern)}: #{inspect(reason)}"
    end
  end

  defp compile_regex!(_pattern, flags),
    do: raise(ArgumentError, "regex flags must be a string, got: #{inspect(flags)}")

  defp date!(nil), do: nil

  defp date!(value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> date
      {:error, _} -> raise ArgumentError, "expected an ISO 8601 date, got: #{inspect(value)}"
    end
  end

  defp date!(value), do: raise(ArgumentError, "expected an ISO 8601 date, got: #{inspect(value)}")

  defp atomize_keys(map), do: Map.new(map, fn {k, v} -> {String.to_atom(k), v} end)

  defp put_unless(map, _key, value, default) when value == default, do: map
  defp put_unless(map, key, value, _default), do: Map.put(map, key, value)
end
