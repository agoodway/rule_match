defmodule RuleMatch.BenchSuiteTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias RuleMatch.Bench.{Report, Runner, Suites}

  test "every core benchmark scenario sets up, executes, and passes verification" do
    scenarios = Suites.filter(skip_scale: true)
    assert length(scenarios) >= 25

    ids = Enum.map(scenarios, & &1.id)
    assert length(ids) == length(Enum.uniq(ids))

    for scenario <- scenarios do
      state = if is_function(scenario[:setup], 0), do: scenario.setup.()

      result =
        if is_function(scenario.fun, 1) do
          scenario.fun.(state)
        else
          scenario.fun.()
        end

      case scenario[:verify] do
        nil -> :ok
        verify when is_function(verify, 1) -> verify.(result)
        verify when is_function(verify, 2) -> verify.(result, state)
      end
    end
  end

  test "runner measures latency, allocations, and reductions for serial scenarios" do
    {:ok, scenario} = Suites.find("evaluate/candidate_ingest_strings")
    result = Runner.run(scenario, profile: :quick)

    assert result.id == "evaluate/candidate_ingest_strings"
    assert result.mode == "serial"
    assert result.samples >= 12
    assert result.p50_ns > 0
    assert result.p95_ns >= result.p50_ns
    assert result.p99_ns >= result.p95_ns
    assert result.ips > 0
    assert is_integer(result.bytes_per_op) and result.bytes_per_op > 0
    assert is_integer(result.reds_per_op) and result.reds_per_op > 0
  end

  test "runner measures aggregate throughput for concurrent scenarios" do
    {:ok, scenario} = Suites.find("concurrency/best_early_hit_500_parallel")
    result = Runner.run(scenario, profile: :quick)

    assert result.mode == "concurrent"
    assert result.samples > 0
    assert result.ips > 0
    assert result.workers >= 1
  end

  test "report saves, loads, compares snapshots, and flags regressions" do
    meta = Report.metadata(:quick)

    base_results = [
      %{
        id: "evaluate/sample",
        suite: "evaluate",
        name: "sample",
        mode: "serial",
        p50_ns: 100_000.0,
        p95_ns: 120_000.0,
        ips: 10_000.0,
        bytes_per_op: 10_000,
        reds_per_op: 500
      }
    ]

    faster_results = [
      %{
        id: "evaluate/sample",
        suite: "evaluate",
        name: "sample",
        mode: "serial",
        p50_ns: 50_000.0,
        p95_ns: 60_000.0,
        ips: 20_000.0,
        bytes_per_op: 5_000,
        reds_per_op: 250
      }
    ]

    slower_results = [
      %{
        id: "evaluate/sample",
        suite: "evaluate",
        name: "sample",
        mode: "serial",
        p50_ns: 130_000.0,
        p95_ns: 150_000.0,
        ips: 7_692.0,
        bytes_per_op: 12_000,
        reds_per_op: 600
      }
    ]

    base_snap = Report.build_snapshot(meta, base_results)
    faster_snap = Report.build_snapshot(meta, faster_results)
    slower_snap = Report.build_snapshot(meta, slower_results)

    tmp =
      Path.join(System.tmp_dir!(), "rule_match_bench_#{System.unique_integer([:positive])}.json")

    try do
      assert ^tmp = Report.save(base_snap, tmp)
      assert {:ok, loaded} = Report.load(tmp)

      output =
        capture_io(fn ->
          assert {:ok, summary} = Report.compare(loaded, faster_snap, fail_on_regression: 10.0)
          assert summary.improved == 1
          assert summary.regressed == 0
          assert_in_delta summary.geomean_speedup, 2.0, 0.01
        end)

      assert output =~ "2.00x"
      assert output =~ "-50.0%"

      reg_output =
        capture_io(fn ->
          assert {:regression, summary} =
                   Report.compare(loaded, slower_snap, fail_on_regression: 10.0)

          assert summary.regressed == 1
          assert length(summary.breaches) == 1
        end)

      assert reg_output =~ "+30.0%"
    after
      File.rm(tmp)
    end
  end
end
