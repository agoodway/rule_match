defmodule RuleMatch.Bench.CLI do
  @moduledoc false

  alias RuleMatch.Bench.{Profiler, Report, Runner, Suites}

  @doc "Entry point for `mix bench` and `bench/run.exs`."
  def run(args) do
    {opts, _rest, invalid} =
      OptionParser.parse(args,
        strict: [
          suite: :keep,
          only: :string,
          profile: :string,
          save: :string,
          compare: :string,
          fail_on_regression: :float,
          noise_floor: :float,
          skip_scale: :boolean,
          skip_memory: :boolean,
          list: :boolean,
          help: :boolean
        ],
        aliases: [
          s: :suite,
          o: :only,
          p: :profile,
          c: :compare,
          l: :list,
          h: :help
        ]
      )

    if invalid != [] do
      bad = Enum.map_join(invalid, ", ", &elem(&1, 0))
      halt_error("Unknown option(s): #{bad}\n\n#{run_usage()}")
    end

    cond do
      opts[:help] ->
        IO.puts(run_usage())

      opts[:list] ->
        print_list()

      true ->
        execute_run(opts)
    end
  end

  @doc "Entry point for `mix bench.compare` and `bench/compare.exs`."
  def compare(args) do
    {opts, rest, invalid} =
      OptionParser.parse(args,
        strict: [
          fail_on_regression: :float,
          noise_floor: :float,
          help: :boolean
        ],
        aliases: [h: :help]
      )

    if invalid != [] do
      bad = Enum.map_join(invalid, ", ", &elem(&1, 0))
      halt_error("Unknown option(s): #{bad}\n\n#{compare_usage()}")
    end

    cond do
      opts[:help] ->
        IO.puts(compare_usage())

      length(rest) != 2 ->
        halt_error("Expected two snapshot tags or file paths.\n\n#{compare_usage()}")

      true ->
        [base_arg, curr_arg] = rest

        with {:ok, baseline} <- load_or_halt(base_arg),
             {:ok, current} <- load_or_halt(curr_arg) do
          compare_opts =
            opts
            |> Keyword.take([:fail_on_regression, :noise_floor])

          case Report.compare(baseline, current, compare_opts) do
            {:ok, _} -> :ok
            {:regression, _} -> System.halt(1)
          end
        end
    end
  end

  @doc "Entry point for `mix bench.profile` and `bench/profile.exs`."
  def profile(args) do
    {opts, rest, invalid} =
      OptionParser.parse(args,
        strict: [
          mode: :string,
          iters: :integer,
          top: :integer,
          rule_match_only: :boolean,
          help: :boolean
        ],
        aliases: [
          m: :mode,
          n: :iters,
          t: :top,
          h: :help
        ]
      )

    if invalid != [] do
      bad = Enum.map_join(invalid, ", ", &elem(&1, 0))
      halt_error("Unknown option(s): #{bad}\n\n#{profile_usage()}")
    end

    cond do
      opts[:help] ->
        IO.puts(profile_usage())

      length(rest) != 1 ->
        halt_error("Expected one scenario id or unique substring.\n\n#{profile_usage()}")

      true ->
        [query] = rest
        mode = parse_profile_mode(opts[:mode] || "both")

        prof_opts = [
          mode: mode,
          iters: opts[:iters],
          top: opts[:top] || 25,
          rule_match_only: opts[:rule_match_only] || false
        ]

        case Profiler.run(query, prof_opts) do
          :ok ->
            :ok

          {:error, :not_found} ->
            halt_error(
              "No scenario matched #{inspect(query)}. Run `mix bench --list` to see all scenarios."
            )

          {:error, {:ambiguous, matches}} ->
            halt_error(
              "Ambiguous scenario #{inspect(query)}; matched:\n  " <> Enum.join(matches, "\n  ")
            )

          {:error, :tprof_unavailable} ->
            halt_error(
              "Erlang :tprof is unavailable on this runtime (requires OTP 27+ with :tools)."
            )
        end
    end
  end

  defp execute_run(opts) do
    profile = parse_bench_profile(opts[:profile] || "standard")
    suites = parse_suites(Keyword.get_values(opts, :suite))

    scenarios =
      Suites.filter(
        suites: suites,
        only: opts[:only],
        skip_scale: opts[:skip_scale] || false
      )

    if scenarios == [] do
      halt_error("No benchmark scenarios matched the given filters.")
    end

    meta = Report.metadata(profile)
    total = length(scenarios)

    IO.puts("Running #{total} benchmark scenario(s) (profile=#{profile})...")

    results =
      scenarios
      |> Enum.with_index(1)
      |> Enum.map(fn {scenario, idx} ->
        IO.write("  [#{idx}/#{total}] #{scenario.id} ... ")
        t0 = System.monotonic_time(:millisecond)

        res =
          Runner.run(scenario,
            profile: profile,
            skip_memory: opts[:skip_memory] || false
          )

        elapsed_ms = System.monotonic_time(:millisecond) - t0

        summary =
          if res.mode == "concurrent" do
            "#{Report.format_ips(res.ips)} (#{elapsed_ms} ms)"
          else
            "p50=#{Report.format_time(res.p50_ns)}, alloc=#{Report.format_bytes(res.bytes_per_op)} (#{elapsed_ms} ms)"
          end

        IO.puts(summary)
        res
      end)

    Report.print_run(meta, results)
    snapshot = Report.build_snapshot(meta, results)

    if save_target = opts[:save] do
      path = Report.save(snapshot, save_target)
      IO.puts("\nSaved snapshot to #{path}")
    end

    if compare_target = opts[:compare] do
      {:ok, baseline} = load_or_halt(compare_target)

      compare_opts =
        opts
        |> Keyword.take([:fail_on_regression, :noise_floor])

      case Report.compare(baseline, snapshot, compare_opts) do
        {:ok, _} -> :ok
        {:regression, _} -> System.halt(1)
      end
    end
  end

  defp print_list do
    IO.puts("\nAvailable benchmark suites and scenarios:\n")

    for suite <- Suites.suite_names() do
      IO.puts("== #{suite} ==")

      for s <- Suites.filter(suites: [suite]) do
        tags = if :scale in s.tags, do: " [scale]", else: ""
        IO.puts("  #{String.pad_trailing(s.id, 42)} #{s.description}#{tags}")
      end

      IO.puts("")
    end
  end

  defp parse_suites([]), do: []

  defp parse_suites(values) do
    valid = Map.new(Suites.suite_names(), &{Atom.to_string(&1), &1})

    values
    |> Enum.flat_map(&String.split(&1, ",", trim: true))
    |> Enum.map(fn raw ->
      name = String.trim(raw)

      case Map.fetch(valid, name) do
        {:ok, atom} ->
          atom

        :error ->
          halt_error(
            "Unknown suite #{inspect(name)}. Valid suites: #{Enum.join(Map.keys(valid), ", ")}"
          )
      end
    end)
    |> Enum.uniq()
  end

  defp parse_bench_profile("quick"), do: :quick
  defp parse_bench_profile("standard"), do: :standard
  defp parse_bench_profile("thorough"), do: :thorough

  defp parse_bench_profile(other) do
    halt_error("Unknown profile #{inspect(other)}. Valid profiles: quick, standard, thorough")
  end

  defp parse_profile_mode("both"), do: :both
  defp parse_profile_mode("time"), do: :time
  defp parse_profile_mode("memory"), do: :memory

  defp parse_profile_mode(other) do
    halt_error("Unknown mode #{inspect(other)}. Valid modes: both, time, memory")
  end

  defp load_or_halt(target) do
    case Report.load(target) do
      {:ok, data} ->
        {:ok, data}

      {:error, reason} ->
        halt_error("Could not load snapshot #{inspect(target)}: #{inspect(reason)}")
    end
  end

  defp halt_error(message) do
    IO.puts(:stderr, "Error: #{message}")
    System.halt(1)
  end

  defp run_usage do
    """
    Usage: mix bench [options]
           MIX_ENV=test mix run --no-start bench/run.exs [options]

    Options:
      -s, --suite SUITE           Run only specified suite(s); comma-separated or repeatable
                                  (import, evaluate, operators, composition, legacy, concurrency)
      -o, --only PATTERN          Filter scenarios by case-insensitive regex on id/description
      -p, --profile PROFILE       Timing profile: quick, standard (default), thorough
          --skip-scale            Exclude heavy 5,000-rule scale scenarios
          --skip-memory           Skip allocation and reduction measurement phase
          --save TAG_OR_PATH      Save JSON snapshot (to bench/results/<tag>.json or path)
      -c, --compare TAG_OR_PATH   Compare results against a saved baseline snapshot
          --fail-on-regression N  Exit non-zero if any scenario p50 regresses by > N%
          --noise-floor N         Ignore deltas within ±N% in summary (default: 3.0)
      -l, --list                  List all suites and scenarios
      -h, --help                  Show this help
    """
  end

  defp compare_usage do
    """
    Usage: mix bench.compare BASELINE CURRENT [options]
           MIX_ENV=test mix run --no-start bench/compare.exs BASELINE CURRENT [options]

    Arguments:
      BASELINE, CURRENT           Snapshot tag name (in bench/results/) or JSON file path

    Options:
          --fail-on-regression N  Exit non-zero if any scenario p50 regresses by > N%
          --noise-floor N         Ignore deltas within ±N% in summary (default: 3.0)
      -h, --help                  Show this help
    """
  end

  defp profile_usage do
    """
    Usage: mix bench.profile SCENARIO [options]
           MIX_ENV=test mix run --no-start bench/profile.exs SCENARIO [options]

    Arguments:
      SCENARIO                    Exact scenario id or unique substring (see `mix bench --list`)

    Options:
      -m, --mode MODE             both (default), time, or memory
      -n, --iters N               Number of iterations to profile (default: auto)
      -t, --top N                 Max functions to print per table (default: 25)
          --rule-match-only       Show only RuleMatch.* and Predicated.* functions
      -h, --help                  Show this help
    """
  end
end
