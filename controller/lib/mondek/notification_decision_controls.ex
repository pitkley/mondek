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
    MonitoringLoss.lock_routed!(id)
    Repo.get(MonitoringIncident, id)
  end

  @doc """
  Under the native lock, reevaluate support independently of legacy attempts.
  Only a frozen transition can detach a native recipient's suppression from
  another recipient. Unknown or unfinished boundaries stay with comparison.
  """
  def qualification(%MonitoringIncident{status: "open"} = incident, evidence, at, restrictions) do
    holds = loss_controls(incident, evidence, at, :qualification)
    apply_controls(holds, evidence, restrictions)
  end

  def qualification(context, evidence, at, restrictions) do
    evaluate(context, normalize_boundary(evidence), at, restrictions)
  end

  defp normalize_boundary(evidence) do
    case evidence do
      %{"boundary" => %{"kind" => kind}, "outcome" => outcome}
      when kind in ~w(firing update flapping_started flapping_ended flapping_recovery) and
             outcome != "deferred" ->
        Map.put(evidence, "outcome", "created")

      _ ->
        evidence
    end
  end

  @doc "An attention revision change or temporary recovery is not a terminal transition."
  def terminal?({%ResultStream{} = stream, %{} = assignment}, evidence) do
    retired = not is_nil(stream.retired_at) or not is_nil(assignment.retired_at)
    retired or match?(%Incident{status: "closed"}, individual_incident(stream, evidence))
  end

  def terminal?(%ConditionIncident{status: status}, _), do: status == "closed"
  def terminal?(%MonitoringIncident{status: status}, _), do: status == "closed"
  def terminal?(_, _), do: false

  @doc "Only previously frozen interruptions can be restored or withdrawn."
  def restored_ids(%MonitoringIncident{status: "closed"}, evidence, _gates),
    do: Enum.map(evidence["facts"], & &1["id"])

  def restored_ids(%MonitoringIncident{}, _, gates),
    do: for(%{fact: id, reason: "restored"} <- gates, do: id)

  def restored_ids(_, _, _), do: []

  defp individual_incident(stream, evidence) do
    if id = evidence["incident_id"] do
      Repo.one(from i in Incident, where: i.id == ^id and i.stream_id == ^stream.id)
    end
  end

  def evaluate(context, evidence, at, restrictions) do
    apply_controls(controls(context, evidence, at), evidence, restrictions)
  end

  defp apply_controls({controls, done}, evidence, restrictions) do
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
    incident = individual_incident(s, e)

    individual_controls(s, a, incident, e, at, fn ->
      {Maintenance.active_for(incident, a, at, s), case_controls(incident, at)}
    end)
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

  defp controls(%MonitoringIncident{status: "open"} = incident, e, at),
    do: loss_controls(incident, e, at, :comparison)

  defp controls(_, _, _), do: {%{}, true}

  defp individual_controls(s, a, incident, e, at, load_windows) do
    id = "output:" <> s.id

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
        {windows, case_holds} = load_windows.()

        {%{
           id =>
             NotificationEligibility.controls(incident, windows, at) ++
               case_holds
         }, false}
    end
  end

  @doc false
  def loaded_individual({s, a}, incident, {_, _} = controls_for_owner, evidence, at, denied) do
    evidence = normalize_boundary(evidence)
    controls = individual_controls(s, a, incident, evidence, at, fn -> controls_for_owner end)
    apply_controls(controls, evidence, denied)
  end

  defp loss_controls(incident, e, at, mode) do
    ids = Enum.map(e["facts"], & &1["id"])
    live = MonitoringLoss.decision_gates(incident, ids, at, mode)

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

  defp case_controls(owner, at) do
    key = if is_struct(owner, Incident), do: :incident_id, else: :condition_incident_id

    id =
      Repo.one(
        from m in CorrelationMembership,
          where: field(m, ^key) == ^owner.id and is_nil(m.ended_at),
          select: m.case_id
      )

    case_holds(id, at)
  end

  @doc false
  def case_holds(id, at) do
    if id && CaseControls.data(id, at).active,
      do: [{"case_acknowledgement", CaseControls.latest(id).until}],
      else: []
  end
end
