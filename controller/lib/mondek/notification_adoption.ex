# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationAdoption do
  @moduledoc """
  Inventory legacy work without granting disclosure of its payload. An
  operator can explicitly project an unsent individual opening from its
  current incident. Historical receipts remain owned by their old endpoint.
  """
  import Ecto.Query

  alias Mondek.{
    Incident,
    Monitoring,
    NotificationDelivery,
    NotificationEvent,
    NotificationObligation,
    NotificationOwnership,
    NotificationPolicy,
    NotificationScheduler,
    Occurrence,
    Repo
  }

  # Include delivered failures on open owners: a later terminal notice is
  # debt even when there are no outstanding jobs at the time of review.
  defp legacy do
    from o in Occurrence,
      left_join: i in Incident,
      on: o.incident_id == i.id,
      left_join: c in Mondek.ConditionIncident,
      on: o.condition_incident_id == c.id,
      left_join: m in Mondek.MonitoringIncident,
      on: o.monitoring_incident_id == m.id,
      where:
        is_nil(o.projection) and
          (o.status in ~w(pending retrying delivering exhausted) or
             (o.status == "delivered" and
                (i.status == "open" or c.status == "open" or m.status == "open") and
                o.kind not in ~w(resolved flapping_recovery))),
      select: %{
        id: o.id,
        kind: o.kind,
        owner_kind:
          fragment(
            "CASE WHEN ? IS NOT NULL THEN 'monitoring' WHEN ? IS NOT NULL THEN 'condition' ELSE 'individual' END",
            o.monitoring_incident_id,
            o.condition_incident_id
          ),
        blocks_activation:
          fragment(
            "(? IS NOT NULL OR ? IS NOT NULL) AND ?='firing' AND ? IN ('pending','retrying','delivering','exhausted') AND (coalesce(?='open',false) OR coalesce(?='open',false))",
            o.condition_incident_id,
            o.monitoring_incident_id,
            o.kind,
            o.status,
            c.status,
            m.status
          ),
        owner:
          coalesce(o.incident_id, coalesce(o.condition_incident_id, o.monitoring_incident_id)),
        status: o.status,
        open:
          fragment(
            "coalesce(?='open' OR ?='open' OR ?='open',false)",
            i.status,
            c.status,
            m.status
          ),
        destination:
          fragment(
            "coalesce(? #>> '{webhook_delivery,destination_id}',? #>> '{email,destination_id}', 'legacy')",
            o.payload,
            o.payload
          )
      }
  end

  def inventory(page) do
    query = subquery(legacy())

    by_destination =
      Repo.all(
        from o in query,
          group_by: o.destination,
          order_by: o.destination,
          select: %{
            destination: o.destination,
            open: filter(count(o.owner, :distinct), o.open),
            unsettled: filter(count(o.id), o.status != "delivered")
          }
      )

    items =
      Repo.all(
        from o in query,
          order_by: [desc: o.blocks_activation, asc: o.id],
          offset: ^((page - 1) * 50),
          limit: 50
      )

    blocked = blocks_activation?()

    %{
      by_destination: by_destination,
      items: items,
      total: Repo.aggregate(query, :count),
      blocks_activation: blocked,
      guidance:
        if(blocked,
          do:
            "Deliver or resolve pending shared condition and monitoring alerts before activating routing. Acknowledgement or maintenance can hold delivery until the hold ends. Blocking messages are listed first.",
          else: "Review pending individual alerts and recoveries separately after activation."
        )
    }
  end

  # Check again under the writer gate. An installation opening can commit
  # between preview and activation, including while a producer drains.
  def blocks_activation? do
    Repo.exists?(
      from o in Occurrence,
        left_join: c in Mondek.ConditionIncident,
        on: o.condition_incident_id == c.id,
        left_join: m in Mondek.MonitoringIncident,
        on: o.monitoring_incident_id == m.id,
        where:
          is_nil(o.projection) and o.kind == "firing" and
            (not is_nil(o.condition_incident_id) or not is_nil(o.monitoring_incident_id)) and
            o.status in ~w(pending retrying delivering exhausted) and
            (c.status == "open" or m.status == "open")
    )
  end

  def outstanding?, do: Repo.exists?(from(o in subquery(legacy())))

  def issues do
    if NotificationPolicy.live?() do
      for o <- inventory(1).items do
        %{
          id: o.id,
          status: "blocked",
          reason: "legacy_disclosure",
          destination: o.destination,
          recipient: nil,
          deadline: nil,
          fact: nil
        }
      end
    else
      []
    end
  end

  # Use an event distinct from the original legacy transition. This runs
  # under activation, maintenance and case guards. Review rolls the entire
  # transaction back. Only an explicit reservation can persist the event.
  def prepare!(item) do
    unless NotificationPolicy.live?(), do: Repo.rollback(:inactive_route)
    id = item["id"]

    incident =
      Repo.one(
        from o in Occurrence,
          join: i in Incident,
          on: i.id == o.incident_id,
          where: o.id == ^id,
          select: i
      )

    unless incident, do: Repo.rollback(:not_pending)
    assignment = Monitoring.lock_assignment(incident.assignment_id)
    i = Repo.reload!(incident)
    o = Repo.one!(from o in Occurrence, where: o.id == ^id, lock: "FOR UPDATE")
    at = NotificationScheduler.now()

    unless is_nil(o.projection) and o.kind in ["firing", "update"] and o.status == "pending" and
             i.status == "open" and i.attention_revision == o.attention_revision and
             not Incident.provisional_recovery?(i) and not NotificationObligation.attempted?(id) and
             NotificationObligation.current?(o) and
             not Repo.exists?(
               from r in Mondek.CorrelationReservation,
                 where: r.occurrence_id == ^id and r.status == "reserved"
             ) and
             Mondek.NotificationEligibility.individual(o, i, assignment, at, :load) != :superseded,
           do: Repo.rollback(:not_pending)

    key = "adopt:#{i.id}:#{i.attention_revision}"

    case Repo.query!(
           "SELECT id::text FROM notification_events WHERE kind='individual' AND owner_id=$1 AND replay_key=$2",
           [Ecto.UUID.dump!(i.stream_id), key]
         ).rows do
      [[event]] ->
        case Repo.query!(
               "SELECT fact FROM notification_route_misses WHERE event_id=$1 AND recipient='*' AND NOT closed",
               [Ecto.UUID.dump!(event)]
             ).rows do
          [[fact]] -> {event, fact}
          [] -> Repo.rollback(:not_pending)
        end

      [] ->
        create!(i, o, key, at)
    end
  end

  defp create!(i, o, key, at) do
    unless is_binary(o.payload["observation_id"]), do: Repo.rollback(:unknown_provenance)
    fact = "observation:" <> o.payload["observation_id"]
    target = NotificationDelivery.active_target()

    event =
      NotificationEvent.record!(
        "individual",
        i.stream_id,
        key,
        at,
        [{target, :skipped, "routed", fact, nil}],
        %{incident: i, kind: o.kind, event: nil, mode: nil, deferred: nil}
      )

    unless event, do: Repo.rollback(:not_pending)

    Repo.query!(
      "INSERT INTO notification_route_misses(event_id,fact,recipient,reason,immediate) VALUES ($1,$2,'*','legacy_disclosure',false)",
      [Ecto.UUID.dump!(event), fact]
    )

    {event, fact}
  end

  # Both the legacy row and the missed-event confirmation can reach
  # here. Only retire work covered by this exact physical endpoint.
  def settle!(%Occurrence{incident_id: id} = row) when not is_nil(id) do
    rows =
      Repo.all(
        from o in Occurrence,
          where:
            is_nil(o.projection) and o.incident_id == ^id and
              o.attention_revision == ^row.attention_revision and
              o.kind in ["firing", "update"] and o.status == "pending",
          order_by: o.id,
          lock: "FOR UPDATE"
      )

    for o <- rows, NotificationOwnership.key(o) == row.projection["endpoint"] do
      if NotificationObligation.attempted?(o.id) or
           Repo.exists?(
             from r in Mondek.CorrelationReservation,
               where: r.occurrence_id == ^o.id and r.status == "reserved"
           ),
         do: Repo.rollback(:not_pending)

      Monitoring.change(o, %{status: "superseded"})
    end
  end

  def settle!(_), do: :ok
end
