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

  def defer(stream, event) do
    target = Mondek.NotificationDelivery.active_target()

    state =
      Map.merge(stream.flap_delivery, %{
        "deferred" => Atom.to_string(event),
        "deferred_target" => %{"destination" => target.destination, "payload" => target.payload},
        "deferred_episode" => stream.flapping["episode_id"]
      })

    Monitoring.change(stream, %{flap_delivery: state})
  end

  def take_deferred(stream, event) do
    state = stream.flap_delivery

    if state["deferred"] do
      stream =
        Monitoring.change(stream, %{
          flap_delivery: Map.drop(state, ~w(deferred deferred_target deferred_episode))
        })

      case {event, state["deferred_target"],
            state["deferred_episode"] == stream.flapping["episode_id"]} do
        {nil, %{"destination" => address, "payload" => payload}, true} ->
          boundary = if state["deferred"] == "started", do: :started, else: :ended
          {stream, boundary, %{destination: address, payload: payload}}

        {nil, nil, _} ->
          # Legacy deferred ends can still settle known attempts. Only a
          # freshly qualified failure can independently authorize new work.
          if state["deferred"] == "ended" and state["episode_id"] == stream.flapping["episode_id"],
            do: {stream, :ended, :legacy},
            else: {stream, nil, nil}

        _ ->
          # A new boundary supersedes the old one. Never assign an
          # unattributable legacy start to a newly configured receiver.
          {stream, event, nil}
      end
    else
      {stream, event, nil}
    end
  end

  def plan(_, _, nil, nil, _, _, _), do: []

  def plan(stream, incident, kind, event, originals, deferred, legacy?) do
    active = Mondek.NotificationDelivery.active_target()
    targets = if originals == [], do: [active], else: originals
    mode = Mondek.FlappingPolicy.mode()

    cond do
      !stream.flapping["active"] and is_nil(event) ->
        ordinary(incident, kind, targets)

      mode == "observe" and not legacy? ->
        if event == :ended and match?(%Incident{status: "open"}, incident) do
          state = episode_state(stream)
          owed = NotificationOwnership.recoveries(incident.id, :stability)

          outstanding =
            Enum.filter(owed, fn target ->
              entry = recipient(state, NotificationOwnership.key(target))

              entry["suppressed_incident"] == incident.id and
                entry["suppressed_revision"] in [nil, incident.attention_revision]
            end)

          if outstanding == [],
            do: ordinary(incident, kind, targets),
            else: episode(stream, incident, kind, event, mode, outstanding)
        else
          ordinary(incident, kind, targets)
        end

      true ->
        targets =
          case event do
            :ended ->
              attempts =
                NotificationOwnership.episode_attempts(stream.id, stream.flapping["episode_id"])

              failure =
                cond do
                  not match?(%Incident{status: "open"}, incident) -> []
                  deferred == :legacy -> if kind in ["firing", "update"], do: [active], else: []
                  true -> [deferred || active]
                end

              originals ++ attempts ++ failure

            :started when not is_nil(deferred) ->
              [deferred | originals]

            _ ->
              targets
          end

        # Sustain freezes the boundary. A new failure follows the active endpoint.
        # Combine them only when the active endpoint already owns the boundary.
        targets = Enum.uniq_by(targets, &NotificationOwnership.key/1)

        active_key = NotificationOwnership.key(active)

        separate_failure? =
          is_map(deferred) and kind in ["firing", "update"] and
            not Enum.any?(
              targets,
              &(NotificationOwnership.key(&1) == active_key)
            )

        cond do
          separate_failure? and event == :started ->
            episode(stream, incident, kind, event, mode, targets, [active])

          separate_failure? ->
            episode(stream, incident, kind, event, mode, targets) ++
              ordinary(incident, kind, [active])

          true ->
            episode(stream, incident, kind, event, mode, targets)
        end
    end
  end

  defp ordinary(_, kind, _) when kind in [nil, :unattempted], do: []

  defp ordinary(incident, kind, targets),
    do: for(target <- targets, do: {incident, kind, nil, target})

  defp episode_state(stream) do
    id = stream.flapping["episode_id"]

    if stream.flap_delivery["episode_id"] == id,
      do: normalize(stream.flap_delivery),
      else: %{"episode_id" => id}
  end

  defp episode(stream, incident, kind, event, mode, targets, failures \\ []) do
    state = episode_state(stream)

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
      deliveries = Enum.map(targets, &{&1, event}) ++ Enum.map(failures, &{&1, nil})

      {plans, state} =
        Enum.map_reduce(deliveries, state, fn {target, boundary}, state ->
          key = NotificationOwnership.key(target)

          {notice, entry} =
            decide(stream, owner, kind, boundary, mode, recipient(state, key), key)

          plan = if notice, do: {owner, elem(notice, 0), elem(notice, 1), target}
          {plan, put_recipient(state, key, entry)}
        end)

      Monitoring.change(stream, %{flap_delivery: Map.put(state, "incident_id", owner.id)})
      Enum.reject(plans, &is_nil/1)
    else
      []
    end
  end

  defp decide(stream, owner, kind, event, mode, state, key) do
    healthy = owner.status == "closed" or Incident.provisional_recovery?(owner)
    health = if healthy, do: "OK", else: owner.health
    # A recovery or update can supersede an unattempted start in the
    # very same upload. Carry the boundary onto the replacement notification.
    event = if state["pending_start"] && is_nil(event), do: :started, else: event

    state =
      if event == :started do
        Map.merge(state, %{
          "pending_start" => owner.id,
          "pending_revision" => owner.attention_revision
        })
      else
        Map.drop(state, ["pending_start", "pending_revision"])
      end

    state =
      if event == :started and (healthy or kind == "update"),
        do: preceding(state, owner, stream.flapping["history"] || [], key),
        else: state

    suppress =
      mode == "suppress_repeats" and is_nil(event) and
        (healthy or
           Mondek.NotificationEligibility.repeat?(state, owner.health, owner.impacts))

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

    state = if suppress && kind, do: Map.update(state, "suppressed", 1, &(&1 + 1)), else: state

    state =
      if suppress and not healthy,
        do:
          Map.merge(state, %{
            "suppressed_incident" => owner.id,
            "suppressed_revision" => owner.attention_revision
          }),
        else: state

    if kind do
      flap = %{
        "event" => if(event, do: Atom.to_string(event), else: "active"),
        "episode_id" => stream.flapping["episode_id"],
        "since" => stream.flapping["since"],
        "mode" => mode,
        "health" => health,
        "suppressed" => suppress,
        "suppressed_count" => state["suppressed"] || 0,
        "failure_episodes" => stream.flapping["failure_episodes"]
      }

      {{kind, flap}, state}
    else
      {nil, state}
    end
  end

  defp preceding(state, owner, history, key) do
    # Stable failure can leave one incident spanning several episodes.
    # A previous episode's accepted peak cannot cover a fresh escalation.
    last_end = Enum.find(history, &(&1["event"] == "ended"))
    since = if last_end, do: Monitoring.parse!(last_end["at"]), else: owner.opened_at

    payload =
      Repo.one(
        from o in NotificationOwnership.for_recipient(Occurrence, key),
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

    if payload, do: cover(state, payload), else: state
  end

  def coverage(state, key \\ NotificationOwnership.current()),
    do: recipient(normalize(state), key)

  defp recipient(state, key), do: Map.get(state["recipients"] || %{}, key, %{})

  defp put_recipient(state, key, entry),
    do: Map.put(state, "recipients", Map.put(state["recipients"] || %{}, key, entry))

  # Older controllers kept one pending boundary and suppression count.
  # Recover ownership only from a matching frozen occurrence, never from
  # today's endpoint. Keep historical severity/impact receipts untouched.
  defp normalize(%{"suppressed" => _, "incident_id" => id, "episode_id" => episode} = state)
       when is_binary(id) and is_binary(episode) do
    fields = ~w(pending_start pending_revision suppressed suppressed_incident suppressed_revision)

    destinations =
      Repo.all(
        from o in Occurrence,
          where:
            o.incident_id == ^id and
              fragment("? #>> '{flapping,episode_id}' = ?", o.payload, ^episode),
          distinct: true,
          limit: 2,
          select: fragment("mondek_recipient(?,?)", o.destination, o.payload)
      )

    clean = Map.drop(state, fields)

    case destinations do
      [key] ->
        put_recipient(clean, key, Map.merge(recipient(state, key), Map.take(state, fields)))

      _ ->
        clean
    end
  end

  defp normalize(state), do: state

  defp cover(previous, payload) do
    highest = Enum.max_by([previous["highest"], payload["health"]], &Monitoring.severity/1)

    previous = Map.put(previous, "highest", highest)

    if previous["impact_incident"] == payload["incident_id"] and
         (previous["impact_revision"] || 0) > payload["attention_revision"] do
      previous
    else
      Map.merge(previous, %{
        "impact_incident" => payload["incident_id"],
        "impact_revision" => payload["attention_revision"],
        "impacts" => Enum.map(payload["impacts"] || [], & &1["key"])
      })
    end
  end

  def accepted!(%{payload: %{"flapping" => %{"health" => health} = flap} = payload} = occurrence)
      when health in ["OK", "WARN", "CRIT"] do
    stream = Repo.get!(ResultStream, payload["stream_id"])

    if stream.flap_delivery["episode_id"] == flap["episode_id"] do
      state = normalize(stream.flap_delivery)
      key = NotificationOwnership.key(occurrence)
      entry = recipient(state, key)
      entry = if health == "OK", do: entry, else: cover(entry, payload)

      entry =
        if flap["event"] == "started" and entry["pending_start"] == payload["incident_id"] and
             entry["pending_revision"] in [nil, payload["attention_revision"]],
           do: Map.drop(entry, ["pending_start", "pending_revision"]),
           else: entry

      Monitoring.change(stream, %{flap_delivery: put_recipient(state, key, entry)})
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
