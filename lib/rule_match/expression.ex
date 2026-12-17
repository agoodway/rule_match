defmodule RuleMatch.Expression do
  @moduledoc "Optional strict Predicated integration. Programs are compiled from source only."
  @compile {:no_warn_undefined, Predicated}

  def version, do: 1

  def available? do
    Code.ensure_loaded?(Predicated) and function_exported?(Predicated, :compile, 2) and
      function_exported?(Predicated, :evaluate, 3) and Code.ensure_loaded?(Predicated.Program)
  end

  @doc false
  def formulas_available? do
    available?() and
      match?({:ok, _}, compile("1 + 1", 2, %{inputs: %{}, functions: []}, :integer))
  end

  def compile(source, version, contract, expect \\ :boolean) do
    cond do
      not available?() ->
        failure(:predicated_unavailable)

      not is_binary(source) ->
        failure(:invalid_source)

      version not in [1, 2] ->
        failure(:unsupported_version)

      contract.inputs == :any ->
        failure(:schema_required)

      true ->
        Predicated.compile(source,
          fields: typed_fields(contract.inputs),
          expect: expect,
          version: version,
          functions: contract.functions
        )
    end
  end

  @doc false
  def typed_fields(:any), do: :any

  def typed_fields(inputs) when is_map(inputs) do
    Map.filter(inputs, fn {_, type} -> typed?(type) end)
  end

  @doc false
  def compile_prepared(source, version, fields, functions, expect, available?) do
    cond do
      not available? ->
        failure(:predicated_unavailable)

      not is_binary(source) ->
        failure(:invalid_source)

      version not in [1, 2] ->
        failure(:unsupported_version)

      fields == :any ->
        failure(:schema_required)

      true ->
        Predicated.compile(source,
          fields: fields,
          expect: expect,
          version: version,
          functions: functions
        )
    end
  end

  defp typed?(%{type: t}), do: typed?(t)
  defp typed?({:list, t}), do: t in [:integer, :boolean, :date, :datetime, :decimal, :string]
  defp typed?(t), do: t in [:integer, :boolean, :date, :datetime, :decimal, :string]

  defp failure(code), do: {:error, %{code: code, span: {0, 0}}}

  def evaluate(program, candidate, budget, trace?) do
    case Predicated.evaluate(program, candidate, budget: budget, trace: trace?) do
      {:ok, value} -> {:ok, value, []}
      result -> result
    end
  rescue
    _ -> failure(:expression_failed)
  catch
    _, _ -> failure(:expression_failed)
  end

  def score(%{kind: :binary, value: "and", children: children}),
    do: Enum.sum(Enum.map(children, &score/1))

  def score(%{kind: :binary, value: "or", children: children}),
    do: Enum.max([1 | Enum.map(children, &score/1)])

  def score(%{kind: :unary, value: "not", children: [child]}), do: score(child)
  def score(_), do: 1
end
