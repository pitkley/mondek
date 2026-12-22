# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationDecisionControls do
  @moduledoc "Native owner locks and live control checks for comparison. No delivery side effects."
  import Ecto.Query

  alias Mondek.{
    CaseControls,
    Conditions,
    ConditionIncident,
    CorrelationMembership,
    Incident,
    Maintenance,
    Monitoring,
    MonitoringIncident,
    MonitoringLoss,
    NotificationDelivery,
    NotificationEligibility,
    Repo,
    ResultStream
  }

  def lock("individual", stream, evidence) do
    assignment = Monitoring.lock_assignment(evidence["assignment_id"])
    {Repo.get(ResultStream, stream), assignment}
  end

  def lock("condition", id, _) do
    if Repo.get(ConditionIncident, id), do: Conditions.lock!(id)
  end

  def lock("monitoring", id, _) do
    MonitoringLoss.lock!()
    Repo.get(MonitoringIncident, id)
  end

  def evaluate(context, evidence, at, restrictions) do
    {controls, done} = controls(context, evidence, at)
    pause = if NotificationDelivery.enabled?(), do: [], else: [{"delivery_paused", nil}]

    {facts, gates} =
      Enum.map_reduce(evidence["facts"], [], fn fact, gates ->
        {supporters, gates} =
          Enum.map_reduce(fact["supporters"], gates, fn supporter, gates ->
            id = supporter["id"]
            key = Mondek.NotificationRestrictions.scope_key(id, supporter["selector"])
            denied = Map.get(restrictions, "*", []) ++ Map.get(restrictions, key, [])
            holds = pause ++ Map.get(controls, fact["id"], Map.get(controls, id, []))

            detail =
              for {reason, until} <- holds,
                  do: %{fact: fact["id"], supporter: id, reason: reason, until: until}

            {Map.merge(supporter, %{"eligible" => holds == [] and not done, "denied" => denied}),
             detail ++ gates}
          end)

        {%{fact | "supporters" => supporters}, gates}
      end)

    gates =
      cond do
        done -> [%{reason: "native_only_or_ended", until: nil} | gates]
        true -> gates
      end

    {facts, Enum.uniq(gates), done}
  end

  defp controls({%ResultStream{} = s, %{} = a}, e, at) do
    id = "output:" <> s.id
    incident = e["incident_id"] && Repo.get(Incident, e["incident_id"])

    cond do
      s.retired_at || a.retired_at ->
        {%{}, true}

      e["outcome"] == "native_only" ->
        {%{id => [{"mixed_boundary", nil}]}, true}

      e["outcome"] == "suppressed" ->
        {%{id => [{"suppressed", nil}]}, true}

      e["outcome"] == "deferred" ->
        {%{id => [{"sustain", nil}]}, s.flap_delivery["deferred_event_id"] != e["event_id"]}

      !incident || incident.status != "open" || incident.attention_revision != e["revision"] ->
        {%{}, true}

      true ->
        windows = Maintenance.active_for(incident, a, at)

        {%{
           id =>
             NotificationEligibility.controls(incident, windows, at) ++
               case_controls(incident, at)
         }, false}
    end
  end

  defp controls(%ConditionIncident{status: "open"} = group, e, at) do
    if group.support_fingerprint == e["fingerprint"] and group.attention_revision == e["revision"] do
      context = Conditions.delivery_context(group.id, at)
      common = NotificationEligibility.controls(group, [], at) ++ case_controls(group, at)

      holds =
        for {i, _} <- context.members, into: %{} do
          {"output:" <> i.stream_id,
           common ++
             NotificationEligibility.controls(i, Map.get(context.maintenance, i.id, []), at)}
        end

      {holds, false}
    else
      {%{}, true}
    end
  end

  defp controls(%MonitoringIncident{status: "open"} = incident, e, at) do
    ids = Enum.map(e["facts"], & &1["id"])
    live = MonitoringLoss.decision_gates(incident, ids, at)

    holds =
      for id <- ids, into: %{} do
        gates =
          case live[id] do
            nil -> [{"restored", nil}]
            :eligible -> []
            {:gated, reasons, until} -> Enum.map(reasons, &{&1, until})
          end

        {id, gates}
      end

    {holds, map_size(live) == 0}
  end

  defp controls(_, _, _), do: {%{}, true}

  defp case_controls(owner, at) do
    key = if is_struct(owner, Incident), do: :incident_id, else: :condition_incident_id

    id =
      Repo.one(
        from m in CorrelationMembership,
          where: field(m, ^key) == ^owner.id and is_nil(m.ended_at),
          select: m.case_id
      )

    if id && CaseControls.data(id, at).active,
      do: [{"case_acknowledgement", CaseControls.latest(id).until}],
      else: []
  end
end
