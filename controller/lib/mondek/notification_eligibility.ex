# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationEligibility do
  @moduledoc """
  Read-only eligibility for an individual result. Dispatch owns the assignment
  and occurrence locks. Inspection can evaluate the same controls without them.
  """
  alias Mondek.{FlapDelivery, Maintenance, Monitoring}

  def individual(%{status: "delivered"}, _, _, _, _), do: :delivered
  def individual(%{status: "suppressed"}, _, _, _, _), do: :suppressed

  def individual(%{status: status}, _, _, _, _) when status in ["superseded", "expired"],
    do: :superseded

  def individual(occurrence, incident, assignment, at, windows) do
    cond do
      assignment.retired_at || obsolete?(occurrence, incident) ->
        :superseded

      occurrence.kind in ["resolved", "flapping_recovery"] ->
        :eligible

      true ->
        windows =
          if windows == :load, do: Maintenance.active_for(incident, assignment, at), else: windows

        incident |> controls(windows, at) |> decision()
    end
  end

  defp obsolete?(occurrence, incident) do
    (occurrence.kind != "resolved" and
       (occurrence.attention_revision < incident.attention_revision or
          (incident.status != "open" and
             occurrence.kind not in ["flapping_started", "flapping_ended"]))) or
      FlapDelivery.obsolete?(occurrence)
  end

  @doc "All active controls for failure delivery, each with its own deadline."
  def controls(incident, windows, at) do
    maintenance_until = windows |> Enum.map(& &1.ends_at) |> Enum.max(DateTime, fn -> nil end)

    ack =
      if incident && Monitoring.acknowledgement_active?(incident, at),
        do: [{"acknowledgement", incident.acknowledged_until}],
        else: []

    if Monitoring.future?(maintenance_until, at),
      do: ack ++ [{"maintenance", maintenance_until}],
      else: ack
  end

  @doc "An accepted severity covers only repeats with no new material impact."
  def repeat?(state, health, impacts) do
    Monitoring.severity(health) <= Monitoring.severity(state["highest"]) and
      Enum.all?(impacts, &(&1["key"] in (state["impacts"] || [])))
  end

  defp decision([]), do: :eligible

  defp decision(controls) do
    {gates, deadlines} = Enum.unzip(controls)
    until = unless nil in deadlines, do: Enum.max(deadlines, DateTime)
    {:gated, gates, until}
  end
end
