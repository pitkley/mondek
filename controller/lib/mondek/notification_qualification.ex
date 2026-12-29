# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationQualification do
  @moduledoc """
  Recipient qualification for manual exercises and reviewed delivery jobs.
  Only work pinned to a live policy can enqueue transport. The only
  deliverable bytes are returned after the admission transaction commits.
  """
  import Ecto.Query

  require Mondek.Repo

  alias Mondek.{
    Attempt,
    CorrelationCredit,
    CorrelationDelivery,
    Correlations,
    Maintenance,
    Monitoring,
    NotificationActivation,
    NotificationDecision,
    NotificationDecisionControls,
    NotificationDelivery,
    NotificationMisses,
    NotificationObligation,
    NotificationOwnership,
    NotificationPolicy,
    NotificationProjection,
    NotificationRestrictions,
    NotificationScheduler,
    Occurrence,
    Repo
  }

  def admit_group(ids) do
    Mondek.NotificationEnvelope.admit(ids, fn o ->
      {_, evaluate} = prepare(o.projection["event"], o.id)
      fn at -> evaluate.(at, &admission/1) end
    end)
  end

  def admit_routed_group(ids) do
    Mondek.NotificationEnvelope.admit(
      ids,
      fn rows ->
        unless NotificationPolicy.live?(), do: Repo.rollback(:inactive_route)
        # Monitoring groups share one frozen event. Decode it once and
        # evaluate each interruption against only its own live controls.
        snapshots =
          case hd(rows) do
            %Occurrence{monitoring_incident_id: nil} ->
              %{}

            first ->
              event = first.projection["event"]

              [[owner, revision, evidence]] =
                Repo.query!(
                  "SELECT owner_id::text,policy_revision,evidence FROM notification_decision_work WHERE event_id=$1 AND kind='monitoring'",
                  [Ecto.UUID.dump!(event)]
                ).rows

              facts = Map.new(evidence["facts"], &{&1["id"], &1})

              Map.new(rows, fn row ->
                if row.projection["event"] != event, do: Repo.rollback(:incompatible)
                fact = Map.fetch!(facts, row.projection["fact"])
                {row.id, [["monitoring", owner, revision, %{evidence | "facts" => [fact]}]]}
              end)
          end

        for row <- rows do
          {_, evaluate} = prepare(row.projection["event"], row.id, snapshots[row.id])

          fn at ->
            evaluate.(at, fn c ->
              unless c.live, do: Repo.rollback(:inactive_route)
              # Exact-case admission holds the window locks. A successful
              # group transfers only admitted children in the same commit.
              admission(%{c | row: %{c.row | collection_revision: nil}})
            end)
          end
        end
      end,
      true
    )
  end

  def finish_group(id, result),
    do: Mondek.NotificationEnvelope.finish(id, result, &finish_locked/3)

  def stage_page(event_id, job_id),
    do:
      Mondek.MonitoringQualification.stage_page(event_id, job_id, &transaction/4, &stage_locked/1)

  # The worker already read the immutable kind from decision work.
  @doc false
  def stage_choices(event, choices) do
    transaction(event, nil, fn c ->
      unless c.kind in ~w(individual condition) and c.project == c.active,
        do: Repo.rollback(:ineligible)

      stage_locked(Map.put(c, :choices, choices))
    end)
  end

  @doc false
  def with_choice(event, fun), do: transaction(event, nil, fun)

  def stage_individual(event_id), do: transaction(event_id, nil, &stage_locked/1)

  def stage(event_id),
    do: Mondek.MonitoringQualification.stage(event_id, &transaction/4, &stage_locked/1)

  def admit_monitoring(job) do
    event = job.args["monitoring_event"]

    snapshot = Mondek.MonitoringDispatch.snapshot(job)
    frozen = Mondek.MonitoringDispatch.frozen(job)

    transaction(
      event,
      nil,
      fn c ->
        result = admit_dispatch(c, event, job, frozen)
        Mondek.MonitoringDispatch.measure(:admission, c.native_locked_at)
        result
      end,
      snapshot
    )
  end

  defp admit_dispatch(c, event, job, frozen) do
    unless c.kind == "monitoring" and c.live, do: Repo.rollback(:inactive_route)

    case Mondek.MonitoringDispatch.rows(job, c.at, frozen) do
      {:wait, _} = delay ->
        delay

      [] ->
        :ended

      [{first, _} | _] = members ->
        :telemetry.execute(
          [:mondek, :monitoring_dispatch, :admission],
          %{members: length(members)},
          %{}
        )

        p = first.projection

        unless p["event"] == event and p["revision"] == c.revision,
          do: Repo.rollback(:inactive_route)

        if Enum.any?(members, fn {o, _} -> o.status == "delivering" end) and
             Repo.exists?(
               from a in Attempt,
                 join: o in Occurrence,
                 on: o.id == a.occurrence_id,
                 where:
                   fragment("?.monitoring_dispatch_id=?", o, ^job.id) and a.status == "started" and
                     a.started_at > ^DateTime.add(c.at, -60)
             ) do
          :busy
        else
          opening = p["purpose"] == "failure"

          actions =
            if opening,
              do: dispatch_actions(c, p),
              else: %{}

          legacy =
            if opening,
              do:
                Mondek.MonitoringQualification.legacy_attempts(
                  c.owner,
                  Enum.uniq(
                    Map.keys(actions) ++ Enum.map(members, fn {o, _} -> o.projection["fact"] end)
                  ),
                  [p["endpoint"]]
                ),
              else: MapSet.new()

          members = if opening, do: members, else: refresh_closures(c, job, members)

          groups =
            Enum.group_by(
              members,
              fn {o, credit} ->
                key = o.projection["fact"]
                monitoring_state(c, o, credit, actions[key], legacy)
              end,
              &elem(&1, 0)
            )

          totals =
            if opening and p["delivery_class"] == "immediate" and is_nil(job.args["first_page"]) do
              Enum.count(actions, fn {id, a} ->
                a["status"] == "direct" and p["destination"] in a["destinations"] and
                  id not in c.restored and {id, p["endpoint"]} not in legacy
              end)
            end

          Mondek.MonitoringDispatch.admit(Map.put(c, :active_count, totals), job, groups)
        end
    end
  end

  # Loss selectors are shared. Reuse a decision only for identical live
  # support, including its eligibility and denials. Retain every fact ID.
  defp dispatch_actions(c, p) do
    for {fact, ids} <- Enum.group_by(c.evidence["facts"], &Map.delete(&1, "id"), & &1["id"]),
        a <- actions(%{c | evidence: %{c.evidence | "facts" => [Map.put(fact, "id", hd(ids))]}}),
        a["recipient"] == p["recipient"],
        id <- ids,
        into: %{},
        do: {id, a}
  end

  # A denial at closure leaves an obligation without disclosable bytes.
  # On restoration rebuild only from the actual attempted memberships.
  defp refresh_closures(c, job, members) do
    for {o, credit} = pair <- members do
      p = o.projection

      with true <-
             is_nil(p["body"]) and credit.spent == 0 and
               not NotificationDelivery.expired?(o, c.at),
           true <- permitted(c, p),
           {:ok, body, manifest} <- render_recovery(c, p) do
        fresh = successor(%{c | row: o}, %{p | "body" => body, "manifest" => manifest}, nil)
        Mondek.MonitoringDispatch.assign!([Ecto.UUID.dump!(fresh.id)], job.id)
        {fresh, credit}
      else
        _ -> pair
      end
    end
  end

  defp monitoring_state(c, o, credit, action, legacy) do
    p = o.projection
    opening = p["purpose"] == "failure"

    cond do
      opening and (c.terminal or p["fact"] in c.restored or {p["fact"], p["endpoint"]} in legacy) ->
        :ended

      NotificationDelivery.expired?(o, c.at) ->
        :expired

      credit.spent >= credit.limit ->
        :exhausted

      not permitted(c, p) or
          not NotificationProjection.permitted?(p["manifest"], c.active, p["recipient"], c.denied) ->
        :blocked

      is_nil(p["body"]) or not NotificationProjection.matches?(p["manifest"], p["body"]) ->
        :blocked

      not NotificationDelivery.enabled?() ->
        :held

      opening and not is_nil(action) and action["status"] == "held" ->
        :held

      opening and
          (is_nil(action) or action["status"] != "direct" or
             p["destination"] not in action["destinations"]) ->
        :blocked

      true ->
        :send
    end
  end

  def admit(id), do: message(id, &admission/1)

  def admit_routed(id, job \\ nil) do
    message(id, fn c ->
      p = c.row.projection

      unless NotificationPolicy.live?(p["revision"]) and NotificationPolicy.live?(),
        do: Repo.rollback(:inactive_route)

      # A reviewed replacement may win the owner lock after the worker
      # looked up the latest version. Keep its only job alive in that case.
      result =
        cond do
          not NotificationObligation.current?(c.row) -> :replaced
          (seconds = Mondek.NotificationEnvelope.wait(c.row, c.at)) > 0 -> {:wait, seconds}
          true -> admission(c)
        end

      NotificationScheduler.routed_result(c, job, result)
    end)
  end

  @doc "Review or release one missed fact at a single currently authorized receiver."
  def release(item, actor) do
    NotificationPolicy.validate_actor!(actor)

    if item["fact"] == "legacy" do
      case Repo.transaction(fn ->
             NotificationActivation.lock!()
             Maintenance.lock!(:shared)
             Correlations.lock!(:shared)
             {event, fact} = Mondek.NotificationAdoption.prepare!(item)

             case release_event(%{item | "fact" => fact}, actor, event) do
               {:ok, %{status: "reserved"} = result} ->
                 result

               {:ok, result} ->
                 Repo.rollback({:review, result})

               {:error, reason} ->
                 Repo.rollback(reason)
             end
           end) do
        {:error, {:review, result}} -> {:ok, result}
        result -> result
      end
    else
      release_event(item, actor, item["id"])
    end
  end

  defp release_event(item, actor, event) do
    transaction(event, nil, fn c ->
      unless c.live, do: Repo.rollback(:inactive_route)
      fact = item["fact"]
      recipient = item["recipient"]
      destination = item["destination"]

      unless NotificationMisses.pending?(c.id, fact, recipient, destination),
        do: Repo.rollback(:not_pending)

      available =
        for {id, key} <- c.current.endpoints, c.endpoints[id] == key, into: MapSet.new(), do: id

      current =
        %{
          c
          | project: c.active,
            pinned: c.current,
            revision: c.current.revision,
            available: available
        }
        |> Map.delete(:actions)

      choices = actions(current)

      action =
        Enum.find(choices, &(&1["recipient"] == recipient and &1["fact_id"] == fact))

      status =
        cond do
          c.done or c.terminal or fact in c.restored ->
            "ended"

          is_nil(action) or action["status"] != "direct" or
              destination not in action["destinations"] ->
            "ineligible"

          true ->
            "eligible"
        end

      revisions = if status == "eligible", do: review_revisions(c)

      claim =
        :crypto.hash(
          :sha256,
          :erlang.term_to_binary(
            {item["id"], fact, recipient, destination, c.current.revision, revisions, status,
             action},
            [:deterministic]
          )
        )

      case item["review_token"] do
        nil ->
          %{
            status: status,
            review_token: Phoenix.Token.sign(MondekWeb.Endpoint, "route-release", claim)
          }

        token ->
          if Phoenix.Token.verify(MondekWeb.Endpoint, "route-release", token, max_age: 300) !=
               {:ok, claim} do
            NotificationMisses.record(c, item, actor, "stale", nil, choices)
          else
            row =
              if status == "eligible" do
                current = with_restored_support(current)

                case opening(current, action, destination) do
                  {p, target} -> reserve(current, {Map.put(p, "released_by", actor), target})
                  nil -> nil
                end
              end

            outcome =
              cond do
                row -> "reserved"
                status == "eligible" -> "covered"
                true -> status
              end

            if row, do: Mondek.NotificationAdoption.settle!(row)
            NotificationMisses.record(c, item, actor, outcome, row, choices)
          end
      end
    end)
  end

  def review(id), do: message(id, fn c -> Map.take(preview(c), [:token, :warning]) end)

  def replace(id, token, actor) do
    NotificationPolicy.validate_actor!(actor)

    message(id, fn c ->
      proposed = preview(c)

      unless match?(
               {:ok, value} when value == proposed.claim,
               Phoenix.Token.verify(MondekWeb.Endpoint, "recipient-replacement", token,
                 max_age: 300
               )
             ),
             do: Repo.rollback(:stale_review)

      successor(c, proposed.candidate, actor)
    end)
  end

  @doc false
  def with_exhausted(ids, action, fun) when is_list(ids) do
    snapshots = interruption_snapshots(ids)
    Map.new(ids, fn id -> {id, exhausted(id, action, snapshots, fun)} end)
  end

  def with_exhausted(id, action, fun), do: exhausted(id, action, %{}, fun)

  # Decode only the reviewed interruptions from each immutable outage.
  # Each member still checks current permission, support and receipts in
  # its own transaction. Do not retain live gates between members.
  defp interruption_snapshots(ids) do
    rows =
      Repo.query!(
        """
        WITH selected AS (
          SELECT (projection->>'event')::uuid AS event_id, jsonb_agg(projection->>'fact') AS facts
          FROM occurrences
          WHERE id=ANY($1::uuid[]) AND monitoring_incident_id IS NOT NULL
          GROUP BY 1
        )
        SELECT event_id::text, owner_id::text, policy_revision, evidence-'facts',
          jsonb_path_query_array(evidence->'facts', '$[*] ? (@.id == $ids[*])',
            jsonb_build_object('ids', selected.facts))
        FROM selected JOIN notification_decision_work USING(event_id)
        WHERE kind='monitoring'
        """,
        [Enum.map(ids, &Ecto.UUID.dump!/1)]
      ).rows

    for [event, owner, revision, evidence, facts] <- rows, fact <- facts, into: %{} do
      {{event, fact["id"]}, [["monitoring", owner, revision, Map.put(evidence, "facts", [fact])]]}
    end
  end

  defp exhausted(id, action, snapshots, fun) do
    message(id, snapshots, fn c ->
      o = c.row
      p = o.projection

      unless c.live and NotificationPolicy.live?(p["revision"]),
        do: Repo.rollback(:inactive_route)

      unless o.status == "exhausted" and NotificationObligation.current?(o) and not accepted?(o),
        do: Repo.rollback(:not_exhausted)

      if o.collection_revision != nil or in_flight?(o, c.at) or
           Mondek.NotificationBurstOrigins.pending_acceptance?(o) or
           Repo.exists?(
             from r in Mondek.CorrelationReservation,
               where: r.occurrence_id == ^id and r.status == "reserved"
           ),
         do: Repo.rollback(:delivery_in_progress)

      if action == "retry" do
        unless not NotificationDelivery.expired?(o, c.at) and
                 candidate(c) == {:ok, p} and
                 NotificationProjection.permitted?(
                   p["manifest"],
                   c.active,
                   p["recipient"],
                   c.denied
                 ) and
                 NotificationProjection.matches?(p["manifest"], p["body"]),
               do: Repo.rollback(:not_retryable)
      end

      fun.(o, c.current.revision, {c.id, review_revisions(c), o.transport_expires_at})
    end)
  end

  defp message(id, fun), do: message(id, %{}, fun)

  defp message(id, snapshots, fun) do
    case Repo.get(Occurrence, id) do
      %Occurrence{projection: %{"event" => event} = projection} ->
        transaction(event, id, fun, snapshots[{event, projection["fact"]}])

      _ ->
        {:error, :unknown_message}
    end
  end

  defp transaction(event, id, fun, snapshot \\ nil) do
    Repo.transaction(fn ->
      NotificationActivation.lock!()
      Maintenance.lock!(:shared)
      Correlations.lock!(:shared)
      {recipients, evaluate} = prepare(event, id, snapshot)
      NotificationRestrictions.guard!(recipients)
      evaluate.(NotificationScheduler.now(), fun)
    end)
  end

  defp prepare(event, id, snapshot \\ nil) do
    case snapshot ||
           Repo.cached_query!(
             "SELECT kind,owner_id::text,policy_revision,evidence FROM notification_decision_work WHERE event_id=$1",
             [Ecto.UUID.dump!(event)]
           ).rows do
      [[kind, owner, revision, evidence]] ->
        unless is_map(evidence["boundary"]), do: Repo.rollback(:unknown_provenance)
        checked = NotificationPolicy.active_revision!()
        {current, active} = NotificationPolicy.compiled!(checked)
        native = NotificationDecisionControls.lock(kind, owner, evidence)
        native_locked_at = System.monotonic_time()
        row = if id, do: Repo.one!(from o in Occurrence, where: o.id == ^id, lock: "FOR UPDATE")

        revision = if row, do: row.projection["revision"], else: revision
        {event, evidence, revision} = refresh_support(native, row, {event, evidence, revision})

        {pinned, project} =
          if checked == revision,
            do: {current, active},
            else: NotificationPolicy.compiled!(revision)

        recipients =
          if row do
            [row.projection["recipient"]]
          else
            # A closure may still owe a former recipient a private recovery.
            Map.keys(project.recipients) ++ if active, do: Map.keys(active.recipients), else: []
          end

        {recipients,
         fn at, fun ->
           denied = NotificationRestrictions.by_scope(recipients)

           {facts, gates, done} =
             NotificationDecisionControls.qualification(native, evidence, at, denied)

           file = Application.get_env(:mondek, :notification_destinations)

           endpoints =
             if is_map(file), do: NotificationActivation.endpoint_identities(file), else: %{}

           available =
             for {name, key} <- pinned.endpoints,
                 current && current.endpoints[name] == key && endpoints[name] == key,
                 into: MapSet.new(),
                 do: name

           state = %{
             live:
               not is_nil(current) and NotificationPolicy.live?(revision) and
                 (revision == current.revision or NotificationPolicy.live?(current.revision)),
             id: event,
             kind: kind,
             owner: owner,
             revision: revision,
             evidence: %{evidence | "facts" => facts},
             native: native,
             native_locked_at: native_locked_at,
             pinned: pinned,
             project: project,
             current: current,
             active: active,
             denied: denied,
             at: at,
             row: row,
             available: available,
             endpoints: endpoints,
             gates: gates,
             done: done,
             terminal: NotificationDecisionControls.terminal?(native, evidence),
             restored:
               MapSet.new(NotificationDecisionControls.restored_ids(native, evidence, gates))
           }

           fun.(with_restored_support(state))
         end}

      [] ->
        Repo.rollback(:unknown_event)
    end
  end

  # Resolve the current event under the condition lock. An obligation owns
  # its fact and endpoint, not the set of members present on its first attempt.
  defp refresh_support(
         %Mondek.ConditionIncident{status: "open", id: owner},
         %Occurrence{projection: %{"purpose" => "failure"} = p},
         original
       ) do
    case Repo.cached_query!(
           """
           SELECT w.event_id::text,w.evidence,w.policy_revision
           FROM notification_condition_heads h JOIN notification_decision_work w USING(event_id)
           WHERE h.owner_id=$1
           """,
           [Ecto.UUID.dump!(owner)]
         ).rows do
      [[event, evidence, revision]] ->
        revision = if p["released_by"] && event == p["event"], do: p["revision"], else: revision
        {event, evidence, revision}

      [] ->
        original
    end
  end

  defp refresh_support(
         %Mondek.MonitoringIncident{},
         %Occurrence{projection: p},
         {event, evidence, revision}
       ) do
    facts = Enum.filter(evidence["facts"], &(&1["id"] == p["fact"]))
    {event, %{evidence | "facts" => facts}, revision}
  end

  defp refresh_support(_, _, original), do: original

  defp actions(%{actions: actions}), do: actions

  defp actions(c) do
    NotificationDecision.evaluate(c.project, c.active, c.evidence["facts"], c.available)
    |> Jason.encode!()
    |> Jason.decode!()
  end

  defp stage_locked(c) do
    boundary = c.evidence["boundary"] || %{}
    if c.live, do: NotificationMisses.close(c)

    if c.kind != "monitoring" do
      Repo.cached_query!("DELETE FROM notification_projection_issues WHERE event_id=$1", [
        Ecto.UUID.dump!(c.id)
      ])
    else
      Repo.cached_query!(
        "DELETE FROM notification_projection_issues WHERE event_id=$1 AND fact=ANY($2)",
        [Ecto.UUID.dump!(c.id), Enum.map(c.evidence["facts"], & &1["id"])]
      )
    end

    cond do
      c.terminal ->
        recoveries(c, "resolved")

      c.kind == "condition" and c.done ->
        []

      boundary["kind"] == "flapping_recovery" ->
        if c.done, do: [], else: recoveries(c, "flapping_recovery")

      c.evidence["outcome"] == "deferred" ->
        []

      true ->
        closed =
          cond do
            c.kind == "condition" -> recoveries(c, "resolved")
            MapSet.size(c.restored) > 0 -> recoveries(c, "monitoring_restored")
            true -> []
          end

        c = if c.live, do: Map.put(c, :actions, actions(c)), else: c

        misses =
          if c.live and not c.done, do: NotificationMisses.track(c, c.actions), else: MapSet.new()

        candidates =
          for {p, target} <- openings(c),
              [p["fact"], p["recipient"]] not in misses,
              [p["fact"], "*"] not in misses,
              do: {p, target}

        direct =
          if c.live and c.kind == "monitoring",
            do: Mondek.MonitoringQualification.reserve_page(c, candidates),
            else: stage_candidates(c, candidates)

        Enum.reject(closed ++ direct, &is_nil/1) |> Enum.uniq_by(& &1.id)
    end
  end

  defp stage_candidates(%{kind: "monitoring"} = c, candidates),
    do: Enum.map(candidates, &reserve(c, &1))

  defp stage_candidates(_, []), do: []

  defp stage_candidates(c, candidates) do
    claims = Mondek.NotificationSelection.claims(c.id)

    claims =
      if choices = c[:choices] do
        episode = owner_id(c)

        existing =
          Repo.all(
            from n in NotificationObligation,
              where:
                n.owner_kind == ^c.kind and n.owner_id == ^episode and n.purpose == "failure",
              order_by: n.id,
              lock: "FOR UPDATE",
              select: {n.destination_identity, n.evidence_key}
          )

        eligible =
          Enum.reject(candidates, fn {p, _} ->
            not Map.has_key?(claims, selection_key(p)) and
              ({p["endpoint"], p["key"]} in existing or legacy_attempt?(c, p) or covered?(c, p))
          end)

        Mondek.NotificationStagingWorker.reserve_choices!(c, episode, eligible, choices)
        Mondek.NotificationSelection.claims(c.id)
      else
        claims
      end

    for {p, _} = candidate <- candidates do
      case Map.get(claims, selection_key(p)) do
        nil ->
          reserve(c, candidate)

        :blocked ->
          nil

        selection ->
          Mondek.NotificationSelection.stage!(selection, p, fn -> reserve(c, candidate) end)
      end
    end
  end

  defp selection_key(p), do: {p["fact"], p["recipient"], p["destination"]}

  # A cancelled denial can make more of the frozen event visible. Attach
  # those outputs under the same guards as admission. Replaying a previous
  # event must never retire today's cycles, even if its fingerprint recurs.
  defp with_restored_support(%{kind: "condition", done: false, terminal: false} = c) do
    case Repo.cached_query!(
           "SELECT cycles,members FROM notification_condition_heads WHERE owner_id=$1 AND event_id=$2",
           [Ecto.UUID.dump!(c.owner), Ecto.UUID.dump!(c.id)]
         ).rows do
      [] ->
        %{c | done: true}

      [[cycles, members]] ->
        actions = actions(c)

        {updated, support} =
          Enum.reduce(actions, {cycles, members}, fn a, {ids, outputs} = acc ->
            recipient = a["recipient"]

            if is_nil(c.row) or c.row.projection["recipient"] == recipient do
              joined = Enum.uniq(Map.get(outputs, recipient, []) ++ a["gate_supporter_ids"])
              {Map.put_new(ids, recipient, c.id), Map.put(outputs, recipient, joined)}
            else
              acc
            end
          end)

        {updated, support} = retire_recovered(c, actions, updated, support)

        if support != members do
          Repo.cached_query!(
            "UPDATE notification_condition_heads SET cycles=$2,members=$3 WHERE owner_id=$1",
            [Ecto.UUID.dump!(c.owner), updated, support]
          )
        end

        %{c | evidence: Map.put(c.evidence, "cycles", updated)} |> Map.put(:actions, actions)
    end
  end

  defp with_restored_support(c), do: c

  # A denial can arrive after the last visible recovery and before the
  # next sample. Never infer health from the denial itself. Only retire a
  # hidden cycle here when an attempted contribution actually ended.
  defp retire_recovered(%{row: nil} = c, actions, cycles, members) do
    hidden = Map.keys(cycles) -- Enum.uniq(Enum.map(actions, & &1["recipient"]))

    ended =
      if hidden == [] do
        []
      else
        for [recipient, _, cycle, _] <- resolved_support(c, hidden),
            cycles[recipient] == cycle,
            do: recipient
      end

    {Map.drop(cycles, ended), Map.drop(members, ended)}
  end

  defp retire_recovered(_, _, cycles, members), do: {cycles, members}

  # Compare original incident identities, not stream IDs alone. An output
  # may already have failed again when the earlier recovery is staged.
  defp resolved_support(c, recipients) do
    Repo.cached_query!(
      """
      WITH attempted AS MATERIALIZED (
        SELECT o.id,n.recipient,n.destination_identity,o.projection->>'cycle' AS cycle,
          o.projection->>'fact' AS fact,(o.projection->>'event')::uuid AS event_id,
          o.projection#>'{manifest,supporter_ids}' AS ids
        FROM notification_obligations n JOIN occurrences o ON o.obligation_id=n.id
        WHERE n.owner_kind='condition' AND n.owner_id=$1 AND n.purpose='failure'
          AND n.recipient=ANY($2) AND o.projection IS NOT NULL
          AND EXISTS(SELECT FROM attempts WHERE occurrence_id=o.id)
      ), disclosed AS MATERIALIZED (
        SELECT a.id,jsonb_array_elements_text(a.ids) AS output FROM attempted a
      ), evidence AS MATERIALIZED (
        SELECT a.id,a.recipient,a.destination_identity,a.cycle,
          s->>'id' AS output,(s->>'incident_id')::uuid AS incident
        FROM attempted a JOIN notification_decision_work w USING(event_id)
        CROSS JOIN LATERAL jsonb_array_elements(w.evidence->'facts') f
        CROSS JOIN LATERAL jsonb_array_elements(f->'supporters') s
        WHERE f->>'id'=a.fact
      )
      SELECT DISTINCT e.recipient,e.destination_identity,e.cycle,e.output
      FROM evidence e JOIN disclosed d USING(id,output)
      JOIN incidents i ON i.id=e.incident
      WHERE i.condition_incident_id=$1 AND i.status='closed'
      """,
      [Ecto.UUID.dump!(c.owner), recipients]
    ).rows
  end

  # Sustain can defer a boundary across a policy edit. Its targets come
  # from the earlier policy. Only today's material failure uses today's
  # route. Intersect both sets with current disclosure and endpoint identity.
  defp openings(%{evidence: %{"boundary" => %{"deferred_event_id" => event} = b}} = c)
       when is_binary(event) do
    old =
      case Repo.cached_query!(
             "SELECT policy_revision FROM notification_decision_work WHERE event_id=$1 AND owner_id=$2 AND kind='individual' AND evidence->>'outcome'='deferred'",
             [Ecto.UUID.dump!(event), Ecto.UUID.dump!(c.owner)]
           ).rows do
        [[revision]] ->
          {pinned, project} = NotificationPolicy.compiled!(revision)

          available =
            for {id, key} <- pinned.endpoints,
                c.current && c.current.endpoints[id] == key && c.endpoints[id] == key,
                into: MapSet.new(),
                do: id

          original = %{
            c
            | revision: revision,
              pinned: pinned,
              project: project,
              available: available
          }

          # Only the qualifying observation supplies a sustained severity
          # and its source timing. Resolve both under the boundary policy,
          # discarding any actions cached for today's material failure.
          routed(Map.delete(original, :actions))

        [] ->
          []
      end

    fresh = if b["kind"] in ~w(firing update), do: routed(c), else: []
    key = fn {_, a, id} -> {a["recipient"], id} end
    original = MapSet.new(old, key)
    new = MapSet.new(fresh, key)

    retained =
      for {context, a, id} = item <- old do
        if key.(item) in new,
          do: opening(context, a, id),
          else:
            opening(
              boundary_kind(context, "flapping_" <> b["flap_event"], b["flap_event"]),
              a,
              id
            )
      end

    retained ++
      for {context, a, id} = item <- fresh,
          key.(item) not in original,
          do:
            opening(
              boundary_kind(context, b["kind"], if(b["flap_event"] == "started", do: "active")),
              a,
              id
            )
  end

  defp openings(c), do: Enum.map(routed(c), fn {context, a, id} -> opening(context, a, id) end)

  defp boundary_kind(c, kind, event) do
    put_in(
      c,
      [:evidence, "boundary"],
      Map.merge(c.evidence["boundary"], %{"kind" => kind, "flap_event" => event})
    )
  end

  defp routed(c) do
    for action <- actions(c),
        action["status"] == "direct",
        destination <- action["destinations"],
        do: {c, action, destination}
  end

  defp owner_id(%{kind: "individual", evidence: evidence}), do: evidence["incident_id"]
  defp owner_id(c), do: c.owner

  defp opening(c, a, name) do
    target = NotificationDelivery.named_target(name)
    endpoint = NotificationOwnership.key(target)
    boundary = c.evidence["boundary"] || %{}
    purpose = boundary["kind"] || c.evidence["purpose"]
    fact = a["fact_id"]
    level = a["preference"]["urgency"]
    episode = boundary["episode_id"]

    cycle = get_in(c.evidence, ["cycles", a["recipient"]])

    key =
      case c.kind do
        "condition" -> Enum.join(Enum.reject([fact, level, cycle], &is_nil/1), "/")
        "monitoring" -> fact
        "individual" -> fact
      end

    evidence =
      if episode && boundary["flap_event"] == "active" && pending_start?(c, episode, endpoint) do
        put_in(c.evidence, ["boundary", "flap_event"], "started")
      else
        c.evidence
      end

    case NotificationProjection.project(evidence, a) do
      {:ok, body, manifest} ->
        p = %{
          "event" => c.id,
          "cycle" => cycle,
          "revision" => c.revision,
          "fact" => fact,
          "key" => key,
          "owner_kind" => c.kind,
          "recipient" => a["recipient"],
          "endpoint" => endpoint,
          "destination" => name,
          "purpose" => "failure",
          "boundary" => purpose,
          "episode" => episode,
          "manifest" => manifest,
          "body" => body,
          "delivery_class" => if(level == "immediate", do: "immediate", else: "routine"),
          "protected" => a["protected"],
          "exact_case_eligible" => a["exact_case_eligible"]
        }

        p =
          if c.kind == "individual" && a["batch"] && a["batch"]["host"] do
            Map.put(p, "batch", a["batch"])
          else
            p
          end

        {p, target}

      {:error, reason} ->
        Repo.cached_query!(
          """
          INSERT INTO notification_projection_issues(event_id,recipient,fact,destination,reason)
          VALUES ($1,$2,$3,$4,$5) ON CONFLICT(event_id,recipient,fact,destination)
          DO UPDATE SET reason=excluded.reason
          """,
          [Ecto.UUID.dump!(c.id), a["recipient"], fact, name, to_string(reason)]
        )

        nil
    end
  end

  defp latest(query) do
    from o in query, order_by: [desc: o.message_version], limit: 1
  end

  defp reserve(c, {p, target}) do
    id = owner_id(c)

    prior =
      Repo.one(
        from o in Occurrence,
          join: n in NotificationObligation,
          on: n.id == o.obligation_id,
          where:
            n.owner_kind == ^c.kind and n.owner_id == ^id and
              n.destination_identity == ^p["endpoint"] and n.evidence_key == ^p["key"] and
              n.purpose == ^p["purpose"],
          order_by: [desc: o.message_version],
          limit: 1
      )

    cond do
      prior ->
        if prior.projection && prior.projection["recipient"] == p["recipient"], do: prior

      p["purpose"] == "failure" and legacy_attempt?(c, p) ->
        nil

      covered?(c, p) ->
        nil

      true ->
        row = insert(c, p, target, nil)

        CorrelationDelivery.epoch!(
          row.id,
          Application.get_env(:mondek, :notification_max_attempts, 100)
        )

        row
    end
  end

  # An attempted legacy delivery (including an ambiguous or exact-case
  # attempt) retains both retry ownership and the eventual legacy closure.
  # Never turn the same native fact into a fresh named delivery credit.
  defp legacy_attempt?(%{legacy_attempt: attempted}, _), do: attempted

  defp legacy_attempt?(%{kind: "individual", row: %Occurrence{id: id}}, _) do
    MapSet.member?(Mondek.NotificationCollectionChecks.legacy_attempts([id]), id)
  end

  defp legacy_attempt?(c, p) do
    owner = owner_id(c)

    query =
      from o in Occurrence,
        join: n in NotificationObligation,
        on: n.id == o.obligation_id,
        where:
          is_nil(o.projection) and n.owner_kind == ^c.kind and n.owner_id == ^owner and
            (n.destination_identity == ^p["endpoint"] or
               fragment(
                 """
                 EXISTS(SELECT FROM notification_endpoint_aliases x JOIN notification_endpoint_aliases y USING(identity)
                   WHERE x.destination_identity=? AND y.destination_identity=?)
                 """,
                 n.destination_identity,
                 ^p["endpoint"]
               ))

    query =
      case c.kind do
        "condition" ->
          from [o, _] in query,
            where: o.condition_fact_id == ^p["fact"] or o.covered_warn_fact_id == ^p["fact"]

        "individual" ->
          from [o, _] in query,
            where:
              o.attention_revision == ^c.evidence["revision"] and
                o.kind not in ["resolved", "flapping_recovery"]

        "monitoring" ->
          from [o, _] in query,
            where:
              fragment(
                "EXISTS(SELECT FROM monitoring_notice_members WHERE occurrence_id=? AND gap_id=?)",
                o.id,
                ^Ecto.UUID.dump!(p["fact"])
              )
      end

    Repo.all(from [o, _] in query, select: o.id)
    |> Enum.any?(&NotificationObligation.attempted?/1)
  end

  defp pending_start?(c, episode, endpoint) do
    id = owner_id(c)

    rows =
      Repo.all(
        from o in Occurrence,
          where:
            o.incident_id == ^id and
              fragment("?->>'episode'=?", o.projection, ^episode) and
              fragment("?->>'endpoint'=?", o.projection, ^endpoint) and
              fragment("? #>> '{manifest,flap_event}'='started'", o.projection),
          select: o.status
      )

    rows != [] and "delivered" not in rows
  end

  defp covered?(%{kind: "individual"} = c, %{"purpose" => "failure", "episode" => episode} = p)
       when is_binary(episode) do
    boundary = c.evidence["boundary"]

    if boundary["flap_mode"] == "suppress_repeats" and boundary["flap_event"] == "active" do
      id = owner_id(c)

      # A late receipt may raise the severity ceiling. It must not restore
      # impact coverage from an older revision or settle a pending start.
      receipt =
        Repo.one(
          from o in Occurrence,
            join: a in Attempt,
            on: a.occurrence_id == o.id and a.status == "accepted",
            where:
              o.incident_id == ^id and
                fragment("?->>'purpose'='failure'", o.projection) and
                fragment("?->>'episode'=?", o.projection, ^episode) and
                fragment("?->>'recipient'=?", o.projection, ^p["recipient"]) and
                fragment("?->>'endpoint'=?", o.projection, ^p["endpoint"]),
            order_by: [desc: o.attention_revision, desc: o.message_version, desc: o.id],
            limit: 1,
            select:
              {fragment("bool_or(? #>> '{body,health}'='CRIT') OVER ()", o.projection),
               fragment("? #> '{body,impacts}'", o.projection)}
        )

      case receipt do
        nil ->
          false

        {critical, impacts} ->
          state = %{
            "highest" => if(critical, do: "CRIT", else: "WARN"),
            "impacts" => Enum.map(impacts, & &1["key"])
          }

          Mondek.NotificationEligibility.repeat?(state, p["body"]["health"], p["body"]["impacts"])
      end
    else
      false
    end
  end

  defp covered?(_, _), do: false

  @doc false
  def build(c, p, target, prior) do
    id = Ecto.UUID.generate()

    kind =
      case p["purpose"] do
        "closure" ->
          "resolved"

        "temporary_recovery" ->
          "flapping_recovery"

        _ ->
          if p["boundary"] in ~w(update flapping_started flapping_ended),
            do: p["boundary"],
            else: "firing"
      end

    %Occurrence{
      id: id,
      projection: p,
      destination: target.destination,
      payload: Map.put(target.payload, "occurrence_id", id),
      kind: kind,
      inserted_at: c.at,
      attention_revision: c.evidence["revision"] || 1,
      incident_id: if(c.kind == "individual", do: owner_id(c)),
      condition_incident_id: if(c.kind == "condition", do: c.owner),
      condition_fact_id: if(c.kind == "condition" and p["purpose"] == "failure", do: p["fact"]),
      monitoring_incident_id: if(c.kind == "monitoring", do: c.owner),
      obligation_id: prior && prior.obligation_id,
      message_version: if(prior, do: prior.message_version + 1, else: 1),
      transport_expires_at: prior && prior.transport_expires_at
    }
  end

  defp insert(c, p, target, prior) do
    row = Repo.insert!(build(c, p, target, prior))

    if is_nil(prior) and c.live and (c.kind != "monitoring" or is_binary(p["released_by"])) and
         (p["revision"] == c.revision or NotificationPolicy.live?(p["revision"])) do
      job = Mondek.RoutedNotificationWorker.enqueue!(row)
      # Only admit new members under the active revision. Delayed staging
      # and recoveries still owe delivery to the original destination.
      if p["batch"] && p["revision"] == c.current.revision,
        do: Mondek.NotificationCollection.stage!(row, job)
    end

    if c.kind == "monitoring" and p["purpose"] == "failure",
      do: Mondek.MonitoringMembership.link!(row.id, [p["fact"]])

    row
  end

  defp attempted(c) do
    id = owner_id(c)

    query =
      from o in Occurrence,
        join: n in NotificationObligation,
        on: o.obligation_id == n.id,
        where:
          n.owner_kind == ^c.kind and n.owner_id == ^id and n.purpose == "failure" and
            not is_nil(o.projection),
        where: fragment("EXISTS (SELECT FROM attempts WHERE occurrence_id=?)", o.id),
        order_by: [desc: o.inserted_at, desc: o.id]

    Repo.all(ended_scope(query, c))
  end

  defp ended_scope(query, %{kind: "monitoring"} = c),
    do: from([o, n] in query, where: n.evidence_key in ^MapSet.to_list(c.restored))

  defp ended_scope(query, %{kind: "condition", terminal: false} = c) do
    cycles = c.evidence["cycles"] || %{}

    from [o, n] in query,
      where:
        fragment(
          "?->>'cycle' IS NOT NULL AND ?->>'cycle' IS DISTINCT FROM (?::jsonb ->> ?)",
          o.projection,
          o.projection,
          ^cycles,
          n.recipient
        )
  end

  defp ended_scope(query, _), do: query

  defp cycle_ended?(%{kind: "condition"} = c, p) do
    not is_nil(p["cycle"]) and get_in(c.evidence, ["cycles", p["recipient"]]) != p["cycle"]
  end

  defp cycle_ended?(_, _), do: false

  defp recoveries(c, reason) do
    temporary = reason == "flapping_recovery"

    unless temporary do
      # There is no qualification worker to revisit obsolete openings.
      # Their admitted attempts still witness the receiver's terminal debt.
      id = owner_id(c)

      obsolete =
        from o in Occurrence,
          join: n in NotificationObligation,
          on: n.id == o.obligation_id,
          where:
            n.owner_kind == ^c.kind and n.owner_id == ^id and not is_nil(o.projection) and
              n.purpose in ["failure", "temporary_recovery"] and
              o.status in ["pending", "retrying", "exhausted", "delivering"]

      Repo.update_all(ended_scope(obsolete, c), set: [status: "superseded"])
    end

    groups =
      attempted(c)
      |> Enum.filter(fn _ ->
        not temporary or c.evidence["boundary"]["flap_mode"] == "observe"
      end)
      |> Enum.group_by(fn o ->
        {o.projection["recipient"], o.projection["endpoint"],
         if(c.kind == "monitoring", do: o.projection["fact"], else: o.projection["cycle"])}
      end)

    resolved =
      if c.kind == "condition" and not c.terminal and map_size(groups) > 0 do
        recipients = groups |> Map.keys() |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

        resolved_support(c, recipients)
        |> Enum.group_by(fn [r, endpoint, cycle, _] -> {r, endpoint, cycle} end, &List.last/1)
      end

    monitoring = c.kind == "monitoring" and c.live

    restored =
      if monitoring do
        Repo.all(
          from i in Mondek.MonitoringInterruption,
            where: i.gap_id in ^MapSet.to_list(c.restored) and not is_nil(i.evidence),
            select: i.gap_id
        )
        |> MapSet.new()
      end

    rows =
      for {scope, [o | _] = versions} <- Enum.sort(groups),
          ids = if(resolved, do: Map.get(resolved, scope, []), else: :all),
          ids != [] do
        p = o.projection

        reason =
          cond do
            monitoring -> if p["fact"] in restored, do: "monitoring_restored", else: "withdrawal"
            c.kind == "monitoring" -> Mondek.MonitoringMembership.terminal_kind(p["fact"])
            true -> reason
          end

        key =
          cond do
            temporary -> c.id
            c.kind == "monitoring" -> p["fact"]
            p["cycle"] -> "closure/" <> p["cycle"]
            true -> "closure"
          end

        terminal =
          Map.merge(p, %{
            "key" => key,
            "purpose" => if(temporary, do: "temporary_recovery", else: "closure"),
            "boundary" => reason,
            "origins" => Enum.map(versions, & &1.id),
            "resolved_ids" => if(ids != :all, do: ids),
            "incident" => o.incident_id,
            "temporary_revision" => c.evidence["revision"],
            "stage_event" => c.id,
            "delivery_class" =>
              if(Enum.any?(versions, &(&1.projection["delivery_class"] == "immediate")),
                do: "immediate",
                else: "routine"
              ),
            "exact_case_eligible" => false
          })

        terminal = Mondek.NotificationBurstOrigins.inherit(terminal, versions)

        target = %{
          payload: Map.take(o.payload, ~w(webhook_delivery email)),
          destination: o.destination
        }

        candidate =
          case render_recovery(
                 c,
                 terminal,
                 Enum.sort_by(versions, & &1.id) |> Enum.map(& &1.projection)
               ) do
            {:ok, payload, manifest} -> %{terminal | "manifest" => manifest, "body" => payload}
            _ -> %{terminal | "body" => nil}
          end

        {candidate, target}
      end

    if monitoring do
      rows
      |> Enum.group_by(fn {p, _} -> is_binary(p["released_by"]) end)
      |> Enum.flat_map(fn
        {false, grouped} -> Mondek.MonitoringQualification.reserve_page(c, grouped)
        {true, released} -> reserve_recoveries(c, released)
      end)
    else
      reserve_recoveries(c, rows)
    end
  end

  defp reserve_recoveries(c, rows) do
    for {candidate, target} <- rows do
      row = reserve(c, {candidate, target})

      if row && is_nil(candidate["body"]) && row.status == "pending" do
        block(row, c.at)
        Repo.reload!(row)
      else
        row
      end
    end
  end

  defp render_recovery(c, p) do
    originals =
      Repo.all(
        from o in Occurrence, where: o.id in ^p["origins"], order_by: o.id, select: o.projection
      )

    render_recovery(c, p, originals)
  end

  defp render_recovery(c, p, originals) do
    if length(originals) != length(p["origins"]), do: Repo.rollback(:missing_provenance)

    NotificationProjection.recovery(
      Enum.map(originals, & &1["manifest"]),
      c.active,
      p["recipient"],
      c.denied,
      p["boundary"],
      if(p["resolved_ids"], do: MapSet.new(p["resolved_ids"]), else: :all)
    )
  end

  defp permitted(c, p) do
    name = p["destination"]

    MapSet.member?(c.available, name) && c.active.endpoints[name] == p["recipient"] &&
      NotificationPolicy.native_identity(name, c.pinned.endpoints[name]) == p["endpoint"]
  end

  defp temporary_current?(p) do
    case Repo.get(Mondek.Incident, p["incident"]) do
      %Mondek.Incident{status: "open"} = incident ->
        incident.attention_revision == p["temporary_revision"] and
          Mondek.Incident.provisional_recovery?(incident)

      _ ->
        false
    end
  end

  defp candidate(c) do
    o = c.row
    p = o.projection
    failure = p["purpose"] == "failure"

    cond do
      p["purpose"] == "temporary_recovery" and (c.terminal or not temporary_current?(p)) ->
        :ended

      failure and
          (c.terminal or p["fact"] in c.restored or cycle_ended?(c, p) or
             (c.kind == "condition" and
                not Enum.any?(c.evidence["facts"], &(&1["id"] == p["fact"])))) ->
        :ended

      failure and legacy_attempt?(c, p) ->
        :ended

      not permitted(c, p) ->
        :blocked

      not NotificationDelivery.enabled?() ->
        :held

      not failure ->
        case render_recovery(c, p) do
          {:ok, body, manifest} -> {:ok, %{p | "body" => body, "manifest" => manifest}}
          _ -> :blocked
        end

      c.done ->
        :ended

      true ->
        case Map.get(c, :prepared_failure) do
          {evidence, available} when evidence === c.evidence and available === c.available ->
            {:ok, p}

          _ ->
            project_failure(c)
        end
    end
  end

  # Speculate only on a pure projection for this one call. The caller locks
  # and verifies the revision pointer, stored projection and all live inputs.
  @doc false
  def prepare_failure(row, evidence, project, active, available) do
    c = %{
      row: row,
      kind: "individual",
      evidence: evidence,
      project: project,
      active: active,
      available: available
    }

    if project_failure(c) === {:ok, row.projection}, do: {evidence, available}
  end

  defp project_failure(c) do
    o = c.row
    p = o.projection

    action =
      Enum.find(
        actions(c),
        &(&1["recipient"] == p["recipient"] and &1["fact_id"] == p["fact"])
      )

    cond do
      is_nil(action) ->
        :blocked

      action["status"] == "held" ->
        :held

      c.kind == "condition" and action["preference"]["urgency"] != p["body"]["urgency"] ->
        :held

      p["destination"] not in action["destinations"] ->
        :blocked

      # A control can hold one contributor without changing the event.
      # The live action above proves unheld support at this urgency and
      # endpoint. Reuse attempted bytes only with full disclosure rights.
      c.kind == "condition" and c.id == p["event"] and
        NotificationObligation.attempted?(o.id) and
          NotificationProjection.permitted?(p["manifest"], c.active, p["recipient"], c.denied) ->
        {:ok, p}

      true ->
        evidence =
          put_in(
            c.evidence,
            ["boundary"],
            Map.merge(c.evidence["boundary"], %{
              "kind" => p["boundary"],
              "flap_event" => p["manifest"]["flap_event"]
            })
          )

        p = %{
          p
          | "protected" => action["protected"],
            "exact_case_eligible" => action["exact_case_eligible"]
        }

        case NotificationProjection.project(evidence, action) do
          {:ok, body, manifest} ->
            updated = %{p | "body" => body, "manifest" => manifest}

            if updated != o.projection and c.kind == "condition",
              do: {:ok, %{updated | "event" => c.id, "revision" => c.revision}},
              else: {:ok, updated}

          _ ->
            :blocked
        end
    end
  end

  defp accepted?(o) do
    Repo.exists?(
      from a in Attempt,
        join: m in Occurrence,
        on: m.id == a.occurrence_id,
        where: m.obligation_id == ^o.obligation_id and a.status == "accepted"
    )
  end

  defp block(o, at) do
    if is_nil(o.transport_expires_at),
      do:
        Monitoring.change(o, %{transport_expires_at: NotificationDelivery.transport_deadline(at)})

    :blocked
  end

  # A hold cannot preserve an obsolete grant. Collection and direct admission
  # must decide disclosure identically, even when delivery is paused.
  defp eligible_candidate(c) do
    case candidate(c) do
      :held ->
        p = c.row.projection

        if NotificationProjection.permitted?(p["manifest"], c.active, p["recipient"], c.denied),
          do: :held,
          else: :blocked

      other ->
        other
    end
  end

  @doc false
  def collection_check(id), do: message(id, &collection_decision/1)

  @doc false
  def collection_decision(c) do
    o = c.row

    result =
      cond do
        o.status == "expired" ->
          :expired

        o.status != "pending" and
            not (Map.get(c, :burst_retry, false) and o.status == "delivering") ->
          :ended

        NotificationDelivery.expired?(o, c.at) ->
          :expired

        true ->
          eligible_candidate(c)
      end

    %{result: result, gates: c.gates, row: o, at: c.at}
  end

  defp admission(%{row: %{collection_revision: revision}}) when not is_nil(revision), do: :busy

  defp admission(c) do
    o = c.row

    cond do
      not NotificationObligation.current?(o) or o.status in ~w(superseded suppressed) ->
        :ended

      Mondek.NotificationBurstOrigins.busy?(o.projection) ->
        :busy

      o.status == "delivered" or accepted?(o) ->
        :delivered

      Mondek.NotificationBurstOrigins.pending_acceptance?(o) ->
        :busy

      (seconds = Mondek.NotificationBurstOrigins.wait(o)) > 0 ->
        {:wait, seconds}

      o.status == "expired" ->
        :expired

      o.status == "exhausted" ->
        :exhausted

      NotificationDelivery.expired?(o, c.at) ->
        Monitoring.change(o, %{status: "expired"})
        :expired

      true ->
        case eligible_candidate(c) do
          :blocked ->
            block(o, c.at)

          :held ->
            p = o.projection

            cond do
              o.transport_expires_at && permitted(c, p) && p["body"] &&
                  NotificationProjection.matches?(p["manifest"], p["body"]) ->
                Monitoring.change(o, %{transport_expires_at: nil})
                :held

              true ->
                :held
            end

          :ended ->
            Monitoring.change(o, %{status: "superseded"})
            :ended

          {:ok, p} ->
            cond do
              o.projection != p and
                NotificationObligation.attempted?(o.id) and not refresh_allowed?(c, p) ->
                block(o, c.at)

              o.status == "delivering" and in_flight?(o, c.at) ->
                :busy

              o.projection != p ->
                next =
                  if NotificationObligation.attempted?(o.id),
                    do: Map.put(p, "refresh_of", o.id),
                    else: p

                start(c, successor(c, next, nil))

              true ->
                start(c, o)
            end
        end
    end
  end

  defp refresh_allowed?(%{kind: "condition"} = c, %{"purpose" => "failure"} = p) do
    old = c.row.projection

    old["event"] != c.id and
      NotificationProjection.permitted?(old["manifest"], c.active, p["recipient"], c.denied)
  end

  defp refresh_allowed?(_, _), do: false

  # Match the native worker timeout. An abandoned admission keeps its
  # ambiguous receipt and debit. A late success still settles the obligation.
  defp in_flight?(o, at) do
    cutoff = DateTime.add(at, -Mondek.NotificationWorker.timeout(nil), :millisecond)

    Repo.exists?(
      from a in Attempt,
        where: a.occurrence_id == ^o.id and a.status == "started" and a.started_at > ^cutoff
    )
  end

  defp review_revisions(c) do
    owner =
      case c.native do
        {_, _} -> Repo.get!(Mondek.Incident, owner_id(c))
        native -> native
      end

    members =
      if c.kind == "condition" do
        Repo.all(
          from i in Mondek.Incident,
            where: i.condition_incident_id == ^c.owner and i.status == "open",
            order_by: i.id,
            select: {i.id, i.attention_revision, i.acknowledgement_revision}
        )
      end

    :crypto.hash(
      :sha256,
      :erlang.term_to_binary(
        {Map.take(owner, [:attention_revision, :acknowledgement_revision, :support_fingerprint]),
         members, c.denied},
        [:deterministic]
      )
    )
  end

  defp start(c, o) do
    p = o.projection
    body = NotificationProjection.body(p["body"])

    unless NotificationProjection.permitted?(p["manifest"], c.active, p["recipient"], c.denied) and
             NotificationProjection.matches?(p["manifest"], body),
           do: Repo.rollback(:unsafe_projection)

    if Repo.exists?(
         from r in Mondek.CorrelationReservation,
           where: r.occurrence_id == ^o.id and r.status == "reserved"
       ),
       do: Repo.rollback(:reserved)

    case CorrelationDelivery.spend_native!(o) do
      :exhausted ->
        Monitoring.change(o, %{status: "exhausted"})
        :exhausted

      :ok ->
        attempt = Repo.insert!(%Attempt{occurrence_id: o.id, status: "started", started_at: c.at})
        row = Monitoring.change(o, %{status: "delivering", transport_expires_at: nil})
        {row, attempt, body}
    end
  end

  defp preview(c) do
    o = c.row
    credit = Repo.get(CorrelationCredit, o.id)

    unless is_nil(o.collection_revision) && credit && credit.spent < credit.limit &&
             NotificationObligation.current?(o) &&
             o.transport_expires_at && !NotificationDelivery.expired?(o, c.at) &&
             o.status in ~w(delivering retrying) && !accepted?(o),
           do: Repo.rollback(:not_replaceable)

    case candidate(c) do
      {:ok, p} when p != o.projection ->
        claim =
          {o.id, credit.spent, c.current.revision, review_revisions(c),
           p["manifest"]["manifest_sha256"] || p["manifest"]["body_sha256"],
           o.transport_expires_at}

        %{
          claim: claim,
          token: Phoenix.Token.sign(MondekWeb.Endpoint, "recipient-replacement", claim),
          candidate: p,
          warning: "The earlier attempt may have arrived. Both versions may be received."
        }

      _ ->
        Repo.rollback(:not_replaceable)
    end
  end

  defp successor(c, p, actor) do
    o = c.row
    Monitoring.change(o, %{status: "superseded"})
    fresh = insert(c, Map.put(p, "reviewer", actor), o, o)

    {1, _} =
      Repo.update_all(from(cr in CorrelationCredit, where: cr.occurrence_id == ^o.id),
        set: [occurrence_id: fresh.id]
      )

    fresh
  end

  def finish(attempt_id, result) when result in [:accepted, :failed] do
    attempt = Repo.get!(Attempt, attempt_id)

    message(attempt.occurrence_id, fn c ->
      if Repo.exists?(
           from m in "notification_burst_links",
             where: m.attempt_id == ^Ecto.UUID.dump!(attempt_id)
         ),
         do: Repo.rollback(:burst_receipt_required)

      if Repo.exists?(
           from m in "notification_envelope_members",
             where: m.attempt_id == ^Ecto.UUID.dump!(attempt_id)
         ),
         do: Repo.rollback(:envelope_receipt_required)

      finish_locked(c, attempt_id, result)
    end)
  end

  defp finish_locked(c, attempt_id, result) do
    a = Repo.get!(Attempt, attempt_id)

    if a.status == "started" do
      success = result == :accepted

      Monitoring.change(a, %{
        status: if(success, do: "accepted", else: "failed_or_ambiguous"),
        finished_at: c.at
      })

      current =
        Repo.one!(latest(from o in Occurrence, where: o.obligation_id == ^c.row.obligation_id))

      cond do
        # Staging a closure can retire the last opening before its admitted
        # transport returns. Record the late receipt without reopening work.
        success and current.status not in ~w(expired delivered) ->
          Monitoring.change(current, %{status: "delivered", delivered_at: c.at})

        current.id == c.row.id and current.status == "delivering" and
            not Repo.exists?(
              from newer in Attempt,
                where:
                  newer.occurrence_id == ^a.occurrence_id and newer.started_at > ^a.started_at
            ) ->
          if current.projection["batch"] && accepted?(current) do
            Monitoring.change(current, %{status: "delivered", delivered_at: c.at})
          else
            Monitoring.change(current, %{status: "retrying"})
          end

        true ->
          :recorded
      end
    end

    :ok
  end

  def issues do
    rendering =
      for [event, recipient, fact, destination, reason] <-
            Repo.query!(
              "SELECT event_id::text,recipient,fact,destination,reason FROM notification_projection_issues ORDER BY event_id,recipient,fact,destination"
            ).rows do
        %{
          id: event,
          recipient: recipient,
          fact: fact,
          destination: destination,
          reason: reason,
          status: "blocked",
          deadline: nil
        }
      end

    Mondek.NotificationAdoption.issues() ++
      rendering ++
      Repo.all(
        from o in Occurrence,
          where:
            not is_nil(o.projection) and
              (o.status == "exhausted" or
                 (not is_nil(o.transport_expires_at) and
                    o.status in ~w(pending retrying delivering expired))),
          order_by: o.id,
          select: %{
            id: o.id,
            status: o.status,
            deadline: o.transport_expires_at,
            recipient: fragment("?->>'recipient'", o.projection),
            destination: fragment("?->>'destination'", o.projection),
            fact: fragment("?->>'fact'", o.projection)
          }
      )
  end
end
