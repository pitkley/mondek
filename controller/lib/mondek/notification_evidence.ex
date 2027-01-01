# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationEvidence do
  @moduledoc """
  Capture route inputs at the native transition. A delayed comparison can
  reject stale support but never reconstruct a transition from current state.
  """
  import Ecto.Query
  require Mondek.ContextEvidence
  require Mondek.NotificationUrgency

  alias Mondek.{
    Assignment,
    ConditionFact,
    ConditionIncident,
    Configuration,
    ContextEvidence,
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
      case kind do
        "condition" -> cycles(owner, revision, evidence)
        "individual" -> {pin_individual(evidence, revision), nil}
        _ -> {evidence, nil}
      end

    evidence =
      if kind in ~w(individual condition) do
        pin_provider(evidence, Mondek.NotificationPolicyCache.capture_project!(revision))
      else
        evidence
      end

    Repo.query!(
      """
      INSERT INTO notification_decision_work(event_id,kind,owner_id,policy_revision,evidence,due_at)
      VALUES ($1,$2,$3,$4,$5,clock_timestamp())
      """,
      [event, kind, Ecto.UUID.dump!(owner), revision, evidence]
    )

    Mondek.ContextReassessment.pin!(kind, owner, evidence)

    if members do
      Mondek.NotificationOmission.retire!(owner, evidence.facts, evidence.cycles)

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

    selected =
      if retained == [] do
        []
      else
        ordinary = MapSet.new(visible)
        sources = Map.new(supporters, &{&1.id, &1.selector})

        candidates =
          for {recipient, id} = pair <- retained,
              pair not in ordinary,
              recipient not in Map.get(denied, "*", []),
              recipient not in Map.get(
                denied,
                NotificationRestrictions.scope_key(id, sources[id]),
                []
              ),
              do: pair

        Mondek.NotificationChoiceDelivery.continuing(owner, revision, previous, candidates)
      end

    authorized = Enum.group_by(visible ++ selected, &elem(&1, 0), &elem(&1, 1))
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

    {Map.put(pin_grants(evidence, visible), :cycles, cycles), members}
  end

  # Existing immutable policy revisions freeze mappings. Also freeze the effect
  # of mutable restrictions, so cancelling a denial cannot widen old evidence.
  defp pin_individual(%{facts: [%{supporters: [supporter | _]}]} = evidence, revision) do
    if supporter.context_fingerprint do
      project = Mondek.NotificationPolicyCache.capture_project!(revision)
      recipients = NotificationDecision.recipients(project, supporter.selector)
      denied = NotificationRestrictions.by_scope(MapSet.to_list(recipients))
      scope = NotificationRestrictions.scope_key(supporter.id, supporter.selector)
      excluded = Map.get(denied, "*", []) ++ Map.get(denied, scope, [])
      pin_grants(evidence, for(r <- recipients, r not in excluded, do: {r, supporter.id}))
    else
      evidence
    end
  end

  # Keep selectable grants local to their group. Never add them to ordinary
  # recipient mappings or to the condition's delivery continuity cycles.
  defp pin_provider(evidence, %{choice_groups: groups} = project) do
    denied = NotificationRestrictions.by_scope(Map.keys(project.recipients))
    pins = Enum.flat_map(evidence.facts, & &1.supporters) |> Enum.uniq_by(& &1.id)

    grants =
      for group <- groups, into: %{} do
        mappings = project.mappings ++ group["selectable"]

        visible =
          for pin <- pins, into: %{} do
            scope = NotificationRestrictions.scope_key(pin.id, pin.selector)
            blocked = Map.get(denied, "*", []) ++ Map.get(denied, scope, [])

            recipients =
              for rule <- mappings,
                  rule["recipient"] not in blocked,
                  Mondek.NotificationRoute.matches?(pin.selector, rule["match"]),
                  uniq: true,
                  do: rule["recipient"]

            {pin.id, recipients}
          end

        {group["id"], visible}
      end

    Map.put(evidence, :provider_grants, grants)
  end

  defp pin_provider(evidence, _), do: evidence

  defp pin_grants(evidence, visible) do
    if Enum.any?(evidence.facts, fn f -> Enum.any?(f.supporters, & &1.context_fingerprint) end) do
      grants = Enum.group_by(visible, &elem(&1, 1), &elem(&1, 0))
      Map.put(evidence, :context_grants, Map.new(grants, fn {id, rs} -> {id, Enum.sort(rs)} end))
    else
      evidence
    end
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

    {s, a, declarations, generation, schema} =
      Repo.one!(
        from s in ResultStream,
          join: a in Assignment,
          on: a.id == s.assignment_id,
          left_join: o in Observation,
          on: o.id == ^observation and o.assignment_id == s.assignment_id,
          left_join: c in Configuration,
          on: c.assignment_id == s.assignment_id and c.generation == o.generation,
          where: s.id == ^stream,
          select:
            {s, a, Mondek.NotificationUrgency.declaration_pair(c.definition, s.result_key),
             c.generation, ContextEvidence.context_schema(c.definition, s.result_key)}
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
    supporter = support(s, a, declarations, payload["incident_id"], generation, schema)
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
          select:
            {map(i, [:id, :health, :impacts]),
             map(s, [:id, :result_key, :environment, :target, :condition]),
             map(a, [:runner_id, :source_id, :source_key, :authorized_generation]),
             Mondek.NotificationUrgency.declaration_pair(c.definition, s.result_key),
             c.generation, ContextEvidence.context_schema(c.definition, s.result_key)}
      )

    members =
      for {i, s, a, declarations, generation, schema} <- members do
        {i, Map.put(support(s, a, declarations, i.id, generation, schema), :severity, i.health)}
      end

    active =
      Repo.all(
        from f in ConditionFact,
          where: f.condition_incident_id == ^id and is_nil(f.ended_at),
          order_by: f.id
      )

    facts =
      for fact <- active do
        supporters =
          for {i, supporter} <- members, supports?(i, fact), do: supporter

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

  defp support(s, a, declarations, incident, generation, schema) do
    %{
      id: "output:" <> s.id,
      declarations: Mondek.NotificationUrgency.declarations(declarations),
      context_generation: a.authorized_generation,
      context_fingerprint:
        if(is_map(schema) and generation == a.authorized_generation,
          do: ContextEvidence.fingerprint(schema)
        ),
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
