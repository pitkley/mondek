# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mix.Tasks.Mondek.Urgency.Preview do
  use Mix.Task
  @shortdoc "Explain a proposed urgency project against example facts without starting services"
  @moduledoc """
  Run `mix mondek.urgency.preview PROJECT.json SCENARIO.json` in the controller directory.
  See docs/NOTIFICATION-URGENCY.md for the input format.
  """
  @max_bytes 262_144

  def run([project, scenario]) do
    Mix.Task.run("compile")

    result =
      Mondek.NotificationUrgencyPreview.preview!(
        read!(project, "project"),
        read!(scenario, "scenario")
      )

    IO.puts(Jason.encode!(result, pretty: true, escape: :unicode_safe))
  rescue
    error in ArgumentError -> Mix.raise(Exception.message(error))
  end

  def run(_), do: Mix.raise("Usage: mix mondek.urgency.preview PROJECT.json SCENARIO.json")

  defp read!(path, label) do
    with {:ok, bytes} when is_binary(bytes) and byte_size(bytes) <= @max_bytes <-
           File.open(path, [:read, :binary], &IO.binread(&1, @max_bytes + 1)),
         {:ok, value} <- Jason.decode(bytes, objects: :ordered_objects) do
      unique!(value)
    else
      _ -> Mix.raise("Cannot read #{label}. Expected a JSON file up to #{@max_bytes} bytes.")
    end
  end

  defp unique!(%Jason.OrderedObject{values: pairs}) do
    result = Map.new(pairs, fn {key, value} -> {key, unique!(value)} end)
    if map_size(result) != length(pairs), do: Mix.raise("Duplicate JSON field")
    result
  end

  defp unique!(list) when is_list(list), do: Enum.map(list, &unique!/1)
  defp unique!(value), do: value
end
