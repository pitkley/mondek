# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationOmission do
  @moduledoc """
  Internal choice timers. A scope pins the episode, severity and impacts.
  Its claims identify the native facts. Expiry makes only the original
  destination due. Qualification and admission still own permission.
  """
  alias Mondek.{NotificationDecisionControls, NotificationStagingWorker, Repo}
  require Repo

  # Fixture limits follow a baseline recipient and endpoint across edits.
  # The same action in a reassessment cannot consume a second reservation.
  @active_limit 64
  @minute_limit 16

  def limits, do: %{active: @active_limit, per_minute: @minute_limit}

  def capacity?(_, []), do: true

  def capacity?(scope, omissions) do
    true = Repo.in_transaction?()

    existing =
      Repo.cached_query!(
        "SELECT recipient,destination FROM notification_omissions WHERE scope_id=$1",
        [scope]
      ).rows

    keys =
      for o <- omissions,
          [o["recipient"], o["destination"]] not in existing,
          do: {o["recipient"], o["destination"]}

    # Acquire all locks in one order. Count in a subsequent statement so
    # READ COMMITTED observes the transaction that just released the lock.
    keys = Enum.sort(Enum.uniq(keys))

    locked =
      Enum.all?(keys, fn key ->
        Repo.cached_query!("SELECT pg_try_advisory_xact_lock(774031, hashtext($1))", [
          Jason.encode!(Tuple.to_list(key))
        ]).rows == [[true]]
      end)

    locked and
      Enum.all?(keys, fn {recipient, destination} ->
        [[allowed]] =
          Repo.cached_query!(
            """
            SELECT (SELECT count(*) FROM notification_omissions o
                 JOIN notification_choice_scopes s ON s.id=o.scope_id
                 WHERE o.recipient=$1 AND o.destination=$2 AND o.state='waiting' AND
                 ((s.kind='individual' AND EXISTS (SELECT FROM incidents i WHERE i.id=s.episode AND i.status='open'))
                 OR (s.kind='condition' AND EXISTS (SELECT FROM condition_incidents i WHERE i.id=s.episode AND i.status='open')))) < $3
                AND (SELECT count(*) FROM notification_omissions WHERE recipient=$1
                  AND destination=$2 AND created_at>statement_timestamp()-interval '1 minute') < $4
            """,
            [recipient, destination, @active_limit, @minute_limit]
          ).rows

        allowed
      end)
  end

  # Withdrawal or manual intervention leaves unrelated omissions intact.
  # Retain earlier omissions without replaying or extending their timers.
  def preserve(scope, fallback) do
    waiting =
      Repo.cached_query!(
        """
        SELECT recipient,destination FROM notification_omissions
        WHERE scope_id=$1 AND state IN ('waiting','expired')
        """,
        [scope]
      ).rows

    sends = Enum.reject(fallback["sends"], &([&1["recipient"], &1["destination"]] in waiting))
    %{fallback | "sends" => sends}
  end

  # Delete whole scopes only after native closure and delivery cleanup.
  # Even cancelled rows can still fence an old send while a scope is live.
  def prune!(cutoff, limit) do
    Repo.cached_query!(
      """
      DELETE FROM notification_choice_scopes WHERE id IN (
        SELECT s.id FROM notification_choice_scopes s
        WHERE s.first_eligible<$1
          AND NOT EXISTS (SELECT FROM incidents i WHERE s.kind='individual' AND i.id=s.episode
            AND (i.closed_at IS NULL OR i.closed_at>=$1))
          AND NOT EXISTS (SELECT FROM condition_incidents i WHERE s.kind='condition' AND i.id=s.episode
            AND (i.closed_at IS NULL OR i.closed_at>=$1))
          AND NOT EXISTS (SELECT FROM notification_selections d WHERE d.scope_id=s.id AND
            (d.outcome IS NULL OR d.finished_at>=least($1, statement_timestamp()-interval '1 hour')
             OR EXISTS (SELECT FROM notification_choice_obligations o WHERE o.selection_id=d.id)))
          AND NOT EXISTS (SELECT FROM notification_omissions o WHERE o.scope_id=s.id
            AND greatest(o.created_at,o.rescued_at)>=least($1,statement_timestamp()-interval '1 hour'))
        ORDER BY s.first_eligible,s.id LIMIT $2 FOR UPDATE SKIP LOCKED
      )
      """,
      [cutoff, limit]
    ).num_rows
  end

  def diagnostics do
    [[quota, errors, saturated, rescued, waiting, overdue]] =
      Repo.cached_query!(
        """
        SELECT count(*) FILTER (WHERE result='quota'),
          count(*) FILTER (WHERE result IN ('unavailable','invalid_reply','timeout')),
          count(*) FILTER (WHERE result='saturated'),
          (SELECT count(*) FROM notification_omissions WHERE rescued_at>statement_timestamp()-interval '1 hour'),
          (SELECT count(*) FROM notification_omissions WHERE state='waiting'),
          (SELECT count(*) FROM notification_omissions WHERE state='waiting' AND due_at<=statement_timestamp())
        FROM notification_selections WHERE finished_at>statement_timestamp()-interval '1 hour'
        """,
        []
      ).rows

    %{
      quota_fallbacks: quota,
      provider_failures: errors,
      saturated: saturated,
      rescues: rescued,
      waiting: waiting,
      overdue: overdue
    }
  end

  # Called while finalizing the selection under the native and scope locks.
  # Keep the original fallback even when a reassessment changes the menu.
  def record!(scope, id, menu, outcome, first, ceiling) do
    for action <- menu["fallback"] do
      recipient = action["recipient"]
      destination = action["destination"]
      omission = Enum.find(outcome["omissions"], &(&1["destination"] == destination))

      if omission && omission["disposition"] in ~w(defer until_change replaced) do
        due =
          if seconds = omission["seconds"] do
            at = DateTime.add(first, seconds)
            if ceiling, do: Enum.min([at, ceiling], DateTime), else: at
          end

        Repo.cached_query!(
          """
            INSERT INTO notification_omissions AS prior
              (scope_id,selection_id,recipient,destination,action,due_at,state)
            VALUES ($1,$2,$3,$4,$5,$6,'waiting')
            ON CONFLICT(scope_id,recipient,destination,purpose) DO UPDATE
              SET due_at=CASE WHEN $7 THEN NULL ELSE least(prior.due_at,excluded.due_at) END,
                  selection_id=CASE WHEN $7 THEN excluded.selection_id ELSE prior.selection_id END
              WHERE prior.state='waiting'
          """,
          [scope, id, recipient, destination, action, due, omission["disposition"] == "replaced"]
        )
      else
        Repo.cached_query!(
          """
            UPDATE notification_omissions SET state='settled'
            WHERE scope_id=$1 AND recipient=$2 AND destination=$3 AND state='waiting'
          """,
          [scope, recipient, destination]
        )
      end
    end
  end

  # A captured failure can reach ordinary staging before any fixture menu.
  # Carry only matching actions within the original lifetime. A grant or
  # group edit is not itself an approved material transition.
  def protected?(claims, proposed, [_, _, _, critical, impacts, _]) do
    Repo.cached_query!(
      """
        SELECT FROM notification_choice_claims c
        JOIN jsonb_to_recordset($1) r(event_id uuid,fact text,recipient text,destination text)
          USING(event_id,fact,recipient,destination)
        JOIN notification_choice_scopes s ON c.scope_id=s.id
        JOIN notification_omissions o ON o.scope_id=s.id AND o.destination=c.destination
        WHERE s.id IS DISTINCT FROM $2 AND o.state IN ('waiting','expired')
          AND s.critical >= $3 AND s.impacts @> $4::text[] LIMIT 1
      """,
      [claims, proposed, critical, impacts]
    ).num_rows > 0
  end

  # A new impact may share a menu with a still-omitted sibling. Keep
  # their fact sets separate during reservation and provider validation.
  def menus(%{identity: {_, :condition, _, [event]}} = set) do
    scopes =
      Repo.cached_query!(
        """
          SELECT c.fact,c.destination,c.scope_id FROM notification_choice_claims c
          JOIN notification_omissions o ON o.scope_id=c.scope_id AND o.destination=c.destination
          WHERE c.event_id=$1 AND o.state IN ('waiting','expired')
        """,
        [Ecto.UUID.dump!(event)]
      ).rows
      |> Map.new(fn [fact, dest, scope] -> {{fact, dest}, scope} end)

    for menu <- set.decisions,
        {_, ids} <-
          Enum.group_by(menu.fact_ids, fn id ->
            Enum.map(menu.fallback, &scopes[{id, &1.destination}])
          end) do
      %{
        menu
        | fact_ids: ids,
          support: Enum.filter(menu.support, &(elem(&1, 0) in ids)),
          covered_warning_ids: Enum.filter(menu.covered_warning_ids, &(&1 in ids))
      }
    end
  end

  def menus(set), do: set.decisions

  def carry!(c, episode, candidates) do
    actions =
      for {p, _} <- candidates, p["revision"] == c.revision do
        %{
          fact: p["fact"],
          recipient: p["recipient"],
          destination: p["destination"],
          critical: p["body"]["health"] == "CRIT",
          impacts:
            case p["body"]["impacts"] do
              [] -> ["severity"]
              impacts -> Enum.map(impacts, &("impact:" <> &1["key"]))
            end
        }
      end

    if actions != [] do
      Repo.cached_query!(
        """
          INSERT INTO notification_choice_claims(event_id,fact,recipient,destination,scope_id,eligible_at)
          SELECT DISTINCT ON (a.fact,a.recipient,a.destination)
            $1,a.fact,a.recipient,a.destination,s.id,$2
          FROM notification_choice_scopes s JOIN notification_omissions o ON o.scope_id=s.id
          JOIN jsonb_to_recordset($3) a(fact text,recipient text,destination text,critical boolean,impacts text[])
            ON a.recipient=o.recipient AND a.destination=o.destination
          WHERE s.kind=$4 AND s.episode=$5 AND o.state IN ('waiting','expired')
            AND s.critical>=a.critical AND s.impacts @> a.impacts
            AND (s.kind='individual' OR a.impacts=ARRAY['severity'] OR EXISTS(SELECT FROM notification_choice_claims prior
              WHERE prior.scope_id=s.id AND prior.fact=a.fact))
          ORDER BY a.fact,a.recipient,a.destination,s.critical,cardinality(s.impacts),s.id
          ON CONFLICT DO NOTHING
        """,
        [Ecto.UUID.dump!(c.id), c.at, actions, c.kind, Ecto.UUID.dump!(episode)]
      )
    end
  end

  # Observe recovery at capture. No staging job need run between a
  # contributor recovering and its replacement failing.
  def retire!(owner, facts, cycles) do
    Repo.cached_query!(
      """
        WITH cancelled AS (
          UPDATE notification_omissions o SET state='cancelled'
          FROM notification_choice_scopes s JOIN notification_condition_heads h ON h.owner_id=s.episode
          WHERE o.scope_id=s.id AND s.kind='condition' AND s.episode=$1
            AND o.state IN ('waiting','expired') AND (
              (NOT ('severity'=ANY(s.impacts) AND $4::boolean) AND NOT EXISTS (
                 SELECT FROM notification_choice_claims c WHERE c.scope_id=s.id AND c.fact=ANY($2::text[]))) OR
              ($3::jsonb)->>o.recipient IS DISTINCT FROM h.cycles->>o.recipient)
          RETURNING o.scope_id
        ), retired AS (
          UPDATE notification_choice_scopes SET retired_at=clock_timestamp()
          WHERE id IN (SELECT scope_id FROM cancelled) AND retired_at IS NULL
          RETURNING id
        )
        UPDATE notification_selections SET outcome='superseded'
        WHERE scope_id IN (SELECT id FROM retired) AND outcome IS NULL
      """,
      [
        Ecto.UUID.dump!(owner),
        Enum.map(facts, & &1.id),
        cycles,
        Enum.any?(facts, &(&1.severity != nil and &1.supporters != []))
      ]
    )
  end

  # A settled destination cannot constrain a sibling's next evaluation.
  def refresh_ceiling!(scope) do
    Repo.cached_query!(
      """
        UPDATE notification_choice_scopes SET ceiling=(
          SELECT min(due_at) FROM notification_omissions WHERE scope_id=$1 AND state='waiting')
        WHERE id=$1 RETURNING ceiling
      """,
      [scope]
    )
  end

  def ceiling(scope) do
    [[at]] =
      Repo.cached_query!("SELECT ceiling FROM notification_choice_scopes WHERE id=$1", [scope]).rows

    at
  end

  def cancel!(kind, episode) do
    Repo.cached_query!(
      """
        UPDATE notification_omissions o SET state='cancelled'
        FROM notification_choice_scopes s WHERE o.scope_id=s.id AND s.kind=$1 AND s.episode=$2
        AND o.state IN ('waiting','expired')
      """,
      [kind, Ecto.UUID.dump!(episode)]
    )
  end

  # The review names the current event and selection, not just the
  # original authority, which survives a shortened deferral.
  def send_now(event, omission, generation) do
    Mondek.NotificationQualification.with_choice(
      event,
      &reserve_locked!(&1, omission, generation)
    )
  end

  @doc false
  def reserve_locked!(c, omission, generation) do
    true = Repo.in_transaction?()
    event = c.id

    unless c.live and not c.terminal and not c.done and
             c.evidence["outcome"] != "deferred" and
             c.evidence["boundary"]["kind"] != "flapping_recovery",
           do: Repo.rollback(:ineligible)

    case Repo.cached_query!(
           """
           SELECT s.id,o.selection_id,o.recipient,o.destination,d.outcome,d.deadline
           FROM notification_omissions o JOIN notification_choice_scopes s ON s.id=o.scope_id
           JOIN notification_selections d ON d.scope_id=s.id AND d.revision=s.revision
           WHERE o.id=$1 AND d.id=$2 AND o.state='waiting'
             AND EXISTS (SELECT FROM notification_choice_claims a WHERE a.event_id=$3 AND a.scope_id=s.id
                AND a.recipient=o.recipient AND a.destination=o.destination AND a.eligible_at IS NOT NULL)
             AND (s.kind='individual' OR EXISTS (SELECT FROM notification_condition_heads h
               WHERE h.owner_id=s.episode AND h.event_id=$3))
           FOR UPDATE OF s,d,o
           """,
           [omission, generation, Ecto.UUID.dump!(event)]
         ).rows do
      [[scope, original, recipient, destination, outcome, deadline]] ->
        # A sibling may have matured, or withdrawal may have made
        # only the reassessment due. Check this action after both.
        promote!(scope)

        if is_nil(outcome) and
             not DateTime.before?(Mondek.NotificationScheduler.now(), deadline),
           do: Mondek.NotificationSelection.expire!(generation)

        if Repo.cached_query!(
             "SELECT FROM notification_omissions WHERE id=$1 AND state='waiting'",
             [omission]
           ).num_rows == 0 do
          :due
        else
          if is_nil(outcome),
            do: Mondek.NotificationSelection.choose!(generation, nil, "rescued")

          result =
            Repo.cached_query!(
              """
              WITH rescued AS (
                UPDATE notification_omissions SET state='expired',rescued_at=clock_timestamp()
                WHERE id=$1 AND state='waiting' AND (due_at IS NULL OR due_at>statement_timestamp())
                RETURNING scope_id,selection_id,recipient,destination,action
              )
              INSERT INTO notification_choice_sends(scope_id,selection_id,recipient,destination,action)
              SELECT scope_id,selection_id,recipient,destination,jsonb_set(action - 'batch','{exact_case_eligible}','false')
              FROM rescued ON CONFLICT DO NOTHING
              """,
              [omission]
            )

          if result.num_rows != 1, do: Repo.rollback(:stale)
          refresh_ceiling!(scope)

          Mondek.NotificationQualification.reserve_rescue!(
            c,
            original,
            recipient,
            destination
          )
        end

      [] ->
        :stale
    end
  end

  def expire(id) do
    Repo.transaction(fn ->
      case Repo.cached_query!(
             """
               SELECT s.id,s.kind,w.owner_id::text,w.evidence->>'assignment_id',s.episode::text
               FROM notification_omissions o JOIN notification_choice_scopes s ON s.id=o.scope_id
               JOIN notification_decision_work w ON w.event_id=s.anchor
               WHERE o.id=$1 AND o.state='waiting' AND o.due_at<=statement_timestamp()
             """,
             [id]
           ).rows do
        [[scope, kind, owner, assignment, episode]] ->
          native =
            NotificationDecisionControls.lock(kind, owner, %{"assignment_id" => assignment})

          Repo.cached_query!("SELECT id FROM notification_choice_scopes WHERE id=$1 FOR UPDATE", [
            scope
          ])

          if NotificationDecisionControls.terminal?(native, %{"incident_id" => episode}) do
            cancel!(kind, episode)
            :cancelled
          else
            promote!(scope)
          end

        [] ->
          :stale
      end
    end)
  end

  def promote!(scope, at \\ nil) do
    result =
      Repo.cached_query!(
        """
          WITH due AS (
            UPDATE notification_omissions SET state='expired'
            WHERE scope_id=$1 AND state='waiting' AND due_at<=coalesce($2::timestamptz,statement_timestamp())
            RETURNING scope_id,selection_id,recipient,destination,action
          )
          INSERT INTO notification_choice_sends(scope_id,selection_id,recipient,destination,action)
          SELECT scope_id,selection_id,recipient,destination,jsonb_set(action - 'batch','{exact_case_eligible}','false') FROM due
          ON CONFLICT DO NOTHING
        """,
        [scope, at]
      )

    if result.num_rows > 0 do
      refresh_ceiling!(scope)
      wake!(scope)
      :expired
    else
      :stale
    end
  end

  def wake!(scope) do
    for [event] <-
          Repo.cached_query!(
            "SELECT DISTINCT event_id::text FROM notification_choice_claims WHERE scope_id=$1 ORDER BY 1",
            [scope]
          ).rows,
        do: NotificationStagingWorker.enqueue!(event)
  end
end
