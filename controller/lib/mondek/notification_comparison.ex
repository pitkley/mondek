# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationComparison do
  @moduledoc """
  Durable comparison only. The scheduler transaction never locks a native
  owner. Its short lease identifies one Oban job and repairs abandoned work.
  Comparison never admits a delivery, calls a receiver or allocates credit.
  """
  use Oban.Worker, queue: :notification_comparisons, max_attempts: 5

  alias Mondek.{
    Correlations,
    Maintenance,
    NotificationActivation,
    NotificationDecision,
    NotificationDecisionControls,
    NotificationPolicy,
    NotificationProject,
    NotificationRestrictions,
    NotificationScheduler,
    Repo
  }

  @impl true
  def timeout(_), do: 60_000

  def tick do
    Repo.transaction(fn ->
      NotificationRestrictions.repair!()
      sweep()
      lease = Ecto.UUID.bingenerate()

      rows =
        Repo.query!(
          """
          WITH due AS (
            SELECT event_id FROM notification_decision_work
            WHERE due_at <= statement_timestamp()
              AND NOT EXISTS (SELECT FROM oban_jobs j WHERE j.id=notification_decision_work.job_id
                AND j.state IN ('available','scheduled','retryable','executing')
                AND j.worker='Mondek.NotificationComparison'
                AND j.args->>'lease'=notification_decision_work.lease::text)
            ORDER BY due_at,event_id
            LIMIT 64 FOR UPDATE SKIP LOCKED
          )
          UPDATE notification_decision_work w SET lease=$1, due_at=statement_timestamp()+interval '2 minutes'
          FROM due WHERE w.event_id=due.event_id RETURNING w.event_id::text,
            w.kind='monitoring' AND w.policy_choices IS NULL AND EXISTS(
              SELECT FROM oban_jobs j WHERE j.id=w.staging_job AND j.queue='monitoring_staging_immediate'
            )
          """,
          [lease]
        ).rows

      # The first full comparison also takes the loss lock. Give an
      # Immediate page one turn before competing for that same lock.
      jobs =
        for [id, urgent] <- rows do
          new(
            %{event_id: id, lease: Ecto.UUID.load!(lease)},
            if(urgent, do: [schedule_in: 1], else: [])
          )
        end

      if jobs != [] do
        inserted = Oban.insert_all(jobs)

        Repo.query!(
          """
          UPDATE notification_decision_work w SET job_id=j.id FROM oban_jobs j
          WHERE j.id=ANY($1::bigint[]) AND w.event_id=(j.args->>'event_id')::uuid
          """,
          [Enum.map(inserted, & &1.id)]
        )
      end

      length(jobs)
    end)
  rescue
    error in Postgrex.Error ->
      # Never wait for work while holding a signal. A worker can be waiting
      # for the recipient guard of a writer invalidating this same signal.
      if error.postgres[:code] == :lock_not_available,
        do: {:ok, 0},
        else: reraise(error, __STACKTRACE__)
  end

  # Cursor reset by a fresh edit. Keep the singleton activation writer free
  # of scans and avoid unbounded repair transactions after an outage.
  defp sweep do
    case Repo.query!("""
         SELECT kind,owner_id,cursor_id FROM notification_decision_signals
         ORDER BY inserted_at LIMIT 1 FOR UPDATE SKIP LOCKED
         """).rows do
      [] ->
        :ok

      [[kind, owner, cursor]] ->
        rows =
          Repo.query!(
            """
            WITH batch AS (
              SELECT event_id FROM notification_decision_work
              WHERE due_at IS NOT NULL AND lease IS NULL AND ($1='all' OR (kind,owner_id)=($1,$2))
                AND ($3::uuid IS NULL OR event_id>$3)
              ORDER BY event_id LIMIT 128 FOR UPDATE NOWAIT
            )
            UPDATE notification_decision_work w SET due_at=statement_timestamp(),
              dirty_at=statement_timestamp(),lease=NULL
            FROM batch WHERE w.event_id=batch.event_id AND w.due_at IS NOT NULL
            RETURNING w.event_id
            """,
            [kind, owner, cursor]
          ).rows

        if length(rows) == 128 do
          [last] = Enum.max(rows)

          Repo.query!(
            "UPDATE notification_decision_signals SET cursor_id=$3,inserted_at=clock_timestamp() WHERE kind=$1 AND owner_id=$2",
            [kind, owner, last]
          )
        else
          Repo.query!("DELETE FROM notification_decision_signals WHERE kind=$1 AND owner_id=$2", [
            kind,
            owner
          ])
        end
    end
  end

  @impl true
  def perform(%Oban.Job{args: %{"event_id" => id, "lease" => lease}}) do
    case Repo.transaction(fn ->
           NotificationActivation.lock!()
           compare(Ecto.UUID.dump!(id), Ecto.UUID.dump!(lease))
         end) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp compare(event, lease) do
    case Repo.query!(
           "SELECT kind,owner_id::text,policy_revision,evidence,policy_choices IS NULL FROM notification_decision_work WHERE event_id=$1 AND lease=$2",
           [event, lease]
         ).rows do
      [] ->
        :obsolete

      [[kind, owner, revision, evidence, first?]] ->
        pinned = NotificationPolicy.snapshot!(revision)
        checked = NotificationPolicy.active_revision!()
        project = NotificationProject.compile!(pinned.manifest)

        # Compute the original choice without consulting live evidence,
        # before taking the loss, native owner or recipient locks.
        choices = if first?, do: frozen_choices(kind, project, evidence)
        links = if kind == "monitoring", do: :whole_event, else: fact_links(event)

        current_snapshot =
          if revision == checked, do: pinned, else: NotificationPolicy.snapshot!(checked)

        current =
          cond do
            revision == checked -> project
            current_snapshot -> NotificationProject.compile!(current_snapshot.manifest)
            true -> nil
          end

        Maintenance.lock!(:shared)
        Correlations.lock!(:shared)
        context = NotificationDecisionControls.lock(kind, owner, evidence)

        case Repo.query!(
               "SELECT generation,signature FROM notification_decision_work WHERE event_id=$1 AND lease=$2 FOR UPDATE",
               [event, lease]
             ).rows do
          [] ->
            :obsolete

          [[generation, prior]] ->
            recipients = Map.keys(project.recipients)
            NotificationRestrictions.guard!(recipients)

            restrictions =
              Repo.query!(
                "SELECT scope,recipient FROM notification_restrictions WHERE recipient=ANY($1) AND status<>'cancelled'",
                [recipients]
              ).rows
              |> Enum.group_by(&hd/1, &List.last/1)

            at = NotificationScheduler.now()

            {facts, gates, done} =
              NotificationDecisionControls.evaluate(context, evidence, at, restrictions)

            actions =
              evaluate(
                kind,
                project,
                current,
                facts,
                available(pinned, current_snapshot)
              )

            actions = explain(actions, evidence, gates, done)

            signature =
              :crypto.hash(
                :sha256,
                :erlang.term_to_binary({checked, actions, gates, done}, [:deterministic])
              )

            due =
              unless done do
                deadlines =
                  for %{until: until} <- gates, until && DateTime.after?(until, at), do: until

                Enum.min([DateTime.add(at, 300) | deadlines], DateTime)
              end

            if signature != prior and NotificationPolicy.live?(revision) and
                 NotificationPolicy.live?(checked) do
              Mondek.NotificationStagingWorker.enqueue!(Ecto.UUID.load!(event))
            end

            if signature == prior and not first? do
              Repo.query!(
                "UPDATE notification_decision_work SET lease=NULL,job_id=NULL,due_at=$2,evaluated_at=$3 WHERE event_id=$1",
                [event, due, at]
              )
            else
              persist(
                event,
                links,
                choices,
                generation + 1,
                checked,
                evidence,
                pinned,
                actions,
                gates,
                at,
                due,
                signature
              )
            end
        end
    end
  end

  defp native_reason(%{"outcome" => "deferred"}), do: "deferred_flap_boundary"

  defp native_reason(%{"purpose" => reason})
       when reason in ~w(closure resolved recovery flapping_recovery flapping_started flapping_ended mixed_boundary),
       do: reason

  defp native_reason(_), do: nil

  defp frozen_choices(kind, project, evidence) do
    if reason = native_reason(evidence) do
      %{status: "not_compared", reason: reason, actions: []}
    else
      facts =
        Enum.map(evidence["facts"], fn fact ->
          Map.update!(fact, "supporters", fn supporters ->
            Enum.map(supporters, &Map.put(&1, "eligible", true))
          end)
        end)

      available = MapSet.new(Map.keys(project.endpoints))
      choices = evaluate(kind, project, project, facts, available)
      %{status: "compared", actions: compress(choices)}
    end
  end

  defp explain(actions, evidence, gates, done) do
    by_support = Map.new(gates, fn gate -> {{gate[:fact], gate[:supporter]}, gate.reason} end)
    native = native_reason(evidence)

    Enum.map(actions, fn action ->
      reason = Enum.find_value(action.gate_supporter_ids, &by_support[{action.fact_id, &1}])

      cond do
        native ->
          %{
            action
            | status: "not_compared",
              reason: native,
              destinations: [],
              intended_destinations: []
          }

        reason == "suppressed" ->
          %{action | status: "blocked", reason: reason}

        done or reason == "restored" ->
          %{action | status: "ended", reason: reason || "native_evidence_ended"}

        action.status == "held" && reason ->
          %{action | reason: reason}

        true ->
          action
      end
    end)
  end

  # Interruptions from one outage have the same scope. Resolve each distinct
  # set of eligibility and disclosure inputs once, retaining exact identities.
  defp evaluate("monitoring", project, current, facts, available) do
    facts
    |> Enum.group_by(&Map.delete(&1, "id"), & &1["id"])
    |> Enum.flat_map(fn {fact, ids} ->
      [first | _] = ids

      actions =
        NotificationDecision.evaluate(project, current, [Map.put(fact, "id", first)], available)

      for id <- ids, action <- actions, do: %{action | fact_id: id}
    end)
    |> Enum.sort_by(&{&1.fact_id, &1.recipient})
  end

  defp evaluate(_, project, current, facts, available),
    do: NotificationDecision.evaluate(project, current, facts, available)

  # Each native fact may have several legacy endpoint witnesses. Index them
  # once, instead of expanding a decision's entire JSON array per witness.
  defp fact_links(event) do
    rows =
      Repo.query!("SELECT native_id,id FROM notification_event_facts WHERE event_id=$1", [event]).rows

    Enum.group_by(rows, &hd/1, &List.last/1)
  end

  defp compress(actions) do
    actions
    |> Enum.group_by(&Map.drop(&1, [:gate_supporter_ids, :fact_id]), & &1.fact_id)
    |> Enum.map(fn
      {action, [id]} -> Map.put(action, :fact_id, id)
      {action, ids} -> Map.put(action, :fact_ids, ids)
    end)
    |> Enum.sort_by(&(&1[:fact_id] || hd(&1.fact_ids)))
  end

  defp expand(actions) do
    actions
    |> Enum.flat_map(fn
      %{"fact_ids" => ids} = action ->
        base = Map.delete(action, "fact_ids")
        Enum.map(ids, &Map.put(base, "fact_id", &1))

      action ->
        [action]
    end)
    |> Enum.sort_by(&{&1["fact_id"], &1["recipient"]})
  end

  # Monitoring interruptions share one scope. Group only after disclosure
  # filtering, preserving supporter, deadline and reason. A whole-row hold
  # can reuse the immutable IDs already stored on that decision's actions.
  defp compact_holds(gates, count) do
    {specific, common} = Enum.split_with(gates, &Map.has_key?(&1, :fact))

    grouped =
      specific
      |> Enum.group_by(&Map.delete(&1, :fact), & &1.fact)
      |> Enum.map(fn
        {gate, [id]} -> Map.put(gate, :fact, id)
        {gate, ids} when length(ids) == count -> Map.put(gate, :all_facts, true)
        {gate, ids} -> Map.put(gate, :fact_ids, ids)
      end)

    common ++ grouped
  end

  defp expand_holds(gates, actions) do
    Enum.flat_map(gates, fn
      %{"all_facts" => true} = gate ->
        base = Map.delete(gate, "all_facts")
        Enum.map(actions, &Map.put(base, "fact", &1["fact_id"]))

      %{"fact_ids" => ids} = gate ->
        base = Map.delete(gate, "fact_ids")
        Enum.map(ids, &Map.put(base, "fact", &1))

      gate ->
        [gate]
    end)
  end

  defp available(_, nil), do: MapSet.new()

  defp available(pinned, current) do
    case Application.get_env(:mondek, :notification_destinations) do
      file when is_map(file) ->
        endpoints = NotificationActivation.endpoint_identities(file)

        for {id, key} <- pinned.endpoints,
            endpoints[id] == key,
            current.endpoints[id] == key,
            into: MapSet.new(),
            do: id

      _ ->
        MapSet.new()
    end
  end

  defp persist(
         event,
         links,
         choices,
         generation,
         checked,
         evidence,
         pinned,
         actions,
         gates,
         at,
         due,
         signature
       ) do
    groups = Enum.group_by(actions, & &1.recipient)
    # Empty recipient is reserved for an operator-only diagnosis. It has no
    # delivery identity and never creates an intended action.
    considered = MapSet.new(actions, & &1.fact_id)

    missing =
      for fact <- evidence["facts"],
          fact["supporters"] != [],
          fact["id"] not in considered,
          do: %{fact: fact["id"], reason: "no_current_grant", until: nil}

    groups = if groups == %{} or missing != [], do: Map.put(groups, "", []), else: groups

    episodes = if is_map(links), do: for({"episode:" <> _, ids} <- links, id <- ids, do: id)

    rows =
      for {recipient, proposed} <- groups do
        allowed =
          for action <- proposed,
              supporter <- action.gate_supporter_ids,
              into: MapSet.new(),
              do: {action.fact_id, supporter}

        visible =
          Enum.filter(gates, fn
            %{fact: fact, supporter: supporter} -> {fact, supporter} in allowed
            _ -> true
          end)

        %{
          recipient: recipient,
          actions: compress(proposed),
          whole_event: links == :whole_event,
          links:
            cond do
              links == :whole_event ->
                # Every interruption has the same scope and recipient grants.
                # Controls change eligibility, never membership.
                true = recipient == "" or length(proposed) == length(evidence["facts"])
                []

              recipient == "" ->
                Enum.flat_map(links, &elem(&1, 1))

              true ->
                episodes ++ Enum.flat_map(proposed, &Map.get(links, &1.fact_id, []))
            end,
          gates:
            cond do
              recipient == "" -> missing ++ visible
              links == :whole_event -> compact_holds(visible, length(proposed))
              true -> visible
            end
        }
      end

    # Intentions are historical comparison evidence, never authority to send.
    # Store the selected endpoint even if closure won the first worker race.
    original = if choices, do: choices.actions, else: []

    intentions =
      for action <- original ++ actions, id <- action.destinations, uniq: true do
        %{recipient: action.recipient, endpoint: Map.fetch!(pinned.endpoints, id)}
      end

    Repo.query!("UPDATE notification_decisions SET active=false WHERE event_id=$1 AND active", [
      event
    ])

    Repo.query!(
      """
      WITH input AS MATERIALIZED (
        SELECT * FROM jsonb_to_recordset($6) AS x(recipient text,actions jsonb,gates jsonb,whole_event boolean,links bigint[])
      ), decisions AS (
        INSERT INTO notification_decisions(event_id,generation,recipient,checked_revision,actions,gates,next_due_at,evaluated_at,whole_event)
        SELECT $1,$2,x.recipient,$3,x.actions,x.gates,$4,$5,x.whole_event FROM input x
        RETURNING id,recipient
      )
      INSERT INTO notification_decision_fact_links(decision_id,fact_id)
      SELECT d.id,unnest(x.links) FROM decisions d JOIN input x USING(recipient)
      """,
      [event, generation, checked, due, at, rows]
    )

    if intentions != [] do
      Repo.query!(
        """
        INSERT INTO notification_intentions(event_id,recipient,endpoint,purpose)
        SELECT $1,x.recipient,x.endpoint,$2 FROM jsonb_to_recordset($3) AS x(recipient text,endpoint jsonb)
        ON CONFLICT DO NOTHING
        """,
        [event, evidence["purpose"], intentions]
      )
    end

    Repo.query!(
      "UPDATE notification_decision_work SET generation=$2,lease=NULL,job_id=NULL,due_at=$3,evaluated_at=$4,signature=$5, policy_choices=coalesce(policy_choices,$6) WHERE event_id=$1",
      [event, generation, due, at, signature, choices]
    )
  end

  @doc "Operator comparison of current projections with the original receiver outcomes."
  def report(id) do
    rows =
      Repo.query!(
        """
        SELECT w.policy_revision,d.checked_revision,d.generation,nullif(d.recipient,''),d.actions,d.gates,
               w.due_at,w.evaluated_at, CASE WHEN row_number() OVER (ORDER BY d.recipient)=1 THEN w.policy_choices END
        FROM notification_decision_work w JOIN notification_decisions d USING(event_id)
        WHERE event_id=$1 AND d.active ORDER BY d.recipient
        """,
        [Ecto.UUID.dump!(id)]
      ).rows

    proposed =
      for [selected, checked, generation, recipient, actions, gates, due, at, _] <- rows do
        actions = expand(actions)

        %{
          selected_revision: selected,
          checked_revision: checked,
          generation: generation,
          recipient: recipient,
          actions: actions,
          gates: expand_holds(gates, actions),
          next_due_at: due,
          evaluated_at: at
        }
      end

    legacy =
      Mondek.NotificationEvent.details(id)
      |> Enum.map(
        &Map.take(&1, ~w(native_id destination_id original_outcome reason occurrence_id status))
      )

    # Only the operator report reads the original choice. Recipient decision
    # rows contain exclusively the currently authorized projection.
    original =
      case rows do
        [first | _] ->
          if record = List.last(first), do: Map.update!(record, "actions", &expand/1)

        [] ->
          nil
      end

    # A missing pair is significant even if another recipient still has
    # access to this fact. Only operators can see revoked recipient IDs.
    current =
      for row <- proposed,
          action <- row.actions,
          into: MapSet.new(),
          do: {row.recipient, action["fact_id"]}

    blocked =
      for action <- (original && original["actions"]) || [],
          {action["recipient"], action["fact_id"]} not in current do
        %{
          "recipient" => action["recipient"],
          "fact_id" => action["fact_id"],
          "status" => "blocked",
          "reason" => "no_current_grant"
        }
      end

    %{legacy: legacy, comparison: proposed, policy_choices: original, blocked: blocked}
  end
end
