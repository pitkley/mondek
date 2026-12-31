# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.OutputContext do
  @moduledoc """
  Context v1 wire checks. Admission compares evidence with its own generation
  and source time, never the latest assignment or the clock at upload.
  """

  @feature "notification_context_v1"
  def feature, do: @feature

  def declared?(check), do: Enum.any?(check["outputs"], &Map.has_key?(&1, "context"))

  def inventory(checks, mode) do
    declared = Enum.any?(checks, &declared?/1)

    cond do
      Enum.any?(checks, &Map.has_key?(&1, "context")) ->
        {:error, {:invalid, "Declare context on outputs only."}}

      declared and mode not in [:preview, :context_v1] ->
        {:error, {:invalid, "Context requires the context inventory endpoint."}}

      not declared and mode == :context_v1 ->
        {:error, {:invalid, "Supply at least one context declaration."}}

      declared and not Enum.all?(checks, &check?/1) ->
        {:error, {:invalid, "Invalid or oversized output context declaration."}}

      true ->
        :ok
    end
  end

  defp check?(check) do
    schemas =
      for %{"key" => key, "context" => schema} <- check["outputs"], into: %{}, do: {key, schema}

    byte_size(Jason.encode!(schemas)) <= 16_384 and
      Enum.all?(schemas, fn {_, schema} ->
        is_map(schema) and map_size(schema) in 1..8 and
          Enum.all?(schema, fn {key, field} -> code?(key) and field?(field) end)
      end)
  end

  defp field?(%{"values" => values, "max_age_seconds" => age, "transitions" => pairs} = field) do
    map_size(field) == 3 and is_integer(age) and age in 1..86_400 and
      is_list(values) and length(values) in 1..16 and Enum.all?(values, &code?/1) and
      Enum.uniq(values) == values and is_list(pairs) and Enum.uniq(pairs) == pairs and
      Enum.all?(pairs, fn
        [a, b] -> a != b and a in values and b in values
        _ -> false
      end)
  end

  defp field?(_), do: false

  @doc false
  def code?(s),
    do: is_binary(s) and s != "unknown" and Regex.match?(~r/\A[a-z][a-z0-9_]{0,31}\z/, s)

  def report?(report, definition, mode) do
    admitted = definition["context_admitted"] == true

    admitted == (mode == :context_v1) and not Map.has_key?(report, "context") and
      Enum.all?(report["results"], fn
        %{"context" => context} = result ->
          admitted and not Map.has_key?(result, "deferral") and
            valid_values?(context, result, definition, report["evaluated_at"])

        _ ->
          true
      end)
  end

  defp valid_values?(context, result, definition, evaluated) do
    output = Enum.find(definition["outputs"], &(&1["key"] == result["key"]))
    {:ok, source, _} = DateTime.from_iso8601(result["source_at"] || evaluated)

    is_map(context) and map_size(context) in 1..8 and byte_size(Jason.encode!(context)) <= 1024 and
      Enum.all?(context, fn {key, entry} ->
        valid_entry?(entry, get_in(output, ["context", key]), source)
      end)
  end

  defp valid_entry?(
         %{"value" => code, "valid_until" => until} = entry,
         %{"values" => values, "max_age_seconds" => age},
         source
       ) do
    with true <- map_size(entry) == 2 and code in values and is_binary(until),
         true <-
           Regex.match?(
             ~r/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,6})?Z\z/,
             until
           ),
         {:ok, ending, 0} <- DateTime.from_iso8601(until) do
      DateTime.diff(ending, source, :microsecond) in 1..(age * 1_000_000)
    else
      _ -> false
    end
  end

  defp valid_entry?(_, _, _), do: false
end
