defmodule Mix.Tasks.Bench do
  @moduledoc """
  Run the RuleMatch benchmark suite without starting PostgreSQL or Ecto repos.

  Run `mix bench --help` for options.
  """
  @shortdoc "Run RuleMatch performance benchmarks"
  use Mix.Task

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("compile")
    RuleMatch.Bench.CLI.run(args)
  end
end

defmodule Mix.Tasks.Bench.Compare do
  @moduledoc """
  Compare two saved RuleMatch benchmark JSON snapshots.

  Run `mix bench.compare --help` for options.
  """
  @shortdoc "Compare two saved benchmark snapshots"
  use Mix.Task

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("compile")
    RuleMatch.Bench.CLI.compare(args)
  end
end

defmodule Mix.Tasks.Bench.Profile do
  @moduledoc """
  Profile a RuleMatch benchmark scenario for CPU time and memory allocations using `:tprof`.

  Run `mix bench.profile --help` for options.
  """
  @shortdoc "Profile a benchmark scenario with :tprof"
  use Mix.Task

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("compile")
    RuleMatch.Bench.CLI.profile(args)
  end
end
