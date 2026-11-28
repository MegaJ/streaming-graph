defmodule StreamingGraph.Testing.NodeIdGeneratorsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias StreamingGraph.Testing.NodeIdGenerators

  @big_integer_boundary Bitwise.bsl(1, 64)

  property "values generates lists with between 1 and 16 elements" do
    check all(values <- NodeIdGenerators.values()) do
      assert length(values) in 1..16
    end
  end

  property "values generates only supported Cypher values" do
    check all(values <- NodeIdGenerators.values()) do
      assert Enum.all?(values, &supported_value?/1)
    end
  end

  test "values includes integers beyond 64 bits" do
    values = NodeIdGenerators.values() |> Enum.take(200) |> List.flatten()

    assert Enum.any?(values, &big_integer?/1)
  end

  defp supported_value?(nil), do: true
  defp supported_value?(value) when is_boolean(value), do: true
  defp supported_value?(value) when is_integer(value), do: true
  defp supported_value?(value) when is_float(value), do: true
  defp supported_value?(value) when is_binary(value), do: String.valid?(value)

  defp supported_value?(values) when is_list(values) do
    Enum.all?(values, &supported_value?/1)
  end

  defp supported_value?(properties) when is_map(properties) do
    Enum.all?(properties, fn {key, value} ->
      is_binary(key) and String.valid?(key) and supported_value?(value)
    end)
  end

  defp supported_value?(_unsupported), do: false

  defp big_integer?(value) when is_integer(value), do: abs(value) > @big_integer_boundary
  defp big_integer?(_other), do: false
end
