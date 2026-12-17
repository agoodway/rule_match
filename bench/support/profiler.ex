defmodule RuleMatch.Bench.Profiler do
  @moduledoc false
  @compile {:no_warn_undefined, :tprof}

  alias RuleMatch.Bench.{Report, Suites}

  @doc """
  Profile a single benchmark scenario by id or unique substring using OTP's `:tprof`.

  Options:
    * `:mode` - `:both` (default), `:time`, or `:memory`
    * `:iters` - iterations to profile (default: auto-selected)
    * `:top` - max rows to show per table (default: `25`)
    * `:rule_match_only` - filter to `RuleMatch.*` and `Predicated.*` modules (default: `false`)
  """
  @spec run(String.t(), keyword()) :: :ok | {:error, term()}
  def run(query, opts \\ []) do
    with {:ok, scenario} <- Suites.find(query),
         :ok <- ensure_tprof() do
      mode = Keyword.get(opts, :mode, :both)
      top = Keyword.get(opts, :top, 25)
      app_only? = Keyword.get(opts, :rule_match_only, false)

      state =
        case Map.get(scenario, :setup) do
          nil -> nil
          setup -> setup.()
        end

      fun =
        if is_function(scenario.fun, 1) do
          fn -> scenario.fun.(state) end
        else
          scenario.fun
        end

      # Verify and warm up first so compilation/caches don't skew profile.
      result = fun.()

      case Map.get(scenario, :verify) do
        nil -> :ok
        verify when is_function(verify, 1) -> verify.(result)
        verify when is_function(verify, 2) -> verify.(result, state)
      end

      {single_us, _} = :timer.tc(fun)
      iters = Keyword.get(opts, :iters) || auto_iters(single_us)

      IO.puts("\nProfiling #{scenario.id} (#{scenario.description})")

      IO.puts(
        "Warm single-call: #{Report.format_time(single_us * 1_000)} · profiling #{iters} iteration(s)"
      )

      if mode in [:both, :time] do
        profile_mode(fun, iters, :call_time, top, app_only?)
      end

      if mode in [:both, :memory] do
        profile_mode(fun, iters, :call_memory, top, app_only?)
      end

      :ok
    end
  end

  defp ensure_tprof do
    _ = Mix.ensure_application!(:tools)

    if Code.ensure_loaded?(:tprof) and function_exported?(:tprof, :profile, 2) do
      :ok
    else
      {:error, :tprof_unavailable}
    end
  rescue
    _ -> {:error, :tprof_unavailable}
  end

  defp auto_iters(single_us) do
    cond do
      single_us < 200 -> 100
      single_us < 2_000 -> 20
      single_us < 20_000 -> 5
      true -> 1
    end
  end

  defp profile_mode(fun, iters, type, top, app_only?) do
    {_, raw} = :tprof.profile(fn -> repeat(fun, iters) end, %{type: type, report: :return})
    inspected = :tprof.inspect(raw, :process, :measurement)

    {total, merged_entries} = aggregate_entries(inspected, type)

    filtered =
      merged_entries
      |> Enum.reject(fn {mod, _fa, _calls, _meas} ->
        mod in [__MODULE__, :tprof, :erl_eval]
      end)
      |> maybe_filter_app(app_only?)
      |> Enum.sort_by(fn {_, _, _, meas} -> -meas end)
      |> Enum.take(top)

    print_profile_table(type, total, iters, filtered)
  end

  defp aggregate_entries(inspected, type) do
    {total, by_mfa} =
      Enum.reduce(inspected, {0, %{}}, fn {_pid, {^type, pid_total, entries}}, {t_acc, m_acc} ->
        m_next =
          Enum.reduce(entries, m_acc, fn {mod, fa, calls, meas, _per, _pct}, acc ->
            Map.update(acc, {mod, fa}, {calls, meas}, fn {c, m} -> {c + calls, m + meas} end)
          end)

        {t_acc + pid_total, m_next}
      end)

    list =
      Enum.map(by_mfa, fn {{mod, fa}, {calls, meas}} ->
        {mod, fa, calls, meas}
      end)

    {total, list}
  end

  defp maybe_filter_app(entries, false), do: entries

  defp maybe_filter_app(entries, true) do
    Enum.filter(entries, fn {mod, _, _, _} ->
      name = Atom.to_string(mod)

      String.starts_with?(name, "Elixir.RuleMatch") or
        String.starts_with?(name, "Elixir.Predicated")
    end)
  end

  defp print_profile_table(:call_time, total_us, iters, entries) do
    IO.puts(
      "\n== CPU TIME (:tprof call_time · total #{Report.format_time(total_us * 1_000)} across #{iters} iter(s), #{Report.format_time(total_us * 1_000 / iters)}/op) =="
    )

    headers = ["Function", "Calls/op", "Time/op", "Per call", "%"]

    rows =
      Enum.map(entries, fn {mod, {f, a}, calls, meas_us} ->
        pct = if total_us > 0, do: meas_us / total_us * 100.0, else: 0.0

        [
          format_mfa(mod, f, a),
          format_calls(calls / iters),
          Report.format_time(meas_us * 1_000 / iters),
          Report.format_time(meas_us * 1_000 / max(1, calls)),
          Report.format_pct(pct)
        ]
      end)

    render_table(headers, rows, [:left, :right, :right, :right, :right])
  end

  defp print_profile_table(:call_memory, total_words, iters, entries) do
    wordsize = :erlang.system_info(:wordsize)
    total_bytes = total_words * wordsize

    IO.puts(
      "\n== MEMORY ALLOCATIONS (:tprof call_memory · total #{Report.format_bytes(total_bytes)} across #{iters} iter(s), #{Report.format_bytes(round(total_bytes / iters))}/op) =="
    )

    headers = ["Function", "Calls/op", "Alloc/op", "Per call", "%"]

    rows =
      Enum.map(entries, fn {mod, {f, a}, calls, meas_words} ->
        bytes = meas_words * wordsize
        pct = if total_words > 0, do: meas_words / total_words * 100.0, else: 0.0

        [
          format_mfa(mod, f, a),
          format_calls(calls / iters),
          Report.format_bytes(round(bytes / iters)),
          Report.format_bytes(round(bytes / max(1, calls))),
          Report.format_pct(pct)
        ]
      end)

    render_table(headers, rows, [:left, :right, :right, :right, :right])
  end

  defp format_mfa(mod, f, a) do
    mod_str =
      case Atom.to_string(mod) do
        "Elixir." <> rest -> rest
        other -> ":" <> other
      end

    "#{mod_str}.#{f}/#{a}"
  end

  defp format_calls(val) when val == trunc(val), do: Report.format_int(trunc(val))
  defp format_calls(val), do: :erlang.float_to_binary(val * 1.0, decimals: 1)

  defp render_table(headers, rows, alignments) do
    all_rows = [headers | rows]

    widths =
      0..(length(headers) - 1)
      |> Enum.map(fn col ->
        all_rows
        |> Enum.map(&(Enum.at(&1, col) |> String.length()))
        |> Enum.max()
      end)

    IO.puts(format_row(headers, widths, alignments))
    IO.puts(widths |> Enum.map(&String.duplicate("-", &1)) |> Enum.join("  "))

    for row <- rows do
      IO.puts(format_row(row, widths, alignments))
    end
  end

  defp format_row(cells, widths, alignments) do
    Enum.zip([cells, widths, alignments])
    |> Enum.map(fn
      {cell, width, :left} -> String.pad_trailing(cell, width)
      {cell, width, :right} -> String.pad_leading(cell, width)
    end)
    |> Enum.join("  ")
  end

  defp repeat(_fun, 0), do: :ok

  defp repeat(fun, n) do
    _ = fun.()
    repeat(fun, n - 1)
  end
end
