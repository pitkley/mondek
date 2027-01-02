# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationProviderFacts do
  @moduledoc "Fixed notification vocabulary. Source codes are lookup keys only."
  alias Mondek.ContextEvaluation

  @codes %{
    "restore_point" => ~w(verified unavailable),
    "replacement" => ~w(progressing stalled failed complete),
    "redundancy" => ~w(available degraded unavailable),
    "maintenance" => ~w(expected_reboot none),
    "stability" => ~w(flapping stable),
    "capacity" => ~w(ample limited low exhausted)
  }

  @doc "Local preview for an admitted schema. Only declared pairs count as material transitions."
  def preview(schema, key, code, values) do
    field = Map.fetch!(schema, key)
    fingerprint = Mondek.ContextEvidence.fingerprint(schema)
    mappings = %{fingerprint => %{key: key, values: values}}
    validate!(%{code => %{required: false, mappings: mappings}})

    unless Enum.all?(Map.keys(values), &(&1 in field["values"])),
      do: raise(ArgumentError, "Unknown source code")

    transitions =
      for [a, b] <- field["transitions"] do
        %{source: [a, b], mapped: [values[a], values[b]]}
      end

    %{mappings: mappings, transitions: transitions}
  end

  def validate!(fields) when is_map(fields) do
    Enum.each(fields, fn {code, field} ->
      %{required: required, mappings: mappings} = field
      valid = Map.fetch!(@codes, code)

      unless is_boolean(required) and is_map(mappings) and map_size(mappings) > 0 and
               Enum.all?(mappings, fn {fingerprint, %{key: key, values: values}} ->
                 is_binary(fingerprint) and is_binary(key) and is_map(values) and
                   map_size(values) > 0 and
                   Enum.all?(values, fn {source, value} ->
                     is_binary(source) and value in valid
                   end)
               end),
             do: raise(ArgumentError, "Invalid notification fact mapping")
    end)
  end

  def project!(menu, fields, allowed, evidence, deadline, uniform_health \\ false) do
    {{_, kind, _, _}, _, _} = menu.key

    support =
      for {_, fact, pins} <- menu.support,
          pin <- ContextEvaluation.remaining(pins, evidence.contributions) do
        incident = evidence.contributions[pin["incident_id"]]

        severity = pin["severity"] || fact["severity"]
        # The menu pins urgency too. Updating only its health would mix revisions.
        if pin["eligible"] == true and not match?(%{status: "open", health: ^severity}, incident),
          do: raise(ArgumentError, "Stale notification menu")

        current =
          match?(%{status: "open", retired: false}, incident) and
            (kind == :individual or ContextEvaluation.supports?(fact, incident))

        {pin, severity, current}
      end

    levels = for {pin, severity, true} <- support, pin["eligible"] == true, do: severity

    if levels == [], do: raise(ArgumentError, "No eligible supporter")

    facts =
      if :health in allowed do
        if uniform_health and length(Enum.uniq(levels)) != 1,
          do: raise(ArgumentError, "Mixed health")

        level =
          cond do
            "CRIT" in levels -> "CRIT"
            "WARN" in levels -> "WARN"
            true -> raise ArgumentError, "No health evidence"
          end

        %{"health" => level}
      else
        %{}
      end

    facts =
      if :requested_urgency in allowed do
        [urgency] = menu.fallback |> Enum.map(& &1.requested_urgency) |> Enum.uniq()
        unless urgency in ~w(immediate routine), do: raise(ArgumentError, "Unknown urgency")
        Map.put(facts, "requested_urgency", urgency)
      else
        facts
      end

    Enum.reduce(fields, facts, fn {code, field}, acc ->
      value =
        if {:context, code} in allowed, do: unanimous(support, field, evidence, deadline)

      cond do
        value -> Map.put(acc, code, value)
        field.required -> raise ArgumentError, "Missing required evidence"
        true -> acc
      end
    end)
  end

  # Compare mapped codes across every pinned contributor, including held
  # ones. The reply must still be timely for the shortest evidence lifetime.
  defp unanimous(support, field, evidence, deadline) do
    values =
      for {pin, _, current} <- support, uniq: true do
        with true <- current,
             %{key: key, values: codes} <- field.mappings[pin["context_fingerprint"]],
             %{status: :ready, values: %{^key => %{value: raw}}} <-
               ContextEvaluation.evaluate(
                 [pin],
                 evidence.contributions,
                 evidence.rows,
                 [key],
                 [],
                 DateTime.add(deadline, -1, :microsecond)
               ) do
          codes[raw]
        else
          _ -> nil
        end
      end

    case values do
      [one] -> one
      _ -> nil
    end
  end
end
