defmodule RuleMatch.Bench.Runner do
  @moduledoc false

  @profiles %{
    quick: %{
      warmup_ms: 150,
      time_ms: 350,
      min_warmup_iters: 2,
      min_samples: 12,
      max_samples: 800,
      target_batch_ns: 200_000,
      concurrent_ms: 350
    },
    standard: %{
      warmup_ms: 400,
      time_ms: 1_200,
      min_warmup_iters: 3,
      min_samples: 30,
      max_samples: 1_500,
      target_batch_ns: 300_000,
      concurrent_ms: 1_000
    },
    thorough: %{
      warmup_ms: 1_000,
      time_ms: 3_000,
      min_warmup_iters: 5,
      min_samples: 60,
      max_samples: 2_500,
      target_batch_ns: 500_000,
      concurrent_ms: 2_500
    }
  }

  @spec profile_config(atom()) :: map()
  def profile_config(profile) when is_map_key(@profiles, profile),
    do: Map.fetch!(@profiles, profile)

  @spec profiles() :: [atom()]
  def profiles, do: [:quick, :standard, :thorough]

  @doc """
  Run a single benchmark scenario and return a structured measurement map.
  """
  @spec run(map(), keyword()) :: map()
  def run(scenario, opts \\ []) do
    profile = Keyword.get(opts, :profile, :standard)
    cfg = profile_config(profile)
    skip_memory? = Keyword.get(opts, :skip_memory, false)

    state =
      case Map.get(scenario, :setup) do
        nil -> nil
        setup when is_function(setup, 0) -> setup.()
      end

    fun = build_callable(scenario.fun, state)

    # Verify functional correctness before timing so optimizations cannot silently break behavior.
    result = fun.()

    case Map.get(scenario, :verify) do
      nil -> :ok
      verify when is_function(verify, 1) -> verify.(result)
      verify when is_function(verify, 2) -> verify.(result, state)
    end

    case Map.get(scenario, :mode, :serial) do
      :concurrent ->
        run_concurrent(scenario, fun, cfg)

      :serial ->
        run_serial(scenario, fun, cfg, skip_memory?)
    end
  end

  defp build_callable(fun, _state) when is_function(fun, 0), do: fun
  defp build_callable(fun, state) when is_function(fun, 1), do: fn -> fun.(state) end

  defp run_serial(scenario, fun, cfg, skip_memory?) do
    est_ns = warmup(fun, cfg.warmup_ms, cfg.min_warmup_iters)
    batch_size = choose_batch_size(est_ns, cfg.target_batch_ns)

    :erlang.garbage_collect()
    samples_ns = collect_samples(fun, batch_size, cfg.time_ms, cfg.min_samples, cfg.max_samples)
    stats = compute_stats(samples_ns, batch_size)

    {bytes_per_op, reds_per_op, gcs_per_op} =
      if skip_memory? do
        {nil, nil, nil}
      else
        measure_resources(fun, stats.p50_ns)
      end

    %{
      id: scenario.id,
      suite: Atom.to_string(scenario.suite),
      name: scenario.name,
      description: Map.get(scenario, :description, ""),
      mode: "serial",
      tags: Enum.map(Map.get(scenario, :tags, []), &Atom.to_string/1),
      samples: stats.samples,
      batch_size: stats.batch_size,
      min_ns: stats.min_ns,
      p50_ns: stats.p50_ns,
      p95_ns: stats.p95_ns,
      p99_ns: stats.p99_ns,
      max_ns: stats.max_ns,
      mean_ns: stats.mean_ns,
      std_dev_ns: stats.std_dev_ns,
      cv_pct: stats.cv_pct,
      ips: stats.ips,
      bytes_per_op: bytes_per_op,
      reds_per_op: reds_per_op,
      gcs_per_op: gcs_per_op
    }
  end

  defp run_concurrent(scenario, fun, cfg) do
    workers = Map.get(scenario, :workers, System.schedulers_online())
    _ = warmup(fun, div(cfg.warmup_ms, 2), cfg.min_warmup_iters)

    duration_ns = cfg.concurrent_ms * 1_000_000
    :erlang.garbage_collect()

    parent = self()
    t0 = System.monotonic_time(:nanosecond)
    deadline = t0 + duration_ns

    pids =
      for _ <- 1..workers do
        spawn_link(fn ->
          count = run_until(fun, deadline, 0)
          send(parent, {:worker_done, self(), count})
        end)
      end

    total_ops =
      Enum.reduce(pids, 0, fn pid, acc ->
        receive do
          {:worker_done, ^pid, count} -> acc + count
        end
      end)

    elapsed_ns = max(1, System.monotonic_time(:nanosecond) - t0)
    ips = total_ops * 1_000_000_000.0 / elapsed_ns
    avg_ns = elapsed_ns / max(1, total_ops)

    %{
      id: scenario.id,
      suite: Atom.to_string(scenario.suite),
      name: scenario.name,
      description: Map.get(scenario, :description, ""),
      mode: "concurrent",
      workers: workers,
      tags: Enum.map(Map.get(scenario, :tags, []), &Atom.to_string/1),
      samples: total_ops,
      batch_size: 1,
      min_ns: avg_ns,
      p50_ns: avg_ns,
      p95_ns: avg_ns,
      p99_ns: avg_ns,
      max_ns: avg_ns,
      mean_ns: avg_ns,
      std_dev_ns: 0.0,
      cv_pct: 0.0,
      ips: ips,
      bytes_per_op: nil,
      reds_per_op: nil,
      gcs_per_op: nil
    }
  end

  defp run_until(fun, deadline, count) do
    if System.monotonic_time(:nanosecond) >= deadline do
      count
    else
      _ = fun.()
      run_until(fun, deadline, count + 1)
    end
  end

  defp warmup(fun, warmup_ms, min_iters) do
    deadline = System.monotonic_time(:nanosecond) + warmup_ms * 1_000_000
    do_warmup(fun, deadline, min_iters, 0, System.monotonic_time(:nanosecond))
  end

  defp do_warmup(fun, deadline, min_iters, iters, start_ns) do
    now = System.monotonic_time(:nanosecond)

    if iters >= min_iters and now >= deadline do
      max(1, div(now - start_ns, max(1, iters)))
    else
      _ = fun.()
      do_warmup(fun, deadline, min_iters, iters + 1, start_ns)
    end
  end

  defp choose_batch_size(est_ns, target_batch_ns) when est_ns >= target_batch_ns, do: 1

  defp choose_batch_size(est_ns, target_batch_ns) do
    target_batch_ns
    |> div(max(1, est_ns))
    |> max(1)
    |> min(10_000)
  end

  defp collect_samples(fun, batch_size, time_ms, min_samples, max_samples) do
    deadline = System.monotonic_time(:nanosecond) + time_ms * 1_000_000
    do_collect(fun, batch_size, deadline, min_samples, max_samples, 0, [])
  end

  defp do_collect(fun, batch_size, deadline, min_samples, max_samples, count, acc) do
    now = System.monotonic_time(:nanosecond)

    cond do
      count >= max_samples ->
        acc

      count >= min_samples and now >= deadline ->
        acc

      true ->
        t0 = System.monotonic_time(:nanosecond)
        repeat(fun, batch_size)
        t1 = System.monotonic_time(:nanosecond)
        per_call = max(1, t1 - t0) / batch_size

        do_collect(fun, batch_size, deadline, min_samples, max_samples, count + 1, [
          per_call | acc
        ])
    end
  end

  defp repeat(_fun, 0), do: :ok

  defp repeat(fun, n) do
    _ = fun.()
    repeat(fun, n - 1)
  end

  defp compute_stats(samples, batch_size) do
    sorted = Enum.sort(samples)
    n = length(sorted)
    sum = Enum.sum(sorted)
    mean = sum / n

    variance =
      if n > 1 do
        Enum.reduce(sorted, 0.0, fn x, acc ->
          d = x - mean
          acc + d * d
        end) / (n - 1)
      else
        0.0
      end

    std_dev = :math.sqrt(variance)
    cv_pct = if mean > 0, do: std_dev / mean * 100.0, else: 0.0

    %{
      samples: n,
      batch_size: batch_size,
      min_ns: hd(sorted),
      p50_ns: percentile(sorted, n, 0.50),
      p95_ns: percentile(sorted, n, 0.95),
      p99_ns: percentile(sorted, n, 0.99),
      max_ns: List.last(sorted),
      mean_ns: mean,
      std_dev_ns: std_dev,
      cv_pct: cv_pct,
      ips: if(mean > 0, do: 1_000_000_000.0 / mean, else: 0.0)
    }
  end

  defp percentile(sorted, n, p) do
    idx = max(0, min(n - 1, ceil(n * p) - 1))
    Enum.at(sorted, idx)
  end

  # Measure per-call allocated bytes, BEAM reductions, and GC count inside an
  # isolated worker process using Erlang GC trace events + used heap delta.
  defp measure_resources(fun, p50_ns) do
    iters =
      cond do
        p50_ns < 50_000 -> 50
        p50_ns < 500_000 -> 15
        p50_ns < 5_000_000 -> 5
        p50_ns < 50_000_000 -> 2
        true -> 1
      end

    {base_bytes, base_reds, _base_gcs} = measure_in_worker(fn -> :ok end, iters)
    {bytes, reds, gcs} = measure_in_worker(fun, iters)

    bytes_per_op = max(0, round((bytes - base_bytes) / iters))
    reds_per_op = max(0, round((reds - base_reds) / iters))
    gcs_per_op = Float.round(gcs / iters, 3)

    {bytes_per_op, reds_per_op, gcs_per_op}
  end

  defp measure_in_worker(fun, iters) do
    parent = self()
    wordsize = :erlang.system_info(:wordsize)

    tracer =
      spawn_link(fn ->
        gc_tracer_loop(0, 0, 0)
      end)

    {worker, ref} =
      spawn_monitor(fn ->
        # One warm call inside this worker before tracing.
        _ = fun.()
        :erlang.garbage_collect()

        {:garbage_collection_info, gc_before} = Process.info(self(), :garbage_collection_info)
        words_before = used_words(gc_before)
        {:reductions, reds_before} = Process.info(self(), :reductions)

        :erlang.trace(self(), true, [:garbage_collection, {:tracer, tracer}])
        repeat(fun, iters)
        :erlang.trace(self(), false, [:garbage_collection])

        {:reductions, reds_after} = Process.info(self(), :reductions)
        {:garbage_collection_info, gc_after} = Process.info(self(), :garbage_collection_info)
        words_after = used_words(gc_after)

        send(tracer, {:done, self()})

        receive do
          {:gc_stats, reclaimed_words, gc_count} ->
            total_words = reclaimed_words + max(0, words_after - words_before)

            send(
              parent,
              {:resource_stats, total_words * wordsize, reds_after - reds_before, gc_count}
            )
        end
      end)

    receive do
      {:DOWN, ^ref, :process, ^worker, :normal} ->
        receive do
          {:resource_stats, bytes, reds, gcs} -> {bytes, reds, gcs}
        end

      {:DOWN, ^ref, :process, ^worker, reason} ->
        exit({:bench_worker_crashed, reason})
    end
  end

  defp gc_tracer_loop(reclaimed, gc_count, last_before) do
    receive do
      {:trace, _pid, tag, info} when tag in [:gc_minor_start, :gc_major_start] ->
        gc_tracer_loop(reclaimed, gc_count + 1, used_words(info))

      {:trace, _pid, tag, info} when tag in [:gc_minor_end, :gc_major_end] ->
        delta = max(0, last_before - used_words(info))
        gc_tracer_loop(reclaimed + delta, gc_count, 0)

      {:done, reply_to} ->
        send(reply_to, {:gc_stats, reclaimed, gc_count})
    end
  end

  defp used_words(info) do
    Keyword.get(info, :heap_size, 0) +
      Keyword.get(info, :old_heap_size, 0) +
      Keyword.get(info, :mbuf_size, 0) +
      Keyword.get(info, :stack_size, 0)
  end
end
