# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Conditions do
  @moduledoc "Explicit shared condition episodes, independent contributions and durable notification facts."
  import Ecto.Query

  alias Mondek.{
    Repo,
    Monitoring,
    Maintenance,
    Assignment,
    Incident,
    Observation,
    Occurrence,
    Control,
    ConditionIncident,
    ConditionFact,
    NotificationDelivery,
    NotificationEvent,
    NotificationOwnership,
    NotificationObligation,
    OccurrenceEvidence
  }

  @terminal ~w(delivered superseded expired)

  @doc "The generation-specific exact identity. A missing environment is an identity, not a wildcard."
  def identity(definition, result_key) do
    output = Enum.find(Map.get(definition, "outputs", []), &(&1["key"] == result_key))

    if output && output["condition"],
      do: Map.put(output["condition"], "environment", definition["environment"]),
      else: nil
  end

  @doc "Stable bounded lock stripes: unrelated identities may serialize, but exact condition identity never changes."
  def lock_stripes(identities) do
    identities
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&identity_key/1)
    |> Enum.map(fn key -> :crypto.hash(:sha256, key) |> :binary.at(31) end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc "Lock all affected stripes in ascending order before changing any contribution; at most 256 locks."
  # Caller owns the transaction and any affected assignments; acquire the entire
  # batch's stripe set first. See docs/TRANSACTIONS-AND-LOCKS.md.
  def lock_keys!(identities) do
    identities
    |> lock_stripes()
    |> Enum.each(fn stripe ->
      Repo.query!("SELECT pg_advisory_xact_lock(931741, $1)", [stripe])
    end)

    :ok
  end

  def lock_ids!(ids) do
    ids = ids |> Enum.reject(&is_nil/1) |> Enum.uniq()
    groups = Repo.all(from g in ConditionIncident, where: g.id in ^ids)
    lock_keys!(groups)
    groups
  end

  def lock!(id) do
    group = Repo.get!(ConditionIncident, id)
    lock_keys!([group])
    Repo.one!(from g in ConditionIncident, where: g.id == ^id, lock: "FOR UPDATE")
  end

  @doc "Apply one confirmed contribution. Reduce after every output of this observation; preserve report order."
  def observe!(assignment, stream, observation, definition, state, at) do
    declaration = identity(definition, stream.result_key)

    if is_nil(declaration),
      do: raise(ArgumentError, "A grouped result requires its accepted condition declaration")

    health = state["health"]

    current =
      Repo.one(
        from i in Incident,
          where: i.stream_id == ^stream.id and i.status == "open",
          lock: "FOR UPDATE"
      )

    cond do
      health in ["WARN", "CRIT"] and is_nil(current) ->
        group = open_group!(declaration, state, at)

        incident =
          Repo.insert!(%Incident{
            condition_incident_id: group.id,
            assignment_id: assignment.id,
            result_key: stream.result_key,
            stream_id: stream.id,
            environment: definition["environment"],
            environment_label: definition["environment_label"],
            health: health,
            impacts: state["impacts"] || [],
            opened_at: at,
            opening_generation: observation.generation,
            opening_observation_id: observation.id,
            latest_failure_observation_id: observation.id,
            latest_observation_id: observation.id
          })

        Mondek.CorrelationGrouping.enqueue_opening!(incident)
        group.id

      health in ["WARN", "CRIT"] and not is_nil(current.condition_incident_id) ->
        attrs = %{
          health: health,
          impacts: state["impacts"] || [],
          latest_failure_observation_id: observation.id,
          latest_observation_id: observation.id
        }

        attrs =
          if current.health != health or
               impact_keys(current.impacts) != impact_keys(attrs.impacts),
             do: Map.put(attrs, :attention_revision, current.attention_revision + 1),
             else: attrs

        attrs =
          if current.acknowledgement_mode &&
               (severity(health) > severity(current.acknowledgement_ceiling) or
                  Enum.any?(
                    impact_keys(attrs.impacts),
                    &(&1 not in current.acknowledgement_impacts)
                  )),
             do:
               Map.merge(
                 attrs,
                 Monitoring.end_acknowledgement_attrs!(
                   current,
                   "Acknowledgement ended automatically: contributor severity exceeded its acknowledged limit or a new material impact appeared.",
                   at
                 )
               ),
             else: attrs

        if Map.has_key?(attrs, :attention_revision),
          do:
            Mondek.ContextReassessment.support_changed!(
              current,
              health,
              impact_keys(attrs.impacts)
            )

        Monitoring.change(current, attrs)
        current.condition_incident_id

      health == "OK" and not is_nil(current) and not is_nil(current.condition_incident_id) ->
        reason =
          if Monitoring.same_recovery_contract?(
               assignment.id,
               current.opening_generation,
               observation.generation
             ), do: "measured_recovery", else: "configuration_changed"

        close_contribution!(current, reason, observation.id, at)
        current.condition_incident_id

      is_nil(current) ->
        nil

      true ->
        current.condition_incident_id
    end
  end

  @doc "Close grouped contributions for retired streams; returns IDs to reduce after the complete mutation batch."
  def retire_contributions!(stream_ids, reason, at) do
    Repo.all(
      from i in Incident,
        where:
          i.stream_id in ^stream_ids and i.status == "open" and
            not is_nil(i.condition_incident_id),
        order_by: [asc: i.id],
        lock: "FOR UPDATE"
    )
    |> Enum.map(fn incident ->
      close_contribution!(incident, reason, nil, at)
      incident.condition_incident_id
    end)
    |> Enum.uniq()
  end

  @doc "Reduce all outputs of one observation, or a complete inventory retirement; holds do not create facts."
  def reduce!(ids, at, observation \\ nil)

  def reduce!(ids, at, observation) when is_list(ids) do
    ids
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&reduce_one!(&1, at, observation))
  end

  def reduce!(id, at, observation), do: reduce!([id], at, observation) |> List.first()

  defp reduce_one!(id, at, observation) do
    group = Repo.one!(from g in ConditionIncident, where: g.id == ^id, lock: "FOR UPDATE")

    members =
      Repo.all(
        from i in Incident,
          where: i.condition_incident_id == ^id and i.status == "open",
          order_by: [asc: i.opened_at, asc: i.id]
      )

    if group.status == "closed" do
      group
    else
      if members == [] do
        close_group!(group, at, observation)
      else
        health = members |> Enum.max_by(&severity(&1.health)) |> Map.fetch!(:health)

        impacts =
          members
          |> Enum.flat_map(& &1.impacts)
          |> Enum.uniq_by(& &1["key"])
          |> Enum.sort_by(& &1["key"])

        fingerprint =
          members
          |> Enum.map(&{&1.id, &1.health, impact_keys(&1.impacts)})
          |> Enum.sort()
          |> :erlang.term_to_binary()
          |> then(&:crypto.hash(:sha256, &1))
          |> Base.encode16(case: :lower)

        changed? = group.support_fingerprint != fingerprint
        attention? = health != group.health or impact_keys(impacts) != impact_keys(group.impacts)

        invalid_ack? =
          group.acknowledgement_mode &&
            (severity(health) > severity(group.acknowledgement_ceiling) or
               Enum.any?(impact_keys(impacts), &(&1 not in group.acknowledgement_impacts)))

        attrs = %{
          health: health,
          impacts: impacts,
          support_fingerprint: fingerprint,
          attention_revision: group.attention_revision + if(attention?, do: 1, else: 0)
        }

        attrs =
          if invalid_ack?,
            do:
              Map.merge(
                attrs,
                end_ack!(
                  group,
                  "Acknowledgement ended automatically: severity exceeded its reviewed limit or a new material impact appeared. Maintenance does not extend acknowledgement coverage.",
                  at
                )
              ),
            else: attrs

        group = Monitoring.change(group, attrs)

        if changed? do
          reconcile_facts!(group, members, at, observation)
          request_gate_wake!(group.id)
        end

        group
      end
    end
  end

  defp open_group!(declaration, state, at) do
    namespace = declaration["namespace"]
    key = declaration["key"]
    environment = declaration["environment"]

    Repo.one(
      from g in ConditionIncident,
        where:
          g.namespace == ^namespace and g.key == ^key and g.status == "open" and
            fragment("? IS NOT DISTINCT FROM ?", g.environment, type(^environment, :string)),
        lock: "FOR UPDATE"
    ) ||
      Repo.insert!(%ConditionIncident{
        namespace: namespace,
        key: key,
        environment: environment,
        label: declaration["label"],
        opened_at: at,
        health: state["health"],
        impacts: state["impacts"] || []
      })
  end

  defp close_contribution!(incident, reason, observation_id, at) do
    Mondek.ContextReassessment.support_changed!(incident)

    attrs =
      Monitoring.end_acknowledgement_attrs!(
        incident,
        "Acknowledgement ended with the contribution (#{reason}).",
        at
      )

    Monitoring.change(
      incident,
      Map.merge(attrs, %{
        status: "closed",
        closed_at: at,
        closure_reason: reason,
        closing_observation_id: observation_id,
        latest_observation_id: observation_id || incident.latest_observation_id,
        attention_revision: incident.attention_revision + 1
      })
    )
  end

  defp close_group!(group, at, observation) do
    closed =
      Repo.all(
        from i in Incident,
          where: i.condition_incident_id == ^group.id,
          order_by: [desc: i.closed_at, desc: i.id]
      )

    reasons =
      closed
      |> Enum.map(& &1.closure_reason)
      |> Enum.reject(&(&1 == "measured_recovery" or is_nil(&1)))
      |> Enum.uniq()
      |> Enum.sort()

    reason =
      case reasons do
        [] -> "measured_recovery"
        [only] -> only
        _ -> "mixed_resolution"
      end

    # Every report in one transport batch may have the same receipt time. Only
    # the exact observation triggering this reduction establishes closing evidence.
    closing_member =
      observation && Enum.find(closed, &(&1.closing_observation_id == observation.id))

    observation_id = closing_member && observation.id

    group =
      Monitoring.change(
        group,
        Map.merge(
          end_ack!(group, "Acknowledgement ended with the shared incident (#{reason}).", at),
          %{
            status: "closed",
            closed_at: at,
            closure_reason: reason,
            closure_reasons: reasons,
            closing_observation_id: observation_id,
            attention_revision: group.attention_revision + 1
          }
        )
      )

    Repo.all(
      from f in ConditionFact, where: f.condition_incident_id == ^group.id and is_nil(f.ended_at)
    )
    |> Enum.each(&end_fact!(&1, "condition_ended", at))

    outcomes =
      if NotificationDelivery.enabled?() do
        for original <- NotificationOwnership.attempted(:condition_incident_id, group.id) do
          notice = create_occurrence!(group, nil, closing_member, nil, at, original)
          {original, :created, "attempted_failure", group.id, notice}
        end
      else
        []
      end

    NotificationEvent.record!("condition", group.id, observation_id || group.id, at, outcomes)

    request_gate_wake!(group.id)
    group
  end

  defp reconcile_facts!(group, members, at, observation) do
    severity_facts =
      [{"severity", "WARN", "Warning severity"}] ++
        if(Enum.any?(members, &(&1.health == "CRIT")),
          do: [{"severity", "CRIT", "Critical severity"}],
          else: []
        )

    desired = severity_facts ++ Enum.map(group.impacts, &{"impact", &1["key"], &1["label"]})

    active =
      Repo.all(
        from f in ConditionFact,
          where: f.condition_incident_id == ^group.id and is_nil(f.ended_at)
      )

    keys = MapSet.new(desired, fn {kind, key, _} -> {kind, key} end)

    Enum.each(active, fn fact ->
      unless MapSet.member?(keys, {fact.kind, fact.key}),
        do: end_fact!(fact, "evidence_ended", at)
    end)

    active_by_key = Map.new(active, &{{&1.kind, &1.key}, &1})

    facts =
      Enum.map(desired, fn {kind, key, label} ->
        active_by_key[{kind, key}] ||
          create_fact!(group, kind, key, label, Enum.find(members, &supports?(&1, kind, key)), at)
      end)

    # A pause stops legacy requests. Comparison still needs the transition
    # to distinguish a recovery and recurrence between two admissions.
    outcomes =
      if NotificationDelivery.enabled?() and not Mondek.NotificationPolicy.live?(),
        do: request_facts!(group, members, facts, at),
        else: []

    # Inventory retirement has no observation. A support set may recur
    # across retirements, so include the IDs of all ended contributions.
    replay_key =
      if observation do
        observation.id
      else
        retired =
          Repo.all(
            from i in Incident,
              where: i.condition_incident_id == ^group.id and i.status == "closed",
              order_by: i.id,
              select: i.id
          )

        :crypto.hash(:sha256, [group.support_fingerprint | retired])
        |> Base.encode16(case: :lower)
      end

    NotificationEvent.record!("condition", group.id, replay_key, at, outcomes)
  end

  defp request_facts!(group, members, facts, at) do
    warn = Enum.find(facts, &(&1.kind == "severity" and &1.key == "WARN"))

    supported =
      Enum.map(facts, fn fact ->
        {fact, Enum.find(members, &notification_support?(&1, fact.kind, fact.key))}
      end)

    requested =
      Repo.all(
        from o in Occurrence,
          join: f in ConditionFact,
          on: f.id == o.condition_fact_id,
          where: is_nil(o.projection),
          where: o.condition_incident_id == ^group.id and is_nil(f.ended_at),
          distinct: [
            o.condition_fact_id,
            fragment("mondek_recipient(?, ?)", o.destination, o.payload)
          ],
          order_by: [desc: o.message_version],
          select:
            {{fragment("mondek_recipient(?, ?)", o.destination, o.payload), o.condition_fact_id},
             o.id}
      )
      |> Map.new()

    coverage =
      Repo.all(
        from o in Occurrence,
          where: is_nil(o.projection),
          where: o.condition_incident_id == ^group.id and o.covered_warn_fact_id == ^warn.id,
          where: fragment("mondek_condition_receipt(?)", o.id),
          distinct: fragment("mondek_recipient(?, ?)", o.destination, o.payload),
          order_by: [desc: o.inserted_at, desc: o.id],
          select: {fragment("mondek_recipient(?, ?)", o.destination, o.payload), o.id}
      )
      |> Map.new()

    for target <- NotificationDelivery.active_targets(),
        recipient = NotificationOwnership.key(target),
        {fact, member} <- supported do
      cond do
        existing = requested[{recipient, fact.id}] ->
          {target, :covered, "already_requested", fact.id, existing}

        fact.id == warn.id and Map.has_key?(coverage, recipient) ->
          {target, :covered, "accepted_critical", fact.id, coverage[recipient]}

        is_nil(member) ->
          {target, :skipped, "no_direct_evidence", fact.id, nil}

        true ->
          covers = if fact.kind == "severity" and fact.key == "CRIT", do: warn.id, else: nil
          notice = create_occurrence!(group, fact, member, covers, at, target)
          {target, :created, "new_fact", fact.id, notice}
      end
    end
  end

  defp create_fact!(group, kind, key, label, member, at) do
    Repo.insert!(%ConditionFact{
      condition_incident_id: group.id,
      kind: kind,
      key: key,
      label: label,
      opened_at: at,
      opening_observation_id: member.latest_observation_id,
      opening_incident_id: member.id
    })
  end

  defp end_fact!(fact, reason, at) do
    Monitoring.change(fact, %{ended_at: at, end_reason: reason})

    Repo.update_all(
      from(o in Occurrence,
        where: is_nil(o.projection),
        where: o.condition_fact_id == ^fact.id and o.status not in ^@terminal
      ),
      set: [status: "superseded"]
    )
  end

  defp create_occurrence!(group, fact, member, covers, at, original) do
    occurrence = insert_message!(group, fact, member, covers, at, original)
    Monitoring.enqueue_notification!(occurrence)
    occurrence
  end

  def replace_message!(previous, group, member, at) do
    fact = Repo.get!(ConditionFact, previous.condition_fact_id)
    Monitoring.change(previous, %{status: "superseded"})

    successor =
      insert_message!(group, fact, member, previous.covered_warn_fact_id, at, previous)

    NotificationObligation.transfer!(previous, successor)
    successor
  end

  defp insert_message!(group, fact, member, covers, at, original) do
    previous = if fact && is_struct(original, Occurrence), do: original
    id = Ecto.UUID.generate()
    observation_id = if fact, do: member.latest_observation_id, else: group.closing_observation_id
    observation = if observation_id, do: Repo.get!(Observation, observation_id)

    requested =
      if fact,
        do: %{"id" => fact.id, "kind" => fact.kind, "key" => fact.key, "label" => fact.label}

    result =
      if observation && member,
        do: Enum.find(observation.payload["results"] || [], &(&1["key"] == member.result_key))

    payload = %{
      "version" => 2,
      "occurrence_id" => id,
      "condition_incident_id" => group.id,
      "kind" => if(fact, do: "firing", else: "resolved"),
      "requested_fact" => requested,
      "condition" => %{"namespace" => group.namespace, "key" => group.key, "label" => group.label},
      "environment" => group.environment,
      "group_health_at_creation" => group.health,
      "attention_revision" => group.attention_revision,
      "created_at" => Monitoring.iso(at),
      "closure_reason" => group.closure_reason,
      "closure_reasons" => group.closure_reasons,
      "observation_id" => observation_id,
      "contribution_id" => member && member.id,
      "generation" => observation && observation.generation,
      "result_key" => member && member.result_key,
      "source_at" => result && result["source_at"],
      "covered_warn_fact_id" => covers
    }

    {payload, destination} =
      Mondek.NotificationDelivery.snapshot(
        payload,
        group.label,
        result && result["summary"],
        result && result["health"],
        original
      )

    occurrence =
      Repo.insert!(%Occurrence{
        id: id,
        condition_incident_id: group.id,
        condition_fact_id: fact && fact.id,
        obligation_id: previous && previous.obligation_id,
        message_version: if(previous, do: previous.message_version + 1, else: 1),
        gate_revision: if(previous, do: previous.gate_revision, else: 0),
        covered_warn_fact_id: covers,
        kind: payload["kind"],
        attention_revision: group.attention_revision,
        payload: payload,
        destination: destination,
        inserted_at: at
      })

    if observation do
      Repo.insert!(%OccurrenceEvidence{
        occurrence_id: id,
        observation_id: observation.id,
        incident_id: member.id,
        result_key: member.result_key,
        generation: observation.generation,
        role: if(fact, do: "fact", else: "closure")
      })
    end

    occurrence
  end

  # Only admission may replace a stale message. Inspection still reflects
  # the holds on already attempted evidence and never writes a new version.
  def dispatch_eligibility(o, group, at) do
    if o.condition_fact_id && not NotificationObligation.current?(o),
      do: :superseded,
      else: evaluate(o, group, at, nil, :dispatch)
  end

  def delivery_eligibility(o, group, at, context \\ nil),
    do: evaluate(o, group, at, context, :inspect)

  defp evaluate(occurrence, group, at, context, mode) do
    cond do
      occurrence.status == "delivered" ->
        :delivered

      occurrence.status in ["superseded", "expired"] ->
        :superseded

      occurrence.kind == "resolved" ->
        :eligible

      group.status != "open" ->
        :superseded

      true ->
        fact = Repo.get!(ConditionFact, occurrence.condition_fact_id)

        cond do
          fact.ended_at || covered?(fact, Mondek.NotificationOwnership.key(occurrence)) ->
            :superseded

          true ->
            context = context || delivery_context(group.id, at)
            base = fact_eligibility(occurrence, fact, group, context, at, mode)

            if (base == :eligible or match?({:replace, _}, base)) and fact.kind == "severity" and
                 fact.key == "WARN" do
              case defer_to_critical(
                     group,
                     context,
                     at,
                     Mondek.NotificationOwnership.key(occurrence)
                   ) do
                :eligible -> base
                gate -> gate
              end
            else
              base
            end
        end
    end
  end

  def active_members(id) do
    Repo.all(
      from i in Incident,
        join: a in Assignment,
        on: a.id == i.assignment_id,
        where: i.condition_incident_id == ^id and i.status == "open",
        select: {i, struct(a, [:id, :source_id, :source_key, :retired_at])}
    )
  end

  @doc false
  def delivery_context(id, at) do
    members = active_members(id)
    %{members: members, maintenance: Maintenance.active_for_many(members, at)}
  end

  @doc false
  def supporting_maintenance(occurrence, context) do
    case occurrence.payload["requested_fact"] do
      %{"kind" => kind, "key" => key} ->
        context.members
        |> Enum.filter(fn {incident, _} -> notification_support?(incident, kind, key) end)
        |> Enum.flat_map(fn {incident, _} -> Map.get(context.maintenance, incident.id, []) end)
        |> Enum.uniq_by(& &1.id)

      _ ->
        []
    end
  end

  defp fact_eligibility(o, fact, group, context, at, mode) do
    if Monitoring.acknowledgement_active?(group, at) do
      {:gated, ["acknowledgement"], group.acknowledged_until}
    else
      original = o.payload["contribution_id"]

      support =
        for {i, a} <- context.members,
            is_nil(a.retired_at),
            notification_support?(i, fact.kind, fact.key),
            do: {i, member_gate(i, context.maintenance, at)}

      eligible = for {i, :eligible} <- support, do: i
      source = Enum.find(support, fn {i, _} -> i.id == original end)

      cond do
        support == [] and fact.kind == "severity" and fact.key == "WARN" ->
          # CRIT can keep this lifetime open after the last WARN recovers.
          # Reconciliation wakes the job if actual WARN evidence returns.
          {:gated, ["warning_evidence"], nil}

        support == [] ->
          :superseded

        match?({_, :eligible}, source) ->
          :eligible

        eligible == [] ->
          gates = Enum.map(support, &elem(&1, 1))
          dates = for {:gated, _, until} <- gates, until, do: until

          {:gated, gates |> Enum.flat_map(&elem(&1, 1)) |> Enum.uniq(),
           Enum.min(dates, DateTime, fn -> nil end)}

        NotificationObligation.attempted?(o.id) ->
          # Eligibility belongs to the shared fact. An admitted message
          # keeps its original evidence, even when a peer now sustains it.
          :eligible

        mode == :dispatch ->
          {:replace, Enum.min_by(eligible, & &1.id)}

        true ->
          :eligible
      end
    end
  end

  defp member_gate(i, maintenance, at) do
    windows = Map.get(maintenance, i.id, [])
    ack? = Monitoring.acknowledgement_active?(i, at)

    gates =
      if(ack?, do: ["individual_acknowledgement"], else: []) ++
        if(windows != [], do: ["maintenance"], else: [])

    if gates == [] do
      :eligible
    else
      until =
        unless ack? and is_nil(i.acknowledged_until) do
          ([if(ack?, do: i.acknowledged_until)] ++ Enum.map(windows, & &1.ends_at))
          |> Enum.reject(&is_nil/1)
          |> Enum.max(DateTime)
        end

      {:gated, gates, until}
    end
  end

  defp covered?(%{kind: "severity", key: "WARN"} = fact, recipient) do
    Repo.exists?(
      from o in Mondek.NotificationOwnership.for_recipient(Occurrence, recipient),
        where:
          o.condition_incident_id == ^fact.condition_incident_id and
            o.covered_warn_fact_id == ^fact.id,
        where: fragment("mondek_condition_receipt(?)", o.id)
    )
  end

  defp covered?(_, _), do: false

  defp defer_to_critical(group, context, at, recipient) do
    higher =
      Repo.one(
        from o in Mondek.NotificationOwnership.for_recipient(Occurrence, recipient),
          join: f in ConditionFact,
          on: f.id == o.condition_fact_id,
          where:
            o.condition_incident_id == ^group.id and f.kind == "severity" and f.key == "CRIT" and
              is_nil(f.ended_at) and is_nil(f.covered_by_occurrence_id) and
              o.status in ["pending", "retrying", "delivering"],
          select: {o, f}
      )

    case higher do
      {occurrence, fact} ->
        budget? =
          Repo.exists?(
            from j in Oban.Job,
              where:
                j.worker == "Mondek.NotificationWorker" and
                  fragment("?->>'occurrence_id' = ?", j.args, ^occurrence.id) and
                  j.state in ["available", "scheduled", "retryable", "executing"] and
                  (j.attempt < j.max_attempts or j.state == "executing")
          )

        if budget? and
             fact_eligibility(occurrence, fact, group, context, at, :inspect) == :eligible,
           do: {:gated, ["higher_severity_delivery"], DateTime.add(at, 30)},
           else: :eligible

      nil ->
        :eligible
    end
  end

  @doc "Record accepted higher-severity coverage, including a late accepted attempt after supersession."
  def delivery_accepted!(occurrence, at) do
    if occurrence.covered_warn_fact_id do
      fact = Repo.get!(ConditionFact, occurrence.covered_warn_fact_id)

      if is_nil(fact.covered_by_occurrence_id) do
        Monitoring.change(fact, %{covered_by_occurrence_id: occurrence.id, covered_at: at})
      end

      Repo.update_all(
        from(
          o in Mondek.NotificationOwnership.for_recipient(
            Occurrence,
            Mondek.NotificationOwnership.key(occurrence)
          ),
          where: o.condition_fact_id == ^fact.id and o.status not in ^@terminal
        ),
        set: [status: "superseded"]
      )
    end

    request_gate_wake!(occurrence.condition_incident_id)
    :ok
  end

  def request_gate_wake!(id) do
    Repo.update_all(from(o in Occurrence, where: o.condition_incident_id == ^id),
      inc: [gate_revision: 1]
    )

    :ok
  end

  def acknowledge(id, options, note, at \\ Monitoring.now(), actor \\ "Local operator") do
    with {:ok, _} <- Ecto.UUID.cast(id),
         :ok <- Monitoring.validate_acknowledgement_note(note),
         {:ok, mode, until, revisions} <- Monitoring.acknowledgement_options(options, at) do
      result =
        Repo.transaction(fn ->
          Mondek.NotificationActivation.lock!()
          existing = Repo.get(ConditionIncident, id) || Repo.rollback(:not_found)
          lock_keys!([existing])

          group =
            Repo.one(from g in ConditionIncident, where: g.id == ^id, lock: "FOR UPDATE") ||
              Repo.rollback(:not_found)

          if revisions &&
               (revisions["revision"] != group.acknowledgement_revision or
                  revisions["attention_revision"] != group.attention_revision),
             do: Repo.rollback(:stale)

          if group.status != "open",
            do: Repo.rollback({:invalid, "Only an open incident can be acknowledged."})

          ended? = mode == "end"
          revision = group.acknowledgement_revision + 1

          if revision > 9_223_372_036_854_775_806,
            do: Repo.rollback({:invalid, "Acknowledgement revision range exhausted."})

          Repo.insert!(%Control{
            condition_incident_id: id,
            kind: if(ended?, do: "acknowledgement_ended", else: "acknowledgement"),
            acknowledgement_mode: if(ended?, do: "ended", else: mode),
            acknowledgement_revision: revision,
            acknowledgement_ceiling:
              if(ended?, do: group.acknowledgement_ceiling, else: group.health),
            acknowledgement_impacts:
              if(ended?, do: group.acknowledgement_impacts, else: impact_keys(group.impacts)),
            actor: actor,
            reason: note,
            until: if(ended?, do: at, else: until),
            inserted_at: at
          })

          updated =
            Monitoring.change(group, %{
              acknowledgement_mode: if(ended?, do: nil, else: mode),
              acknowledgement_revision: revision,
              acknowledged_until: if(ended?, do: nil, else: until),
              acknowledged_by: actor,
              acknowledgement_note: note,
              acknowledgement_ceiling: if(ended?, do: nil, else: group.health),
              acknowledgement_impacts: if(ended?, do: [], else: impact_keys(group.impacts))
            })

          request_gate_wake!(id)
          Monitoring.public(updated)
        end)

      Monitoring.notify()
      result
    else
      :error -> {:error, {:invalid, "Malformed shared incident ID."}}
      error -> error
    end
  end

  defp end_ack!(group, reason, at) do
    revision = group.acknowledgement_revision + 1

    if Monitoring.acknowledgement_active?(group, at) do
      Repo.insert!(%Control{
        condition_incident_id: group.id,
        kind: "acknowledgement_ended",
        acknowledgement_mode: "ended",
        acknowledgement_revision: revision,
        acknowledgement_ceiling: group.acknowledgement_ceiling,
        acknowledgement_impacts: group.acknowledgement_impacts,
        actor: "Mondek",
        reason: reason,
        until: at,
        inserted_at: at
      })
    end

    %{
      acknowledgement_mode: nil,
      acknowledged_until: nil,
      acknowledgement_ceiling: nil,
      acknowledgement_impacts: [],
      acknowledgement_revision: revision
    }
  end

  # CRIT establishes the WARN threshold lifetime, but only WARN can
  # request, replace or authorize a separate lower-severity message.
  defp notification_support?(incident, "severity", key), do: incident.health == key
  defp notification_support?(incident, kind, key), do: supports?(incident, kind, key)

  defp supports?(incident, "severity", key), do: severity(incident.health) >= severity(key)
  defp supports?(incident, "impact", key), do: Enum.any?(incident.impacts, &(&1["key"] == key))
  defp impact_keys(impacts), do: impacts |> Enum.map(& &1["key"]) |> Enum.uniq() |> Enum.sort()
  defp severity("CRIT"), do: 2
  defp severity("WARN"), do: 1
  defp severity(_), do: 0

  defp identity_key(%ConditionIncident{} = group),
    do: Jason.encode!([group.namespace, group.key, group.environment])

  defp identity_key(identity),
    do: Jason.encode!([identity["namespace"], identity["key"], identity["environment"]])
end
