# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.FlapDelivery do
  @moduledoc """
  Plans individual notifications under the assignment lock. An episode can outlive
  a previously closed incident. Only receiver acceptance advances its severity ceiling.
  """
  import Ecto.Query

  alias Mondek.{
    Incident,
    Monitoring,
    NotificationDelivery,
    NotificationEvent,
    NotificationOwnership,
    Occurrence,
    Repo,
    ResultStream
  }

  def suppression(%{"suppressed" => true, "episode_id" => id}, kind) do
    %{
      "policy" => "flapping",
      "reason" =>
        if(kind in ["resolved", "flapping_recovery"], do: "recovery", else: "repeat_failure"),
      "episode_id" => id
    }
  end

  def suppression(_, _), do: nil

  def defer(stream, event, mode) do
    observation = stream.current["observation_id"]
    episode = stream.flapping["episode_id"]
    # A previous recipient may still be owed stability after a route edit.
    # Record that intent at the boundary, before sustain can outlive a restart.
    attempts =
      if event == :ended, do: NotificationOwnership.episode_attempts(stream.id, episode), else: []

    targets =
      Enum.uniq_by(
        attempts ++ NotificationDelivery.active_targets(),
        &NotificationOwnership.key/1
      )

    outcomes =
      for target <- targets,
          native <- ["observation:" <> observation, "episode:" <> episode],
          do: {target, :deferred, "sustain", native, nil}

    id =
      NotificationEvent.record!(
        "individual",
        stream.id,
        observation,
        Monitoring.parse!(stream.current["received_at"]),
        outcomes,
        %{kind: "flapping_#{event}", event: event, mode: mode, deferred: nil, incident: nil}
      )

    frozen =
      Map.new(targets, fn target ->
        {NotificationOwnership.key(target),
         %{"destination" => target.destination, "payload" => address(target.payload)}}
      end)

    state =
      stream.flap_delivery
      |> Map.delete("deferred_target")
      |> Map.merge(%{
        "deferred" => Atom.to_string(event),
        "deferred_targets" => frozen,
        "deferred_event_id" => id,
        "deferred_episode" => episode
      })

    Monitoring.change(stream, %{flap_delivery: state})
  end

  # Never copy a prior rendered message into the stream projection.
  defp address(%{"email" => email}),
    do: %{"email" => Map.take(email, ~w(from public_url destination_id))}

  defp address(%{"webhook_delivery" => hook}),
    do: %{
      "webhook_delivery" =>
        Map.take(hook, ~w(template public_url destination_id destination_hash))
    }

  defp address(_), do: %{}

  def take_deferred(stream, event) do
    state = stream.flap_delivery

    if state["deferred"] do
      stream =
        Monitoring.change(stream, %{
          flap_delivery:
            Map.drop(
              state,
              ~w(deferred deferred_target deferred_targets deferred_event_id deferred_episode)
            )
        })

      # Older state has either a single frozen address or no attributable
      # recipient. Never copy a historical start onto today's selection.
      frozen =
        if state["deferred_targets"],
          do: Map.values(state["deferred_targets"]),
          else: List.wrap(state["deferred_target"])

      cond do
        not is_nil(event) ->
          {stream, event, nil}

        frozen != [] and state["deferred_episode"] == stream.flapping["episode_id"] ->
          boundary = if state["deferred"] == "started", do: :started, else: :ended

          targets =
            for %{"destination" => address, "payload" => payload} <- frozen,
                do: %{destination: address, payload: payload}

          {stream, boundary, %{targets: targets, event_id: state["deferred_event_id"]}}

        frozen == [] and state["deferred"] == "ended" and
            state["episode_id"] == stream.flapping["episode_id"] ->
          {stream, :ended, :legacy}

        true ->
          {stream, nil, nil}
      end
    else
      {stream, event, nil}
    end
  end

  def plan(_, _, nil, nil, _, _, _, _), do: []

  def plan(stream, incident, kind, event, originals, deferred, legacy?, mode) do
    active = NotificationDelivery.active_targets()
    targets = if originals == [], do: active, else: originals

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

          episode_plans =
            if outstanding == [],
              do: [],
              else: episode(stream, incident, kind, event, mode, outstanding)

          episode_plans ++ ordinary(incident, kind, excluding(targets, outstanding))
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
                  deferred == :legacy -> if kind in ["firing", "update"], do: active, else: []
                  deferred -> deferred.targets
                  true -> active
                end

              originals ++ attempts ++ failure

            :started when is_map(deferred) ->
              originals ++ deferred.targets

            _ ->
              targets
          end
          |> Enum.uniq_by(&NotificationOwnership.key/1)

        # A deferred boundary keeps all original recipients. A failure
        # qualifying now also belongs to each newly selected endpoint.
        additional =
          if is_map(deferred) and kind in ["firing", "update"],
            do: excluding(active, targets),
            else: []

        targets =
          if is_map(deferred) and kind in ["firing", "update"] do
            selected = MapSet.new(active, &NotificationOwnership.key/1)

            Enum.map(targets, fn target ->
              if MapSet.member?(selected, NotificationOwnership.key(target)),
                do: target,
                else: Map.put(target, :notice_kind, :boundary_only)
            end)
          else
            targets
          end

        if event == :started do
          episode(stream, incident, kind, event, mode, targets, additional)
        else
          episode(stream, incident, kind, event, mode, targets) ++
            ordinary(incident, kind, additional)
        end
    end
  end

  defp excluding(targets, covered) do
    keys = MapSet.new(covered, &NotificationOwnership.key/1)
    Enum.reject(targets, &MapSet.member?(keys, NotificationOwnership.key(&1)))
  end

  defp ordinary(incident, kind, targets),
    do:
      for(
        target <- targets,
        notice = Map.get(target, :notice_kind, kind),
        notice != :unattempted,
        do: {incident, notice, nil, target}
      )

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
            decide(
              stream,
              owner,
              Map.get(target, :notice_kind, kind),
              boundary,
              mode,
              recipient(state, key),
              key
            )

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
        {k, boundary} when k in [nil, :unattempted, :boundary_only] and not is_nil(boundary) ->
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
            is_nil(o.projection) and o.incident_id == ^id and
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
