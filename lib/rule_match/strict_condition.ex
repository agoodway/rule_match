defmodule RuleMatch.StrictCondition do
  @moduledoc false

  alias RuleMatch.{Comparison, Condition, Expression, Roster}

  # Precompile validated conditions once during Plan.new/2 so repeated evaluations
  # avoid per-call case folding, linear membership scans, and bound parsing.
  def compile_all(conditions, inputs, derived, rosters) do
    Enum.map(conditions, &compile(&1, inputs, derived, rosters))
  end

  defp compile({op, children}, inputs, derived, rosters) when op in [:all, :any, :none] do
    {op, Enum.map(children, &compile(&1, inputs, derived, rosters))}
  end

  defp compile({:not, child}, inputs, derived, rosters) do
    {:not, compile(child, inputs, derived, rosters)}
  end

  defp compile({:eq, field, expected}, _inputs, _derived, _rosters) when is_binary(expected) do
    folded = Comparison.fold_trim(expected)

    case try_iso_date(expected) do
      {:ok, date} -> {:eq_str_date, field, folded, date}
      :error -> {:eq_str, field, folded}
    end
  end

  defp compile({:eq, field, %Date{} = expected}, _inputs, _derived, _rosters),
    do: {:eq_date, field, expected}

  defp compile({:eq, field, expected}, _inputs, _derived, _rosters),
    do: {:eq_val, field, expected}

  defp compile({:neq, field, expected}, _inputs, _derived, _rosters) when is_binary(expected) do
    folded = Comparison.fold_trim(expected)

    case try_iso_date(expected) do
      {:ok, date} -> {:neq_str_date, field, folded, date}
      :error -> {:neq_str, field, folded}
    end
  end

  defp compile({:neq, field, %Date{} = expected}, _inputs, _derived, _rosters),
    do: {:neq_date, field, expected}

  defp compile({:neq, field, expected}, _inputs, _derived, _rosters),
    do: {:neq_val, field, expected}

  defp compile({op, field, values}, _inputs, _derived, _rosters)
       when op in [:in, :not_in] and is_list(values) do
    cost = 1 + length(values)
    {str_set, date_set, other_vals} = build_membership_sets(values)
    tag = if op == :in, do: :in_compiled, else: :not_in_compiled
    {tag, field, cost, str_set, date_set, other_vals}
  end

  defp compile({:contains, field, sub}, _inputs, _derived, _rosters) when is_binary(sub) do
    {:contains_ci, field, Comparison.fast_downcase(sub)}
  end

  defp compile({:starts_with, field, prefix}, _inputs, _derived, _rosters)
       when is_binary(prefix) do
    {:starts_with_ci, field, Comparison.fast_downcase(prefix)}
  end

  defp compile({:ends_with, field, suffix}, _inputs, _derived, _rosters) when is_binary(suffix) do
    {:ends_with_ci, field, Comparison.fast_downcase(suffix)}
  end

  defp compile({:has, field, expected}, _inputs, _derived, _rosters) when is_binary(expected) do
    folded = Comparison.fold_trim(expected)

    case try_iso_date(expected) do
      {:ok, date} -> {:has_str_date, field, folded, date}
      :error -> {:has_str, field, folded}
    end
  end

  defp compile({:has, field, expected}, _inputs, _derived, _rosters),
    do: {:has_val, field, expected}

  defp compile({op, field, values}, _inputs, _derived, _rosters)
       when op in [:has_any, :has_all] and is_list(values) do
    expected_len = length(values)
    {str_set, date_set, other_vals} = build_membership_sets(values)

    if date_set == nil and other_vals == [] do
      tag = if op == :has_any, do: :has_any_str, else: :has_all_str
      {tag, field, expected_len, str_set}
    else
      tag = if op == :has_any, do: :has_any_mixed, else: :has_all_mixed
      {tag, field, expected_len, values}
    end
  end

  defp compile({op, field, expected}, inputs, derived, _rosters)
       when op in [:lt, :lte, :gt, :gte] do
    if decimal_field?(field, inputs, derived) do
      {:ord_dec, op, field, Comparison.parse_decimal(expected)}
    else
      {:ord_val, op, field, Comparison.parse_value(expected), expected}
    end
  end

  defp compile({:between, field, low, high}, inputs, derived, _rosters) do
    if decimal_field?(field, inputs, derived) do
      low_p = if is_nil(low), do: nil, else: Comparison.parse_decimal(low)
      high_p = if is_nil(high), do: nil, else: Comparison.parse_decimal(high)
      {:between_dec, field, low_p, high_p}
    else
      low_p = if is_nil(low), do: nil, else: Comparison.parse_value(low)
      high_p = if is_nil(high), do: nil, else: Comparison.parse_value(high)
      {:between_val, field, low_p, low, high_p, high}
    end
  end

  defp compile({:timestamp, field, op, expected}, _inputs, _derived, _rosters) do
    {:timestamp_compiled, field, op, Comparison.parse_timestamp(expected)}
  end

  defp compile({:overlaps, start_field, end_field, from, to}, _inputs, _derived, _rosters) do
    f_val = if is_nil(from), do: :nil_bound, else: Comparison.parse_value(from)
    t_val = if is_nil(to), do: :nil_bound, else: Comparison.parse_value(to)
    valid = Comparison.interval?(from, to)
    {:overlaps_compiled, start_field, end_field, f_val, t_val, valid}
  end

  defp compile({:roster, name, opts}, _inputs, _derived, _rosters) do
    roster_name = to_string(name)
    member_field = Keyword.get(opts, :member, :member_id) |> to_string()
    as_of_field = Keyword.get(opts, :as_of, :as_of) |> to_string()

    category_spec =
      case Keyword.get(opts, :category, :category) do
        :any -> :any
        {:literal, val} when is_binary(val) -> {:literal, Comparison.fold_trim(val)}
        {:literal, val} -> {:literal, val}
        field -> to_string(field)
      end

    {:roster_compiled, roster_name, member_field, category_spec, as_of_field}
  end

  defp compile(other, _inputs, _derived, _rosters), do: other

  defp decimal_field?(field, inputs, derived) do
    spec = if is_map(inputs), do: Map.get(inputs, field)

    spec == :decimal or match?(%{type: :decimal}, spec) or
      match?(%{"type" => "decimal"}, Map.get(derived, field))
  end

  defp build_membership_sets(values) do
    {strs, dates, others} =
      Enum.reduce(values, {[], [], []}, fn
        v, {s, d, o} when is_binary(v) ->
          folded = Comparison.fold_trim(v)

          case try_iso_date(v) do
            {:ok, date} -> {[folded | s], [date | d], o}
            :error -> {[folded | s], d, o}
          end

        %Date{} = date, {s, d, o} ->
          {s, [date | d], o}

        v, {s, d, o} ->
          {s, d, [v | o]}
      end)

    str_map = if strs == [], do: nil, else: Map.new(strs, &{&1, true})
    date_map = if dates == [], do: nil, else: Map.new(dates, &{&1, true})
    {str_map, date_map, Enum.reverse(others)}
  end

  defp try_iso_date(bin) when is_binary(bin) do
    trimmed = Comparison.fast_trim(bin)

    case trimmed do
      <<c, _::binary>> when byte_size(trimmed) >= 10 and (c in ?0..?9 or c == ?- or c == ?+) ->
        case Date.from_iso8601(trimmed) do
          {:ok, _} = ok -> ok
          {:error, _} -> :error
        end

      _ ->
        :error
    end
  end

  # The legacy compound evaluator turns errors into false and visits every
  # branch. Only reuse its leaves when needed, and never expose candidate values in traces.
  def evaluate(_, _, rule_index, budget) when budget < 0 do
    error([rule_index], :work_limit)
  end

  def evaluate(conditions, context, rule_index, budget) do
    group_all(conditions, 0, context, [rule_index], budget, true, [])
  end

  defp group_all([], _idx, context, _path, budget, passed, traces) do
    {:ok, passed, finalize_traces(context, traces), budget}
  end

  defp group_all([condition | rest], idx, context, path, budget, false, traces) do
    if context.explain do
      skipped = %{op: orig_op(condition), code: :skipped}
      group_all(rest, idx + 1, context, path, budget, false, [skipped | traces])
    else
      {:ok, false, [], budget}
    end
  end

  defp group_all([condition | rest], idx, context, path, budget, true, traces) do
    case visit(condition, context, [idx | path], budget) do
      {:ok, result, trace, left} ->
        traces = if context.explain, do: [trace | traces], else: traces
        group_all(rest, idx + 1, context, path, left, result, traces)

      {:error, _} = err ->
        err
    end
  end

  defp group_any([], _idx, context, _path, budget, passed, traces) do
    {:ok, passed, finalize_traces(context, traces), budget}
  end

  defp group_any([condition | rest], idx, context, path, budget, true, traces) do
    if context.explain do
      skipped = %{op: orig_op(condition), code: :skipped}
      group_any(rest, idx + 1, context, path, budget, true, [skipped | traces])
    else
      {:ok, true, [], budget}
    end
  end

  defp group_any([condition | rest], idx, context, path, budget, false, traces) do
    case visit(condition, context, [idx | path], budget) do
      {:ok, result, trace, left} ->
        traces = if context.explain, do: [trace | traces], else: traces
        group_any(rest, idx + 1, context, path, left, result, traces)

      {:error, _} = err ->
        err
    end
  end

  defp group_none([], _idx, context, _path, budget, passed, traces) do
    {:ok, passed, finalize_traces(context, traces), budget}
  end

  defp group_none([condition | rest], idx, context, path, budget, false, traces) do
    if context.explain do
      skipped = %{op: orig_op(condition), code: :skipped}
      group_none(rest, idx + 1, context, path, budget, false, [skipped | traces])
    else
      {:ok, false, [], budget}
    end
  end

  defp group_none([condition | rest], idx, context, path, budget, true, traces) do
    case visit(condition, context, [idx | path], budget) do
      {:ok, result, trace, left} ->
        traces = if context.explain, do: [trace | traces], else: traces
        group_none(rest, idx + 1, context, path, left, not result, traces)

      {:error, _} = err ->
        err
    end
  end

  defp finalize_traces(%{explain: true}, traces), do: Enum.reverse(traces)
  defp finalize_traces(_, _), do: []

  defp visit(condition, context, path, budget) do
    remaining = budget - cost(condition, context.candidate)

    if remaining < 0 do
      error(path, :work_limit)
    else
      if context.explain do
        case evaluate_node(condition, context, path, remaining) do
          {:ok, passed, detail, left} ->
            base = %{
              op: orig_op(condition),
              passed: passed,
              code: if(passed, do: :passed, else: :failed)
            }

            trace = if detail == nil, do: base, else: Map.merge(detail, base)
            {:ok, passed, trace, left}

          {:error, _} = err ->
            err
        end
      else
        case evaluate_node(condition, context, path, remaining) do
          {:ok, passed, _detail, left} -> {:ok, passed, nil, left}
          {:error, _} = err -> err
        end
      end
    end
  end

  # --- Compounds ---

  defp evaluate_node({:all, children}, context, path, budget) do
    case group_all(children, 0, context, [:conditions | path], budget, true, []) do
      {:ok, passed, traces, left} ->
        {:ok, passed, if(context.explain, do: %{children: traces}), left}

      {:error, _} = err ->
        err
    end
  end

  defp evaluate_node({:any, children}, context, path, budget) do
    case group_any(children, 0, context, [:conditions | path], budget, false, []) do
      {:ok, passed, traces, left} ->
        {:ok, passed, if(context.explain, do: %{children: traces}), left}

      {:error, _} = err ->
        err
    end
  end

  defp evaluate_node({:none, children}, context, path, budget) do
    case group_none(children, 0, context, [:conditions | path], budget, true, []) do
      {:ok, passed, traces, left} ->
        {:ok, passed, if(context.explain, do: %{children: traces}), left}

      {:error, _} = err ->
        err
    end
  end

  defp evaluate_node({:not, child}, context, path, budget) do
    case visit(child, context, [:condition | path], budget) do
      {:ok, passed, trace, left} ->
        {:ok, not passed, if(context.explain, do: %{child: trace}), left}

      {:error, _} = err ->
        err
    end
  end

  # --- Expressions & Predicates ---

  defp evaluate_node({:expr, program}, context, path, budget) do
    case Expression.evaluate(
           program,
           context.candidate,
           context.expression_budget,
           context.explain
         ) do
      {:ok, passed, events} ->
        {:ok, passed, if(context.explain, do: %{events: events}), budget}

      {:error, diagnostic} ->
        {:error, [Map.put(diagnostic, :pointer, build_pointer([:expression | path]))]}
    end
  end

  defp evaluate_node({:pred, name, args}, context, path, budget) do
    case Map.fetch(context.predicates, name) do
      {:ok, %{function: function}} ->
        case function.(context.candidate, args) do
          passed when is_boolean(passed) ->
            {:ok, passed, if(context.explain, do: %{predicate: name}), budget}

          _ ->
            error(path, :invalid_predicate_result)
        end

      :error ->
        error(path, :unknown_predicate)
    end
  catch
    _, _ -> error(path, :predicate_failed)
  end

  # --- Compiled Equality ---

  defp evaluate_node({:eq_str, field, folded}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, actual} when is_binary(actual) and actual != "" ->
          Comparison.fold_trim(actual) === folded

        _ ->
          false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:eq_str_date, field, folded, date}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, actual} when is_binary(actual) and actual != "" ->
          Comparison.fold_trim(actual) === folded

        {:ok, %Date{} = actual} ->
          actual == date

        _ ->
          false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:eq_date, field, expected}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, %Date{} = actual} -> actual == expected
        {:ok, actual} when is_binary(actual) and actual != "" -> coerce_date(actual) == expected
        {:ok, %DateTime{} = actual} -> DateTime.to_date(actual) == expected
        {:ok, %NaiveDateTime{} = actual} -> NaiveDateTime.to_date(actual) == expected
        _ -> false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:eq_val, field, expected}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, nil} -> false
        {:ok, ""} -> false
        {:ok, actual} -> actual == expected
        :error -> false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:neq_str, field, folded}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, nil} -> false
        {:ok, ""} -> false
        {:ok, actual} when is_binary(actual) -> Comparison.fold_trim(actual) !== folded
        {:ok, _actual} -> true
        :error -> false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:neq_str_date, field, folded, date}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, nil} -> false
        {:ok, ""} -> false
        {:ok, actual} when is_binary(actual) -> Comparison.fold_trim(actual) !== folded
        {:ok, %Date{} = actual} -> actual != date
        {:ok, _actual} -> true
        :error -> false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:neq_date, field, expected}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, nil} -> false
        {:ok, ""} -> false
        {:ok, %Date{} = actual} -> actual != expected
        {:ok, actual} when is_binary(actual) -> coerce_date(actual) != expected
        {:ok, %DateTime{} = actual} -> DateTime.to_date(actual) != expected
        {:ok, %NaiveDateTime{} = actual} -> NaiveDateTime.to_date(actual) != expected
        {:ok, _actual} -> true
        :error -> false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:neq_val, field, expected}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, nil} -> false
        {:ok, ""} -> false
        {:ok, actual} -> actual != expected
        :error -> false
      end

    {:ok, passed, nil, budget}
  end

  # --- Compiled Membership (in / not_in) ---

  defp evaluate_node(
         {:in_compiled, field, _cost, str_set, date_set, others},
         context,
         _path,
         budget
       ) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, nil} -> false
        {:ok, ""} -> false
        {:ok, actual} -> member_compiled?(actual, str_set, date_set, others)
        :error -> false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node(
         {:not_in_compiled, field, _cost, str_set, date_set, others},
         context,
         _path,
         budget
       ) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, nil} -> false
        {:ok, ""} -> false
        {:ok, actual} -> not member_compiled?(actual, str_set, date_set, others)
        :error -> false
      end

    {:ok, passed, nil, budget}
  end

  # --- Compiled String Matching ---

  defp evaluate_node({:contains_ci, field, needle}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, actual} when is_binary(actual) and actual != "" ->
          :binary.match(Comparison.fast_downcase(actual), needle) != :nomatch

        _ ->
          false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:starts_with_ci, field, prefix}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, actual} when is_binary(actual) ->
          String.starts_with?(Comparison.fast_downcase(actual), prefix)

        _ ->
          false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:ends_with_ci, field, suffix}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, actual} when is_binary(actual) ->
          String.ends_with?(Comparison.fast_downcase(actual), suffix)

        _ ->
          false
      end

    {:ok, passed, nil, budget}
  end

  # --- Compiled Collections (has / has_any / has_all) ---

  defp evaluate_node({:has_str, field, folded}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, values} when is_list(values) ->
          list_has_str?(values, folded)

        _ ->
          false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:has_str_date, field, folded, date}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, values} when is_list(values) ->
          Enum.any?(values, fn
            v when is_binary(v) -> Comparison.fold_trim(v) === folded
            %Date{} = d -> d == date
            _ -> false
          end)

        _ ->
          false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:has_val, field, expected}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, values} when is_list(values) ->
          Enum.any?(values, &(&1 == expected))

        _ ->
          false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:has_any_str, field, _len, nil}, context, _path, budget) do
    _ = Map.fetch(context.candidate, field)
    {:ok, false, nil, budget}
  end

  defp evaluate_node({:has_any_str, field, _len, str_set}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, values} when is_list(values) ->
          list_has_any_str?(values, str_set)

        _ ->
          false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:has_all_str, field, _len, nil}, context, _path, budget) do
    passed = match?({:ok, values} when is_list(values), Map.fetch(context.candidate, field))
    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:has_all_str, field, _len, str_set}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, values} when is_list(values) ->
          list_has_all_str?(values, str_set)

        _ ->
          false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:has_any_mixed, field, _len, expected}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, values} when is_list(values) ->
          Enum.any?(expected, fn w -> Enum.any?(values, &equals_ci?(&1, w)) end)

        _ ->
          false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:has_all_mixed, field, _len, expected}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, values} when is_list(values) ->
          Enum.all?(expected, fn w -> Enum.any?(values, &equals_ci?(&1, w)) end)

        _ ->
          false
      end

    {:ok, passed, nil, budget}
  end

  # --- Compiled Ordered & Between ---

  defp evaluate_node({:ord_dec, op, field, parsed_expected}, context, path, budget) do
    case Map.get(context.candidate, field) do
      actual when actual in [nil, ""] ->
        {:ok, false, nil, budget}

      actual ->
        case Comparison.checked_decimal_parsed(op, actual, parsed_expected) do
          :invalid -> error(path, :type_mismatch)
          result -> {:ok, result, nil, budget}
        end
    end
  end

  defp evaluate_node({:ord_val, op, field, parsed_expected, raw_expected}, context, path, budget) do
    case Map.get(context.candidate, field) do
      actual when actual in [nil, ""] ->
        {:ok, false, nil, budget}

      actual ->
        case Comparison.checked_value_parsed(op, actual, parsed_expected, raw_expected) do
          :invalid -> error(path, :type_mismatch)
          result -> {:ok, result, nil, budget}
        end
    end
  end

  defp evaluate_node({:between_dec, field, low_p, high_p}, context, path, budget) do
    case Map.get(context.candidate, field) do
      actual when actual in [nil, ""] ->
        {:ok, false, nil, budget}

      actual ->
        case Comparison.parse_decimal(actual) do
          :invalid ->
            error(path, :type_mismatch)

          {:ok, left_dec} ->
            check_between_dec(left_dec, low_p, high_p, path, budget)
        end
    end
  end

  defp evaluate_node(
         {:between_val, field, low_p, raw_low, high_p, raw_high},
         context,
         path,
         budget
       ) do
    case Map.get(context.candidate, field) do
      actual when actual in [nil, ""] ->
        {:ok, false, nil, budget}

      actual ->
        check_between_val(actual, low_p, raw_low, high_p, raw_high, path, budget)
    end
  end

  # --- Compiled Temporal & Overlaps ---

  defp evaluate_node({:timestamp_compiled, field, op, parsed_expected}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, value} -> Comparison.timestamp_parsed(op, value, parsed_expected)
        :error -> false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node(
         {:overlaps_compiled, start_field, end_field, f_val, t_val, valid},
         context,
         _path,
         budget
       ) do
    passed =
      if valid do
        case {Map.fetch(context.candidate, start_field), Map.fetch(context.candidate, end_field)} do
          {{:ok, start}, {:ok, finish}} ->
            Comparison.overlaps_parsed?(start, finish, f_val, t_val)

          _ ->
            false
        end
      else
        false
      end

    {:ok, passed, nil, budget}
  end

  # --- Compiled Roster ---

  defp evaluate_node(
         {:roster_compiled, roster_name, member_field, category_spec, as_of_field},
         context,
         _path,
         budget
       ) do
    cand = context.candidate

    passed =
      with {:ok, table} <- Map.fetch(context.rosters, roster_name),
           {:ok, member} when member not in [nil, ""] <- Map.fetch(cand, member_field),
           {:ok, as_of} when as_of not in [nil, ""] <- Map.fetch(cand, as_of_field) do
        category =
          case category_spec do
            :any -> :any
            {:literal, val} -> val
            cat_field -> Map.get(cand, cat_field)
          end

        Roster.member_in_table?(table, member, category, coerce_date_or_pass(as_of))
      else
        _ -> false
      end

    {:ok, passed, nil, budget}
  end

  # --- Direct Leaf Ops ---

  defp evaluate_node({:exists, field}, context, _path, budget) do
    {:ok, Map.has_key?(context.candidate, field), nil, budget}
  end

  defp evaluate_node({:missing, field}, context, _path, budget) do
    {:ok, not Map.has_key?(context.candidate, field), nil, budget}
  end

  defp evaluate_node({:is_null, field}, context, _path, budget) do
    {:ok, Map.fetch(context.candidate, field) == {:ok, nil}, nil, budget}
  end

  defp evaluate_node({:blank, field}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        :error -> true
        {:ok, nil} -> true
        {:ok, ""} -> true
        _ -> false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:present, field}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        :error -> false
        {:ok, nil} -> false
        {:ok, ""} -> false
        _ -> true
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:compare_fields, field, op, other_field}, context, _path, budget)
       when op in [:eq, :neq, :gt, :gte, :lt, :lte] do
    cand = context.candidate

    passed =
      with {:ok, left} when left not in [nil, ""] <- Map.fetch(cand, field),
           {:ok, right} when right not in [nil, ""] <- Map.fetch(cand, other_field) do
        Comparison.fields(op, left, right, %{case_sensitive: false})
      else
        _ -> false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:approx, field, expected, tolerance}, context, _path, budget) do
    passed =
      case Map.fetch(context.candidate, field) do
        {:ok, value}
        when is_number(value) and is_number(expected) and
               is_number(tolerance) and tolerance >= 0 ->
          within_tolerance?(value, expected, tolerance)

        _ ->
          false
      end

    {:ok, passed, nil, budget}
  end

  defp evaluate_node({:length, field, op, expected}, context, _path, budget) do
    passed =
      if is_integer(expected) and expected >= 0 do
        case Map.fetch(context.candidate, field) do
          {:ok, value} ->
            case Comparison.length_of(value) do
              {:ok, count} -> Comparison.compare(op, count, expected)
              :invalid -> false
            end

          :error ->
            false
        end
      else
        false
      end

    {:ok, passed, nil, budget}
  end

  # Fallback for any uncompiled legacy tuple
  defp evaluate_node({op, field, expected}, context, path, budget)
       when op in [:lt, :lte, :gt, :gte] do
    ordered(context, field, [{op, expected}], path, budget)
  end

  defp evaluate_node({:between, field, low, high}, context, path, budget) do
    ordered(context, field, [gte: low, lte: high], path, budget)
  end

  defp evaluate_node(condition, context, path, budget) do
    case Condition.explain(condition, context.candidate, context) do
      %{error: _} -> error(path, :invalid_condition)
      %{passed: passed} -> {:ok, passed, nil, budget}
    end
  end

  # --- Helpers ---

  defp check_between_dec(left_dec, low_p, high_p, path, budget) do
    low_res =
      case low_p do
        nil -> {:ok, true}
        {:ok, low_dec} -> {:ok, Decimal.compare(left_dec, low_dec) in [:gt, :eq]}
        :invalid -> :invalid
      end

    case low_res do
      :invalid ->
        error(path, :type_mismatch)

      {:ok, low_ok} ->
        case high_p do
          nil ->
            {:ok, low_ok, nil, budget}

          {:ok, high_dec} ->
            {:ok, low_ok and Decimal.compare(left_dec, high_dec) in [:lt, :eq], nil, budget}

          :invalid ->
            error(path, :type_mismatch)
        end
    end
  end

  defp check_between_val(actual, low_p, raw_low, high_p, raw_high, path, budget) do
    low_res =
      if is_nil(raw_low) do
        true
      else
        Comparison.checked_value_parsed(:gte, actual, low_p, raw_low)
      end

    case low_res do
      :invalid ->
        error(path, :type_mismatch)

      low_ok ->
        if is_nil(raw_high) do
          {:ok, low_ok, nil, budget}
        else
          case Comparison.checked_value_parsed(:lte, actual, high_p, raw_high) do
            :invalid -> error(path, :type_mismatch)
            high_ok -> {:ok, low_ok and high_ok, nil, budget}
          end
        end
    end
  end

  defp ordered(context, field, bounds, path, budget) do
    actual = context.candidate[field]
    spec = if is_map(context.inputs), do: context.inputs[field]

    if actual in [nil, ""] do
      {:ok, false, nil, budget}
    else
      Enum.reduce_while(bounds, {:ok, true, nil, budget}, fn
        {_, nil}, acc ->
          {:cont, acc}

        {op, expected}, {:ok, passed, _, _} ->
          case Comparison.checked(op, actual, expected, spec) do
            :invalid -> {:halt, error(path, :type_mismatch)}
            result -> {:cont, {:ok, passed and result, nil, budget}}
          end
      end)
    end
  end

  defp member_compiled?(actual, str_map, date_map, _others) when is_binary(actual) do
    (str_map != nil and :maps.is_key(Comparison.fold_trim(actual), str_map)) or
      (date_map != nil and
         case try_iso_date(actual) do
           {:ok, d} -> :maps.is_key(d, date_map)
           :error -> false
         end)
  end

  defp member_compiled?(%Date{} = actual, _str_map, date_map, _others) do
    date_map != nil and :maps.is_key(actual, date_map)
  end

  defp member_compiled?(%DateTime{} = actual, _str_map, date_map, others) do
    (date_map != nil and :maps.is_key(DateTime.to_date(actual), date_map)) or
      (others != [] and Enum.any?(others, &(actual == &1)))
  end

  defp member_compiled?(%NaiveDateTime{} = actual, _str_map, date_map, others) do
    (date_map != nil and :maps.is_key(NaiveDateTime.to_date(actual), date_map)) or
      (others != [] and Enum.any?(others, &(actual == &1)))
  end

  defp member_compiled?(actual, _str_map, _date_map, others) do
    others != [] and Enum.any?(others, &(actual == &1))
  end

  defp list_has_str?([], _folded), do: false

  defp list_has_str?([v | rest], folded) do
    if is_binary(v) and Comparison.fold_trim(v) === folded do
      true
    else
      list_has_str?(rest, folded)
    end
  end

  defp list_has_any_str?([], _str_map), do: false

  defp list_has_any_str?([v | rest], str_map) do
    if is_binary(v) and :maps.is_key(Comparison.fold_trim(v), str_map) do
      true
    else
      list_has_any_str?(rest, str_map)
    end
  end

  defp list_has_all_str?(_values, str_map) when map_size(str_map) == 0, do: true
  defp list_has_all_str?([], _str_map), do: false

  defp list_has_all_str?([v | rest], str_map) do
    if is_binary(v) do
      folded = Comparison.fold_trim(v)

      if :maps.is_key(folded, str_map) do
        list_has_all_str?(rest, Map.delete(str_map, folded))
      else
        list_has_all_str?(rest, str_map)
      end
    else
      list_has_all_str?(rest, str_map)
    end
  end

  defp equals_ci?(left, right) when is_binary(left) and is_binary(right) do
    Comparison.fold_trim(left) === Comparison.fold_trim(right)
  end

  defp equals_ci?(%Date{} = left, right), do: left == coerce_date_or_pass(right)
  defp equals_ci?(left, %Date{} = right), do: coerce_date_or_pass(left) == right
  defp equals_ci?(left, right), do: left == right

  defp coerce_date(bin) do
    case try_iso_date(bin) do
      {:ok, date} -> date
      :error -> bin
    end
  end

  defp coerce_date_or_pass(%Date{} = date), do: date
  defp coerce_date_or_pass(%DateTime{} = dt), do: DateTime.to_date(dt)
  defp coerce_date_or_pass(%NaiveDateTime{} = dt), do: NaiveDateTime.to_date(dt)
  defp coerce_date_or_pass(v) when is_binary(v), do: coerce_date(v)
  defp coerce_date_or_pass(v), do: v

  defp within_tolerance?(actual, expected, tolerance) do
    abs(actual - expected) <= tolerance
  rescue
    ArithmeticError -> false
  end

  # Charge the maximum number of comparisons before scanning collections.
  defp cost({op, _, cost, _, _, _}, _) when op in [:in_compiled, :not_in_compiled], do: cost
  defp cost({op, _, values}, _) when op in [:in, :not_in], do: 1 + length(values)

  defp cost({op, field, expected_len, _}, candidate)
       when op in [:has_any_str, :has_all_str, :has_any_mixed, :has_all_mixed] do
    1 + expected_len * max(1, list_size(candidate[field]))
  end

  defp cost({op, field, values}, candidate) when op in [:has_any, :has_all] do
    1 + length(values) * max(1, list_size(candidate[field]))
  end

  defp cost({op, field, _}, candidate) when op in [:has_str, :has_val, :has],
    do: 1 + list_size(candidate[field])

  defp cost({:has_str_date, field, _, _}, candidate), do: 1 + list_size(candidate[field])
  defp cost({:length, field, _, _}, candidate), do: 1 + list_size(candidate[field])
  defp cost(_, _), do: 1

  defp list_size(list) when is_list(list), do: length(list)
  defp list_size(_), do: 0

  # Recover original public operator atom for trace outputs.
  defp orig_op({:eq_str, _, _}), do: :eq
  defp orig_op({:eq_str_date, _, _, _}), do: :eq
  defp orig_op({:eq_date, _, _}), do: :eq
  defp orig_op({:eq_val, _, _}), do: :eq
  defp orig_op({:neq_str, _, _}), do: :neq
  defp orig_op({:neq_str_date, _, _, _}), do: :neq
  defp orig_op({:neq_date, _, _}), do: :neq
  defp orig_op({:neq_val, _, _}), do: :neq
  defp orig_op({:in_compiled, _, _, _, _, _}), do: :in
  defp orig_op({:not_in_compiled, _, _, _, _, _}), do: :not_in
  defp orig_op({:contains_ci, _, _}), do: :contains
  defp orig_op({:starts_with_ci, _, _}), do: :starts_with
  defp orig_op({:ends_with_ci, _, _}), do: :ends_with
  defp orig_op({:has_str, _, _}), do: :has
  defp orig_op({:has_str_date, _, _, _}), do: :has
  defp orig_op({:has_val, _, _}), do: :has
  defp orig_op({:has_any_str, _, _, _}), do: :has_any
  defp orig_op({:has_any_mixed, _, _, _}), do: :has_any
  defp orig_op({:has_all_str, _, _, _}), do: :has_all
  defp orig_op({:has_all_mixed, _, _, _}), do: :has_all
  defp orig_op({:ord_dec, op, _, _}), do: op
  defp orig_op({:ord_val, op, _, _, _}), do: op
  defp orig_op({:between_dec, _, _, _}), do: :between
  defp orig_op({:between_val, _, _, _, _, _}), do: :between
  defp orig_op({:timestamp_compiled, _, _, _}), do: :timestamp
  defp orig_op({:overlaps_compiled, _, _, _, _, _}), do: :overlaps
  defp orig_op({:roster_compiled, _, _, _, _}), do: :roster
  defp orig_op(tuple), do: elem(tuple, 0)

  # Lazy JSON pointer construction — only runs on error paths.
  defp build_pointer(segments) do
    [rule_index | rest] = Enum.reverse(segments)
    base = "/rules/#{rule_index}/conditions"

    Enum.reduce(rest, base, fn
      idx, acc when is_integer(idx) -> acc <> "/" <> Integer.to_string(idx)
      :conditions, acc -> acc <> "/conditions"
      :condition, acc -> acc <> "/condition"
      :expression, acc -> acc <> "/expression"
    end)
  end

  defp error(path, code), do: {:error, [%{pointer: build_pointer(path), code: code}]}
end
