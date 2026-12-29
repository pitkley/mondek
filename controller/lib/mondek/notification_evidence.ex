# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationEvidence do
  @moduledoc """
  Capture route inputs at the native transition. A delayed comparison can
  reject stale support but never reconstruct a transition from current state.
  """
  import Ecto.Query
  require Mondek.NotificationUrgency

  alias Mondek.{
    Assignment,
    ConditionFact,
    ConditionIncident,
    Configuration,
    Incident,
    MonitoringIncident,
    NotificationDecision,
    NotificationPolicy,
    NotificationRestrictions,
    NotificationReviewInventory,
    Observation,
    Repo,
    ResultStream
  }

  def capture!(event, kind, owner, revision, outcomes, transition) do
    ids = outcomes |> Enum.map(&elem(&1, 3)) |> Enum.uniq() |> Enum.sort()

    evidence =
      Map.put(snapshot(kind, owner, ids, outcomes, transition), :event_id, Ecto.UUID.load!(event))

    {evidence, members} =
      if kind == "condition", do: cycles(owner, revision, evidence), else: {evidence, nil}

    Repo.query!(
      """
      INSERT INTO notification_decision_work(event_id,kind,owner_id,policy_revision,evidence,due_at)
      VALUES ($1,$2,$3,$4,$5,clock_timestamp())
      """,
      [event, kind, Ecto.UUID.dump!(owner), revision, evidence]
    )

    if members do
      Repo.query!(
        """
        INSERT INTO notification_condition_heads(owner_id,event_id,cycles,members) VALUES ($1,$2,$3,$4)
        ON CONFLICT(owner_id) DO UPDATE SET event_id=excluded.event_id,cycles=excluded.cycles,members=excluded.members
        """,
        [Ecto.UUID.dump!(owner), event, evidence.cycles, members]
      )
    end

    if NotificationPolicy.live?(revision),
      do: Mondek.NotificationStagingWorker.enqueue!(evidence.event_id)

    Repo.query!("SELECT pg_notify('public.oban_mondek_due','{}')")
  end

  # Advance continuity at capture, even if nobody stages the zero-support
  # event. Holds and revoked grants cannot turn a still failing output into
  # a recovery. Remember membership only for continuity, never for disclosure.
  defp cycles(owner, revision, evidence) do
    {previous, members} =
      case Repo.query!(
             "SELECT cycles,members FROM notification_condition_heads WHERE owner_id=$1",
             [Ecto.UUID.dump!(owner)]
           ).rows do
        [[cycles, members]] -> {cycles, members}
        [] -> {%{}, %{}}
      end

    project = Mondek.NotificationPolicyCache.capture_project!(revision)
    supporters = evidence.facts |> Enum.flat_map(& &1.supporters) |> Enum.uniq_by(& &1.id)
    live = MapSet.new(supporters, & &1.id)
    retained = for {recipient, ids} <- members, id <- ids, id in live, do: {recipient, id}

    denied = NotificationRestrictions.by_scope(Map.keys(project.recipients))

    visible =
      for s <- supporters,
          scope = NotificationRestrictions.scope_key(s.id, s.selector),
          recipient <- NotificationDecision.recipients(project, s.selector),
          recipient not in Map.get(denied, "*", []),
          recipient not in Map.get(denied, scope, []),
          do: {recipient, s.id}

    # A hidden member can retain its own blocked work, but cannot extend
    # coverage to a different output that starts failing after a visible gap.
    prior = members
    authorized = Enum.group_by(visible, &elem(&1, 0), &elem(&1, 1))
    members = Enum.group_by(retained, &elem(&1, 0), &elem(&1, 1)) |> Map.merge(authorized)

    cycles =
      Map.new(members, fn {recipient, _} ->
        continuing =
          not Map.has_key?(authorized, recipient) or
            not MapSet.disjoint?(
              MapSet.new(authorized[recipient]),
              MapSet.new(Map.get(prior, recipient, []))
            )

        {recipient, if(continuing, do: previous[recipient], else: evidence.event_id)}
      end)

    {Map.put(evidence, :cycles, cycles), members}
  end

  defp snapshot("individual", stream, ids, outcomes, transition) do
    # Native suppression and terminal debt can differ per legacy receiver.
    # Do not let file ordering turn an ambiguous boundary into a new page.
    variants =
      Enum.uniq_by(outcomes, fn {_, status, reason, _, message} ->
        {status, reason, message && message.incident_id}
      end)

    {_, outcome, reason, _, message} =
      Enum.min_by(variants, fn {_, status, reason, _, message} ->
        {status, reason, message && message.incident_id}
      end)

    mixed = length(variants) > 1
    # Adoption may reference an older observation. Raw freshness may also
    # differ from the authorized sustain contract that qualified this alert.
    # Every individual outcome includes its observation, even a deferred flap.
    source = Enum.find(ids, &String.starts_with?(&1, "observation:"))
    "observation:" <> observation = source

    {s, a, declarations} =
      Repo.one!(
        from s in ResultStream,
          join: a in Assignment,
          on: a.id == s.assignment_id,
          left_join: o in Observation,
          on: o.id == ^observation and o.assignment_id == s.assignment_id,
          left_join: c in Configuration,
          on: c.assignment_id == s.assignment_id and c.generation == o.generation,
          where: s.id == ^stream,
          select: {s, a, Mondek.NotificationUrgency.declarations(c.definition, s.result_key)}
      )

    # The reducer's transition is independent of every legacy recipient's
    # suppression and attempted scope. A named recipient needs its own
    # decision, including when all legacy receivers skipped this recovery.
    episode = if s.flapping["active"] || transition.event, do: s.flapping["episode_id"]

    flap_event =
      cond do
        transition.event -> Atom.to_string(transition.event)
        episode -> "active"
        true -> nil
      end

    boundary = %{
      kind: transition.kind,
      episode_id: episode,
      flap_event: flap_event,
      flap_mode: if(episode, do: transition.mode),
      deferred_event_id: transition.deferred
    }

    payload =
      cond do
        transition.incident ->
          incident = transition.incident
          healthy = incident.status == "closed" or Incident.provisional_recovery?(incident)

          %{
            "health" => if(healthy, do: "OK", else: incident.health),
            "impacts" => if(healthy, do: [], else: incident.impacts),
            "incident_id" => incident.id,
            "attention_revision" => incident.attention_revision
          }

        is_map(message) ->
          message.payload

        true ->
          s.current
      end

    severity = payload["health"]
    impacts = Enum.map(payload["impacts"] || [], & &1["key"])
    supporter = support(s, a, declarations, payload["incident_id"])
    # These are variants of the same observation, not independent messages.
    supporters = for impact <- [nil | impacts], do: Map.put(supporter, :impact_key, impact)

    %{
      purpose:
        if(mixed,
          do: "mixed_boundary",
          else: if(outcome == :skipped, do: transition.kind, else: reason)
        ),
      boundary: boundary,
      assignment_id: a.id,
      incident_id: payload["incident_id"],
      revision: payload["attention_revision"],
      outcome: if(mixed, do: :native_only, else: outcome),
      facts: [%{id: source, severity: severity, supporters: supporters}]
    }
  end

  defp snapshot("condition", id, _, _, _) do
    group = Repo.get!(ConditionIncident, id)

    members =
      Repo.all(
        from i in Incident,
          join: s in ResultStream,
          on: i.stream_id == s.id,
          join: a in Assignment,
          on: a.id == i.assignment_id,
          # Retention pins the effective observation even for pre-upgrade
          # sustain state. A newer raw measurement may still be qualifying.
          left_join: o in Observation,
          on:
            o.assignment_id == s.assignment_id and
              o.id == fragment("(?->>'effective_observation_id')::uuid", s.sustain),
          left_join: c in Configuration,
          on:
            c.assignment_id == s.assignment_id and
              c.generation ==
                fragment(
                  "CASE WHEN ?->>'effective_observation_id' IS NULL THEN (?->>'confirmed_generation')::integer ELSE ? END",
                  s.sustain,
                  s.current,
                  o.generation
                ),
          where: i.condition_incident_id == ^id and i.status == "open",
          order_by: i.id,
          select: {i, s, a, Mondek.NotificationUrgency.declarations(c.definition, s.result_key)}
      )

    active =
      Repo.all(
        from f in ConditionFact,
          where: f.condition_incident_id == ^id and is_nil(f.ended_at),
          order_by: f.id
      )

    facts =
      for fact <- active do
        supporters =
          for {i, s, a, declarations} <- members, supports?(i, fact) do
            Map.put(support(s, a, declarations, i.id), :severity, i.health)
          end

        %{
          id: fact.id,
          supporters: supporters,
          severity: if(fact.kind == "severity", do: fact.key),
          impact_key: if(fact.kind == "impact", do: fact.key)
        }
      end

    %{
      purpose: if(group.status == "open", do: "support", else: "closure"),
      boundary: %{kind: if(group.status == "open", do: "support", else: "closure")},
      fingerprint: group.support_fingerprint,
      revision: group.attention_revision,
      facts: facts
    }
  end

  defp snapshot("monitoring", id, ids, _, _) do
    incident = Repo.get!(MonitoringIncident, id)

    selector =
      case incident.scope_kind do
        "runner" -> %{kind: "runner", runner_id: incident.runner_id}
        "coverage" -> %{kind: "coverage", coverage_source_id: incident.source_id}
      end

    supporter = %{id: incident.scope_key, selector: selector}

    %{
      purpose: if(incident.status == "open", do: "interruption", else: "closure"),
      boundary: %{kind: if(incident.status == "open", do: "interruption", else: "closure")},
      facts: for(gap <- ids, do: %{id: gap, supporters: [supporter]})
    }
  end

  defp support(s, a, declarations, incident) do
    %{
      id: "output:" <> s.id,
      declarations: declarations,
      incident_id: incident,
      selector:
        NotificationReviewInventory.health_selector(
          a.runner_id,
          a.source_id,
          a.source_key,
          s.result_key,
          s.environment,
          s.target,
          s.condition
        )
    }
  end

  defp supports?(i, %{kind: "severity", key: key}), do: i.health == key
  defp supports?(i, %{kind: "impact", key: key}), do: Enum.any?(i.impacts, &(&1["key"] == key))
end
