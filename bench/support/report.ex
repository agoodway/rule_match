defmodule RuleMatch.Bench.Report do
  @moduledoc false

  @results_dir Path.expand("../results", __DIR__)

  @doc "Collect host, VM, and git metadata for reproducible benchmark snapshots."
  @spec metadata(atom()) :: map()
  def metadata(profile) do
    caps = RuleMatch.capabilities()

    %{
      "timestamp" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "profile" => Atom.to_string(profile),
      "elixir" => System.version(),
      "otp" => System.otp_release(),
      "erts" => :erlang.system_info(:version) |> List.to_string(),
      "schedulers" => System.schedulers_online(),
      "wordsize" => :erlang.system_info(:wordsize),
      "cpu" => cpu_model(),
      "git_sha" => git(["rev-parse", "--short", "HEAD"]),
      "git_branch" => git(["rev-parse", "--abbrev-ref", "HEAD"]),
      "git_dirty" => git(["status", "--porcelain"]) not in [nil, ""],
      "capabilities" => %{
        "expression_versions" => caps.expression_versions,
        "formulas" => caps.formulas
      }
    }
  end

  @doc "Build a full JSON-ready snapshot map."
  @spec build_snapshot(map(), [map()]) :: map()
  def build_snapshot(meta, results) do
    %{
      "schema_version" => 1,
      "meta" => meta,
      "results" => Enum.map(results, &stringify_keys/1)
    }
  end

  @doc "Save a snapshot to a tag name under bench/results/ or to an explicit file path."
  @spec save(map(), String.t()) :: String.t()
  def save(snapshot, target) do
    path = resolve_save_path(target)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, RuleMatch.Codec.pretty(snapshot))
    path
  end

  @doc "Load a saved snapshot from a tag name under bench/results/ or an explicit file path."
  @spec load(String.t()) :: {:ok, map()} | {:error, term()}
  def load(target) do
    path = resolve_load_path(target)

    with {:ok, raw} <- File.read(path),
         {:ok, decoded} <- JSON.decode(raw) do
      {:ok, decoded}
    end
  end

  @doc "Print environment header and formatted tables grouped by suite."
  @spec print_run(map(), [map()]) :: :ok
  def print_run(meta, results) do
    print_header(meta)

    results
    |> Enum.group_by(& &1.suite)
    |> then(fn grouped ->
      suites_in_order =
        results
        |> Enum.map(& &1.suite)
        |> Enum.uniq()

      for suite <- suites_in_order do
        print_suite_table(suite, Map.fetch!(grouped, suite))
      end
    end)

    :ok
  end

  @doc """
  Compare two snapshots (`baseline` vs `current`), print a side-by-side table,
  and return `{:ok, summary}` or `{:regression, summary}` when `fail_on_regression`
  threshold (percent slower on p50) is exceeded.
  """
  @spec compare(map(), map(), keyword()) :: {:ok, map()} | {:regression, map()}
  def compare(baseline, current, opts \\ []) do
    threshold_pct = Keyword.get(opts, :fail_on_regression, nil)
    noise_floor_pct = Keyword.get(opts, :noise_floor, 3.0)

    base_map = Map.new(baseline["results"], &{&1["id"], &1})
    curr_results = current["results"]

    rows =
      for curr <- curr_results,
          base = Map.get(base_map, curr["id"]),
          base != nil do
        build_diff_row(base, curr, noise_floor_pct)
      end

    print_compare_header(baseline["meta"], current["meta"])
    print_compare_table(rows)

    improved = Enum.count(rows, &(&1.status == :faster))
    regressed = Enum.count(rows, &(&1.status == :slower))
    unchanged = Enum.count(rows, &(&1.status == :same))

    geo_speedup = geometric_mean(Enum.map(rows, & &1.speedup))

    IO.puts("")

    IO.puts(
      "Summary: #{length(rows)} matched · " <>
        "#{improved} faster · #{regressed} slower · #{unchanged} within ±#{noise_floor_pct}% · " <>
        "geomean speedup #{format_speedup(geo_speedup)}"
    )

    breaches =
      if is_number(threshold_pct) do
        Enum.filter(rows, fn row ->
          # Only flag latency regressions above threshold when reductions did not drop meaningfully.
          row.p50_delta_pct > threshold_pct
        end)
      else
        []
      end

    summary = %{
      matched: length(rows),
      improved: improved,
      regressed: regressed,
      unchanged: unchanged,
      geomean_speedup: geo_speedup,
      breaches: breaches,
      rows: rows
    }

    if breaches != [] do
      IO.puts(
        "\nRegression threshold (> +#{threshold_pct}% p50) exceeded by #{length(breaches)} scenario(s):"
      )

      for r <- breaches do
        IO.puts(
          "  - #{r.id}: #{format_time(r.base_p50)} -> #{format_time(r.curr_p50)} (#{format_delta(r.p50_delta_pct)})"
        )
      end

      {:regression, summary}
    else
      {:ok, summary}
    end
  end

  defp build_diff_row(base, curr, noise_floor_pct) do
    is_concurrent = curr["mode"] == "concurrent"

    {speedup, p50_delta_pct} =
      if is_concurrent do
        base_ips = max(0.0001, base["ips"] * 1.0)
        curr_ips = max(0.0001, curr["ips"] * 1.0)
        {curr_ips / base_ips, (base_ips / curr_ips - 1.0) * 100.0}
      else
        base_p50 = max(1.0, base["p50_ns"] * 1.0)
        curr_p50 = max(1.0, curr["p50_ns"] * 1.0)
        {base_p50 / curr_p50, (curr_p50 - base_p50) / base_p50 * 100.0}
      end

    p95_delta_pct = pct_delta(base["p95_ns"], curr["p95_ns"])
    mem_delta_pct = pct_delta(base["bytes_per_op"], curr["bytes_per_op"])
    reds_delta_pct = pct_delta(base["reds_per_op"], curr["reds_per_op"])

    status =
      cond do
        p50_delta_pct <= -noise_floor_pct -> :faster
        p50_delta_pct >= noise_floor_pct -> :slower
        true -> :same
      end

    %{
      id: curr["id"],
      mode: curr["mode"],
      status: status,
      speedup: speedup,
      base_p50: base["p50_ns"],
      curr_p50: curr["p50_ns"],
      base_ips: base["ips"],
      curr_ips: curr["ips"],
      p50_delta_pct: p50_delta_pct,
      p95_delta_pct: p95_delta_pct,
      base_bytes: base["bytes_per_op"],
      curr_bytes: curr["bytes_per_op"],
      mem_delta_pct: mem_delta_pct,
      base_reds: base["reds_per_op"],
      curr_reds: curr["reds_per_op"],
      reds_delta_pct: reds_delta_pct
    }
  end

  defp pct_delta(nil, _), do: nil
  defp pct_delta(_, nil), do: nil
  defp pct_delta(0, 0), do: 0.0
  defp pct_delta(0, _), do: nil
  defp pct_delta(base, curr), do: (curr - base) / base * 100.0

  defp geometric_mean([]), do: 1.0

  defp geometric_mean(values) do
    sum_log = Enum.reduce(values, 0.0, fn v, acc -> acc + :math.log(max(0.0001, v)) end)
    :math.exp(sum_log / length(values))
  end

  defp print_header(meta) do
    dirty = if meta["git_dirty"], do: " (dirty)", else: ""

    IO.puts(
      "\nRuleMatch Benchmark Suite · Elixir #{meta["elixir"]} · OTP #{meta["otp"]} · " <>
        "#{meta["schedulers"]} schedulers · profile=#{meta["profile"]}"
    )

    IO.puts(
      "Host: #{meta["cpu"]} · Git: #{meta["git_branch"] || "?"}@#{meta["git_sha"] || "?"}#{dirty}"
    )
  end

  defp print_suite_table(suite, rows) do
    IO.puts("\n== #{String.upcase(suite)} ==")

    is_concurrent = Enum.all?(rows, &(&1.mode == "concurrent"))

    if is_concurrent do
      headers = ["Scenario", "Workers", "Throughput", "Avg/op", "Total ops"]

      table_rows =
        Enum.map(rows, fn r ->
          [
            r.name,
            Integer.to_string(r[:workers] || 0),
            format_ips(r.ips),
            format_time(r.mean_ns),
            format_int(r.samples)
          ]
        end)

      render_table(headers, table_rows, [:left, :right, :right, :right, :right])
    else
      headers = ["Scenario", "p50", "p95", "p99", "IPS", "CV", "Alloc/op", "Reds/op"]

      table_rows =
        Enum.map(rows, fn r ->
          [
            r.name,
            format_time(r.p50_ns),
            format_time(r.p95_ns),
            format_time(r.p99_ns),
            format_ips(r.ips),
            format_pct(r.cv_pct),
            format_bytes(r.bytes_per_op),
            format_int(r.reds_per_op)
          ]
        end)

      render_table(
        headers,
        table_rows,
        [:left, :right, :right, :right, :right, :right, :right, :right]
      )
    end
  end

  defp print_compare_header(base_meta, curr_meta) do
    IO.puts("\n== COMPARISON ==")

    IO.puts(
      "Baseline: #{base_meta["git_branch"]}@#{base_meta["git_sha"]} (#{base_meta["timestamp"]}, profile=#{base_meta["profile"]})"
    )

    IO.puts(
      "Current:  #{curr_meta["git_branch"]}@#{curr_meta["git_sha"]} (#{curr_meta["timestamp"]}, profile=#{curr_meta["profile"]})"
    )
  end

  defp print_compare_table([]) do
    IO.puts("\nNo matching benchmark IDs between baseline and current snapshot.")
  end

  defp print_compare_table(rows) do
    IO.puts("")

    headers = ["Scenario", "Base", "Current", "Speedup", "p50 Δ", "Alloc Δ", "Reds Δ"]

    table_rows =
      Enum.map(rows, fn r ->
        {base_val, curr_val} =
          if r.mode == "concurrent" do
            {format_ips(r.base_ips), format_ips(r.curr_ips)}
          else
            {format_time(r.base_p50), format_time(r.curr_p50)}
          end

        [
          r.id,
          base_val,
          curr_val,
          format_speedup(r.speedup),
          format_delta(r.p50_delta_pct),
          format_delta(r.mem_delta_pct),
          format_delta(r.reds_delta_pct)
        ]
      end)

    render_table(headers, table_rows, [:left, :right, :right, :right, :right, :right, :right])
  end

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

  def format_time(nil), do: "-"
  def format_time(ns) when ns < 1_000, do: "#{round(ns)} ns"

  def format_time(ns) when ns < 1_000_000,
    do: "#{:erlang.float_to_binary(ns / 1_000, decimals: 1)} µs"

  def format_time(ns) when ns < 1_000_000_000,
    do: "#{:erlang.float_to_binary(ns / 1_000_000, decimals: 2)} ms"

  def format_time(ns), do: "#{:erlang.float_to_binary(ns / 1_000_000_000, decimals: 2)} s"

  def format_bytes(nil), do: "-"
  def format_bytes(b) when b < 1_024, do: "#{b} B"

  def format_bytes(b) when b < 1_048_576,
    do: "#{:erlang.float_to_binary(b / 1_024, decimals: 1)} KB"

  def format_bytes(b), do: "#{:erlang.float_to_binary(b / 1_048_576, decimals: 2)} MB"

  def format_ips(nil), do: "-"

  def format_ips(ips) when ips >= 1_000_000,
    do: "#{:erlang.float_to_binary(ips / 1_000_000, decimals: 2)}M/s"

  def format_ips(ips) when ips >= 1_000,
    do: "#{:erlang.float_to_binary(ips / 1_000, decimals: 1)}K/s"

  def format_ips(ips), do: "#{:erlang.float_to_binary(ips * 1.0, decimals: 1)}/s"

  def format_pct(nil), do: "-"
  def format_pct(v), do: "#{:erlang.float_to_binary(v * 1.0, decimals: 1)}%"

  def format_delta(nil), do: "-"

  def format_delta(v) do
    sign = if v > 0, do: "+", else: ""
    "#{sign}#{:erlang.float_to_binary(v * 1.0, decimals: 1)}%"
  end

  def format_speedup(v) do
    "#{:erlang.float_to_binary(v * 1.0, decimals: 2)}x"
  end

  def format_int(nil), do: "-"

  def format_int(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.graphemes()
    |> Enum.reverse()
    |> Enum.chunk_every(3)
    |> Enum.map(&Enum.reverse/1)
    |> Enum.reverse()
    |> Enum.map_join(",", &Enum.join/1)
  end

  defp resolve_save_path(target) do
    if String.contains?(target, "/") or String.ends_with?(target, ".json") do
      Path.expand(target)
    else
      Path.join(@results_dir, "#{target}.json")
    end
  end

  defp resolve_load_path(target) do
    if File.exists?(target) do
      Path.expand(target)
    else
      candidate = Path.join(@results_dir, "#{target}.json")
      if File.exists?(candidate), do: candidate, else: Path.expand(target)
    end
  end

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), stringify_keys(v)} end)
  end

  defp stringify_keys(list) when is_list(list), do: Enum.map(list, &stringify_keys/1)
  defp stringify_keys(v), do: v

  defp git(args) do
    case System.cmd("git", args, stderr_to_stdout: true) do
      {out, 0} -> String.trim(out)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp cpu_model do
    with {:ok, content} <- File.read("/proc/cpuinfo"),
         [_, model] <- Regex.run(~r/model name\s*:\s*(.+)/, content) do
      String.trim(model)
    else
      _ -> to_string(:erlang.system_info(:system_architecture))
    end
  end
end
