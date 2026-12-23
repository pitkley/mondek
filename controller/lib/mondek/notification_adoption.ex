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

    items = Repo.all(from o in query, order_by: o.id, offset: ^((page - 1) * 50), limit: 50)
    %{by_destination: by_destination, items: items}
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

    unless is_binary(i.latest_failure_observation_id), do: Repo.rollback(:unknown_provenance)
    fact = "observation:" <> i.latest_failure_observation_id
    target = NotificationDelivery.active_target()

    event =
      NotificationEvent.record!(
        "individual",
        i.stream_id,
        "adopt:" <> id,
        at,
        [{target, :skipped, "routed", fact, nil}],
        %{incident: i, kind: o.kind, event: nil, mode: nil, deferred: nil}
      )

    unless event, do: Repo.rollback(:not_pending)

    Repo.query!(
      "INSERT INTO notification_route_misses(event_id,fact,recipient,reason,immediate) VALUES ($1,$2,'*','legacy_disclosure',false)",
      [Ecto.UUID.dump!(event), fact]
    )

    {event, fact, o}
  end

  def settle!(legacy, row) do
    # A grant to another endpoint does not settle this receiver's debt.
    if NotificationOwnership.key(legacy) == row.projection["endpoint"] do
      Monitoring.change(legacy, %{status: "superseded"})
    end
  end
end
