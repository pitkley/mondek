# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.FlapDelivery do
  @moduledoc """
  Plans individual notifications under the assignment lock. An episode can outlive
  a previously closed incident. Only receiver acceptance advances its severity ceiling.
  """
  import Ecto.Query
  alias Mondek.{Incident, Monitoring, NotificationOwnership, Occurrence, Repo, ResultStream}

  def suppression(%{"suppressed" => true, "episode_id" => id}, kind) do
    %{
      "policy" => "flapping",
      "reason" =>
        if(kind in ["resolved", "flapping_recovery"], do: "recovery", else: "repeat_failure"),
      "episode_id" => id
    }
  end

  def suppression(_, _), do: nil

  def plan(_, _, nil, nil, _), do: nil

  def plan(stream, incident, kind, event, legacy_recovery?) do
    if stream.flapping["active"] || event do
      case Mondek.FlappingPolicy.mode() do
        "observe" when legacy_recovery? ->
          episode(stream, incident, kind, event, "observe")

        "observe" when event == :ended and not is_nil(incident) and incident.status == "open" ->
          # Changing modes must not strand an already suppressed outage.
          if stream.flap_delivery["suppressed_incident"] == incident.id and
               stream.flap_delivery["suppressed_revision"] in [nil, incident.attention_revision],
             do: episode(stream, incident, kind, event, "observe"),
             else: ordinary(incident, kind)

        "observe" ->
          ordinary(incident, kind)

        mode ->
          episode(stream, incident, kind, event, mode)
      end
    else
      ordinary(incident, kind)
    end
  end

  defp ordinary(_, kind) when kind in [nil, :unattempted], do: nil
  defp ordinary(incident, kind), do: {incident, kind, nil}

  defp episode(stream, incident, kind, event, mode) do
    state = stream.flap_delivery
    id = stream.flapping["episode_id"]

    state =
      if state["episode_id"] == id, do: state, else: %{"episode_id" => id, "suppressed" => 0}

    # A stable OK sample can arrive long after the last incident closed.
    owner =
      incident || (state["incident_id"] && Repo.get(Incident, state["incident_id"])) ||
        if event == :started and stream.current["health"] == "OK" and
             not is_nil(stream.flapping["last_transition_observation_id"]) do
          Repo.one(
            from i in Incident,
              where:
                i.stream_id == ^stream.id and
                  i.closing_observation_id == ^stream.flapping["last_transition_observation_id"] and
                  i.closure_reason == "measured_recovery",
              limit: 1
          )
        end

    if owner do
      decide(stream, owner, kind, event, mode, state)
    end
  end

  defp decide(stream, owner, kind, event, mode, state) do
    healthy = owner.status == "closed" or Incident.provisional_recovery?(owner)
    health = if healthy, do: "OK", else: owner.health
    # A recovery or update can supersede an unattempted start in the
    # very same upload. Carry the boundary onto the replacement notification.
    event = if state["pending_start"] && is_nil(event), do: :started, else: event
    pending = if event == :started, do: owner.id

    state =
      Map.merge(state, %{
        "incident_id" => owner.id,
        "pending_start" => pending,
        "pending_revision" => if(pending, do: owner.attention_revision)
      })

    state =
      if event == :started and (healthy or kind == "update"),
        do: preceding(state, owner, stream.flapping["history"] || []),
        else: state

    suppress =
      mode == "suppress_repeats" and is_nil(event) and
        (healthy or
           Mondek.NotificationEligibility.repeat?(coverage(state), owner.health, owner.impacts))

    # A suppressed firing had no attempt. Record its matching suppression too,
    # but never invent a normal recovery for an unattempted alert.
    kind =
      case {kind, event} do
        {k, boundary} when k in [nil, :unattempted] and not is_nil(boundary) ->
          "flapping_#{boundary}"

        {:unattempted, _} ->
          if suppress, do: "flapping_recovery"

        _ ->
          kind
      end

    state = if suppress && kind, do: Map.update!(state, "suppressed", &(&1 + 1)), else: state

    state =
      if suppress and not healthy,
        do:
          Map.merge(state, %{
            "suppressed_incident" => owner.id,
            "suppressed_revision" => owner.attention_revision
          }),
        else: state

    Monitoring.change(stream, %{flap_delivery: state})

    if kind do
      flap = %{
        "event" => if(event, do: Atom.to_string(event), else: "active"),
        "episode_id" => state["episode_id"],
        "since" => stream.flapping["since"],
        "mode" => mode,
        "health" => health,
        "suppressed" => suppress,
        "suppressed_count" => state["suppressed"],
        "failure_episodes" => stream.flapping["failure_episodes"]
      }

      {owner, kind, flap}
    end
  end

  defp preceding(state, owner, history) do
    # Stable failure can leave one incident spanning several episodes.
    # A previous episode's accepted peak cannot cover a fresh escalation.
    last_end = Enum.find(history, &(&1["event"] == "ended"))
    since = if last_end, do: Monitoring.parse!(last_end["at"]), else: owner.opened_at

    payload =
      Repo.one(
        from o in NotificationOwnership.for_recipient(Occurrence, NotificationOwnership.current()),
          where:
            o.incident_id == ^owner.id and o.inserted_at >= ^since and
              o.kind in ["firing", "update", "flapping_ended"] and
              fragment("?->'flapping'->>'health' IS DISTINCT FROM 'OK'", o.payload) and
              o.status == "delivered",
          order_by: [
            desc: fragment("?->>'health' = 'CRIT'", o.payload),
            desc: o.attention_revision
          ],
          limit: 1,
          select: o.payload
      )

    if payload, do: cover(state, payload, NotificationOwnership.current()), else: state
  end

  def coverage(state) do
    Map.get(state["recipients"] || %{}, NotificationOwnership.current(), %{})
  end

  defp cover(state, payload, key) do
    recipients = state["recipients"] || %{}
    previous = Map.get(recipients, key, %{})
    highest = Enum.max_by([previous["highest"], payload["health"]], &Monitoring.severity/1)

    receipt = %{
      "highest" => highest,
      "impacts" => Enum.map(payload["impacts"] || [], & &1["key"])
    }

    Map.put(state, "recipients", Map.put(recipients, key, receipt))
  end

  def accepted!(%{payload: %{"flapping" => %{"health" => health} = flap} = payload} = occurrence)
      when health in ["OK", "WARN", "CRIT"] do
    stream = Repo.get!(ResultStream, payload["stream_id"])

    if stream.flap_delivery["episode_id"] == flap["episode_id"] do
      state =
        if health == "OK",
          do: stream.flap_delivery,
          else: cover(stream.flap_delivery, payload, NotificationOwnership.key(occurrence))

      state =
        if state["pending_start"] == payload["incident_id"] and
             state["pending_revision"] in [nil, payload["attention_revision"]],
           do: Map.drop(state, ["pending_start", "pending_revision"]),
           else: state

      Monitoring.change(stream, %{flap_delivery: state})
    end
  end

  def accepted!(_), do: :ok

  # A delayed boundary must not announce health that a newer episode or a
  # reopened failure already contradicted while this work was held.
  def obsolete?(%{payload: %{"flapping" => %{"event" => event} = flap} = payload})
      when event in ["started", "ended"] do
    stream = Repo.get!(ResultStream, payload["stream_id"])

    not is_nil(stream.retired_at) or stream.flapping["episode_id"] != flap["episode_id"] or
      stream.flapping["active"] != (event == "started") or
      (event == "started" and stream.flap_delivery["incident_id"] != payload["incident_id"]) or
      (flap["health"] == "OK" and
         Repo.exists?(
           from i in Incident,
             where:
               i.stream_id == ^stream.id and i.status == "open" and
                 i.id != ^payload["incident_id"]
         ))
  end

  def obsolete?(_), do: false
end
