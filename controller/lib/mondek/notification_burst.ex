# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationBurst do
  @moduledoc "Atomic admission and settlement of sealed Routine notifications. No transport inside transactions."
  import Ecto.Query

  require Mondek.Repo

  alias Mondek.{
    NotificationCollection,
    NotificationProjection,
    NotificationTransactions,
    Occurrence,
    Repo
  }

  alias Mondek.NotificationCollectionChecks, as: Checks

  defp dump(id), do: Ecto.UUID.dump!(id)

  def admit(
        %Oban.Job{id: job, args: %{"burst_id" => id, "generation" => gen}} = execution,
        backoff_us \\ 0,
        byte_limit \\ 262_144,
        stop \\ :infinity
      ) do
    key = dump(id)

    rows =
      Repo.cached_query!(
        """
          SELECT m.occurrence_id::text,m.job_id,m.definition FROM notification_windows w
          JOIN notification_window_members m ON m.window_id=w.id
          WHERE w.id=$1 AND w.generation=$2 AND w.closer_job=$3 AND w.state='sealed'
            AND m.state='waiting' AND NOT m.frozen AND NOT m.release_pending
          ORDER BY m.first_at,m.obligation_id
        """,
        [key, gen, job]
      ).rows

    if rows == [] do
      {:ok, :stale}
    else
      ids = Enum.map(rows, &hd/1)
      prepared = Checks.prepare(ids) |> Checks.prepare_failures()
      records = Repo.all(from o in Occurrence, where: o.id in ^ids) |> Map.new(&{&1.id, &1})
      ordered = Enum.map(ids, &records[&1])

      if nil in ordered do
        {:error, :stale_member}
      else
        message = prepare_message(id, ordered, min(byte_limit, 262_144))

        snapshot = %{
          key: key,
          gen: gen,
          job: job,
          execution: execution,
          stop: stop,
          rows: rows,
          records: records,
          prepared: prepared,
          message: message
        }

        # Count only this execution's retry backoff and failed acquisition.
        # Neither receiver queue time nor message preparation is contention.
        case acquisition(snapshot, fn ->
               started = System.monotonic_time(:microsecond)
               Process.put({__MODULE__, :acquisition}, started)
               freeze(snapshot)
             end) do
          {:error, {:owners, busy}} ->
            contention(snapshot, busy, backoff_us, false)

          {:error, why} when why in [:budget, :server_cancel, :notification_lock_timeout] ->
            contention(snapshot, [], backoff_us, why in [:budget, :server_cancel])

          result ->
            Process.delete({__MODULE__, :acquisition})
            result
        end
      end
    end
  end

  # Emit after rollback or commit, outside the lock budget. Only outcome is
  # a metric label. The window key is for correlating retries in diagnostics.
  defp acquisition(%{key: key, execution: job, prepared: prepared}, fun) do
    # Lifeline can release both destination closers together on a cold pool.
    # Queue overlapping retries before checkout, never over transport.
    class =
      if job.attempt > 1,
        do: {:rescue, prepared.owners},
        else: :routine

    result = transact(fun, :server_cancel, class)

    outcome =
      case result do
        {:ok, {:send, _}} -> :frozen
        {:ok, :changed} -> :changed
        {:error, {:owners, _}} -> :owner_busy
        {:error, :notification_lock_timeout} -> :lock_timeout
        {:error, why} when why in [:budget, :server_cancel] -> why
        _ -> :other
      end

    report(key, outcome)
    result
  end

  defp report(key, outcome) do
    NotificationTransactions.record_admission(outcome)

    :telemetry.execute([:mondek, :burst, :admission], %{count: 1}, %{
      outcome: outcome,
      window: key
    })
  end

  defp transact(fun, cancel_reason \\ :budget, class \\ :routine) do
    NotificationTransactions.transaction(class, fun)
  rescue
    e in Postgrex.Error ->
      if e.postgres[:code] == :query_canceled,
        do: {:error, cancel_reason},
        else: reraise(e, __STACKTRACE__)
  end

  defp prepare_message(id, [first | _] = rows, limit) do
    direction =
      if first.projection["purpose"] == "closure",
        do: first.projection["boundary"],
        else: "failure"

    target = %{first | id: id, payload: Map.put(first.payload, "occurrence_id", id)}
    fit(target, Enum.map(rows, & &1.projection["body"]), direction, limit)
  end

  defp fit(target, [item], direction, limit) do
    if Mondek.NotificationDelivery.oversized_singleton?(
         target,
         summary(target, [item], direction),
         limit
       ),
       do: :oversized,
       else: :direct
  end

  defp fit(target, items, direction, limit) do
    canonical = summary(target, items, direction)

    with true <- byte_size(canonical) <= limit,
         {:ok, encoded} <- Mondek.NotificationDelivery.render_group(target, canonical),
         bytes =
           get_in(encoded.payload, ["email", "message"]) ||
             get_in(encoded.payload, ["webhook_delivery", "body"]),
         true <- byte_size(bytes) <= limit do
      {length(items), bytes, encoded}
    else
      {:error, why} when why != :projection_too_large -> :unsupported
      _ -> fit(target, Enum.drop(items, -1), direction, limit)
    end
  end

  defp summary(target, items, direction) do
    NotificationProjection.body(%{
      "version" => 1,
      "id" => target.id,
      "kind" => "routine_burst",
      "direction" => direction,
      "members" => items,
      "count" => length(items)
    })
  end

  defp lock_window!(s) do
    case Repo.cached_query!(
           """
             SELECT definition FROM notification_windows WHERE id=$1 AND generation=$2 AND closer_job=$3
               AND state='sealed' AND NOT EXISTS(SELECT FROM notification_bursts WHERE id=$1) FOR UPDATE
           """,
           [s.key, s.gen, s.job]
         ).rows do
      [[definition]] -> definition
      _ -> Repo.rollback(:stale_window)
    end
  end

  defp freeze(s) do
    {selected, locks, deadline} = Checks.lock_subset!(s.prepared, :freeze)

    busy =
      MapSet.difference(
        MapSet.new(s.prepared.rows, &elem(&1, 0)),
        MapSet.new(selected.rows, &elem(&1, 0))
      )
      |> MapSet.to_list()

    if busy != [], do: Repo.rollback({:owners, busy})
    definition = lock_window!(s)
    Checks.budget!(deadline)

    unless Repo.exists?(
             from j in Oban.Job,
               where:
                 j.id == ^s.job and j.worker == "Mondek.NotificationBurstWorker" and
                   j.state == ^s.execution.state and j.args == ^s.execution.args and
                   j.queue == ^s.execution.queue and
                   fragment("? IS NOT DISTINCT FROM ?", j.attempted_at, ^s.execution.attempted_at),
               lock: "FOR SHARE"
           ),
           do: Repo.rollback(:stale_window)

    Checks.budget!(deadline)

    members =
      Repo.cached_query!(
        """
          SELECT occurrence_id::text,job_id,definition FROM notification_window_members
          WHERE window_id=$1 AND state='waiting' AND NOT frozen AND NOT release_pending
          ORDER BY obligation_id FOR UPDATE
        """,
        [s.key]
      ).rows

    unless Enum.sort(members) == Enum.sort(s.rows) and
             Enum.all?(members, &(List.last(&1) == definition)),
           do: Repo.rollback(:stale_member)

    ids = Enum.map(s.rows, &hd/1)
    raw = Enum.map(ids, &dump/1)
    Checks.budget!(deadline)

    Repo.cached_query!(
      "SELECT occurrence_id FROM correlation_credits WHERE occurrence_id=ANY($1) ORDER BY occurrence_id FOR UPDATE",
      [raw]
    )

    Checks.budget!(deadline)

    Repo.cached_query!(
      "SELECT obligation_id FROM notification_claims WHERE occurrence_id=ANY($1) ORDER BY obligation_id FOR UPDATE",
      [raw]
    )

    Checks.budget!(deadline)

    checks =
      Checks.evaluate!(selected, locks, deadline)
      |> Map.new(&{&1.row.id, &1})

    unless Mondek.NotificationPolicy.live?() and
             Mondek.NotificationPolicy.live?(definition["revision"]),
           do: Repo.rollback(:inactive_route)

    credit = NotificationCollection.credited(raw)

    bad =
      for [id, job, _] <- s.rows,
          c = checks[id],
          reason = reject_reason(c, s.records[id], credit),
          do: {c, job, reason}

    cond do
      bad != [] ->
        for {check, job, {state, reason}} <- bad,
            do: NotificationCollection.release(check, job, state, reason)

        Mondek.NotificationBurstWorker.schedule!(s.key)
        :changed

      s.message in [:direct, :unsupported, :oversized] ->
        [id, job, _] = hd(s.rows)
        direct = if length(s.rows) == 1, do: "singleton", else: "size_split"
        reason = %{direct: direct, unsupported: "template", oversized: "oversized"}
        NotificationCollection.release(checks[id], job, "direct", Map.fetch!(reason, s.message))
        Mondek.NotificationBurstWorker.schedule!(s.key)
        :changed

      true ->
        {count, bytes, encoded} = s.message
        {included, overflow} = Enum.split(raw, count)
        if overflow != [], do: split!(s.key, overflow)
        if System.monotonic_time(:millisecond) >= s.stop, do: Repo.rollback(:timeout)
        persist!(s, included, bytes, Mondek.NotificationScheduler.now())
        {:send, encoded}
    end
  end

  defp reject_reason(c, record, credit) do
    o = c.row

    case c.result do
      {:ok, p}
      when p == o.projection and record.projection == p and record.payload == o.payload and
             record.destination == o.destination ->
        cond do
          not MapSet.member?(credit, o.id) ->
            {"direct", "credit_exhausted"}

          not NotificationProjection.matches?(p["manifest"], p["body"]) ->
            {"direct", "projection_changed"}

          true ->
            nil
        end

      result when result == :requalify or elem(result, 0) == :ok ->
        {"direct", "projection_changed"}

      :held ->
        {"held", "held"}

      :blocked ->
        {"blocked", "blocked"}

      _ ->
        {"ended", "ended"}
    end
  end

  defp split!(key, overflow) do
    id = Ecto.UUID.bingenerate()

    Repo.cached_query!(
      "INSERT INTO notification_windows(id,partition_key,definition,closes_at,state,sealed_at,seal_reason) SELECT $2,partition_key,definition,closes_at,'sealed',statement_timestamp(),'split' FROM notification_windows WHERE id=$1",
      [key, id]
    )

    Repo.cached_query!(
      "UPDATE notification_window_members SET window_id=$1 WHERE occurrence_id=ANY($2)",
      [id, overflow]
    )

    Mondek.NotificationBurstWorker.enqueue!(id, 1)
  end

  defp persist!(s, ids, bytes, at) do
    Repo.cached_query!(
      """
      INSERT INTO notification_bursts(id,generation,attempt_id,job_id,body,digest,admitted_at,queued_at,picked_up_at)
      VALUES($1,$2,gen_random_uuid(),$3,$4,$5,$6,$7,$8)
      """,
      [
        s.key,
        s.gen,
        s.job,
        bytes,
        :crypto.hash(:sha256, bytes),
        at,
        s.execution.scheduled_at,
        s.execution.attempted_at
      ]
    )

    debit!(s.key, ids, at, 1)

    # The BEFORE status trigger wakes collection and increments its revision.
    # Clear the dirty bit only after that trigger has run.
    Repo.cached_query!("UPDATE occurrences SET collection_dirty=false WHERE id=ANY($1)", [ids])
  end

  defp debit!(key, ids, at, number) do
    n = length(ids)
    attempts = Enum.map(ids, fn _ -> Ecto.UUID.bingenerate() end)
    # The AFTER INSERT trigger creates the claim. Its promotion must happen
    # in the next statement, after all child attempts are visible.
    [[^n, ^n]] =
      Repo.cached_query!(
        """
          WITH credits AS (
            UPDATE correlation_credits SET spent=spent+1
            WHERE occurrence_id=ANY($1) AND epoch=1 AND spent=$2 AND "limit">=spent+2
            RETURNING occurrence_id
          ), children AS (
            INSERT INTO attempts(id,occurrence_id,status,started_at)
            SELECT a,o,'started',$3 FROM unnest($4::uuid[],$1::uuid[]) AS u(a,o)
            JOIN credits c ON c.occurrence_id=o RETURNING id
          ), links AS (
            INSERT INTO notification_burst_links(burst_id,position,attempt_id,call_number)
            SELECT $5,pos-1,a,$6 FROM unnest($4::uuid[]) WITH ORDINALITY AS u(a,pos)
            JOIN children ON children.id=a RETURNING attempt_id
          )
          SELECT (SELECT count(*) FROM children),count(*) FROM links
        """,
        [ids, number - 1, at, attempts, key, number]
      ).rows

    expected = if number == 1, do: n, else: 0

    [[^n, ^expected, ^expected]] =
      Repo.cached_query!(
        """
          WITH claimed AS (
            UPDATE notification_claims SET kind='burst',claimant=$1 WHERE token=ANY($2)
            RETURNING occurrence_id
          ), frozen AS (
            UPDATE notification_window_members SET frozen=true,due_at=NULL
            WHERE $3 AND occurrence_id IN (SELECT occurrence_id FROM claimed) RETURNING occurrence_id
          ), delivering AS (
            UPDATE occurrences SET status='delivering' WHERE id IN (SELECT occurrence_id FROM frozen) RETURNING id
          )
          SELECT (SELECT count(*) FROM claimed),(SELECT count(*) FROM frozen),count(*) FROM delivering
        """,
        [key, attempts, number == 1]
      ).rows
  end

  def retry(key, job, encoded, stop) do
    ids =
      Repo.cached_query!(
        "SELECT a.occurrence_id FROM notification_burst_links l JOIN attempts a ON a.id=l.attempt_id WHERE burst_id=$1 AND call_number=1 ORDER BY position",
        [key]
      ).rows
      |> List.flatten()

    prepared = Checks.prepare(Enum.map(ids, &Ecto.UUID.load!/1)) |> Checks.prepare_failures()

    transact(fn ->
      {selected, locks, deadline} = Checks.lock_subset!(prepared, :retry)
      if length(selected.rows) != length(ids) or ids == [], do: Repo.rollback(:busy)
      Checks.budget!(deadline)
      Repo.cached_query!("SELECT id FROM notification_windows WHERE id=$1 FOR UPDATE", [key])
      Checks.budget!(deadline)

      tokens =
        Repo.cached_query!(
          """
          SELECT c.token FROM notification_claims c JOIN correlation_credits cr USING(occurrence_id)
            WHERE c.kind='burst' AND c.claimant=$1 AND c.occurrence_id=ANY($2)
              AND cr.spent=1 AND cr.epoch=1 AND cr."limit">=3
            ORDER BY c.obligation_id FOR UPDATE
          """,
          [key, ids]
        ).rows
        |> List.flatten()

      if length(tokens) != length(ids), do: Repo.rollback(:credit)
      Checks.budget!(deadline)
      unless Mondek.NotificationPolicy.live?(), do: Repo.rollback(:inactive_route)
      checks = Checks.evaluate!(selected, locks, deadline, true)

      revisions = checks |> Enum.map(& &1.row.projection["revision"]) |> Enum.uniq()

      unless length(checks) == length(ids) and
               Enum.all?(revisions, &Mondek.NotificationPolicy.live?/1) and
               Enum.all?(checks, fn c ->
                 c.row.status == "delivering" and c.result == {:ok, c.row.projection} and
                   NotificationProjection.matches?(
                     c.row.projection["manifest"],
                     c.row.projection["body"]
                   )
               end),
             do: Repo.rollback(:changed)

      bytes =
        get_in(encoded.payload, ["email", "message"]) ||
          get_in(encoded.payload, ["webhook_delivery", "body"])

      if System.monotonic_time(:millisecond) >= stop, do: Repo.rollback(:timeout)

      case Repo.cached_query!(
             """
               UPDATE notification_bursts SET retry_id=gen_random_uuid(),retried_at=statement_timestamp(),receipt=NULL
               WHERE id=$1 AND job_id=$2 AND body=$3 AND retry_at<=statement_timestamp()
               AND admitted_at+interval '30 seconds'>statement_timestamp() AND retry_id IS NULL
               AND settled_at IS NULL AND receipt='failed'
               AND EXISTS(SELECT FROM oban_jobs WHERE id=$2 AND state=$4 AND attempted_at IS NOT DISTINCT FROM $5 AND args=$6 AND queue=$7 FOR SHARE)
               RETURNING retried_at
             """,
             [key, job.id, bytes, job.state, job.attempted_at, job.args, job.queue]
           ).rows do
        [[at]] ->
          Repo.cached_query!(
            "UPDATE attempts SET status='failed_or_ambiguous',finished_at=$2 WHERE id=ANY($1) AND status='started'",
            [tokens, at]
          )

          debit!(key, ids, at, 2)
          :send

        _ ->
          Repo.rollback(:fenced)
      end
    end)
  end

  # Record the receiver outcome first. Finalization can be retried under
  # contention without re-entering transport or consulting current routes.
  def settle(key) do
    transact(fn ->
      ids =
        Repo.cached_query!(
          "SELECT occurrence_id FROM notification_window_members WHERE window_id=$1 AND frozen",
          [key]
        ).rows
        |> Enum.map(&hd/1)

      deadline = System.monotonic_time(:microsecond) + 50_000
      Checks.budget!(deadline)

      owners =
        Repo.cached_query!(
          "SELECT DISTINCT i.assignment_id FROM incidents i JOIN notification_window_members m ON m.incident_id=i.id WHERE m.window_id=$1 AND m.frozen",
          [key]
        ).rows
        |> Enum.map(&hd/1)

      Checks.budget!(deadline)

      :telemetry.execute([:mondek, :burst, :locking], %{at: System.monotonic_time()}, %{
        phase: :settle
      })

      if Repo.cached_query!(
           "SELECT id FROM assignments WHERE id=ANY($1) ORDER BY id FOR UPDATE SKIP LOCKED",
           [owners]
         ).num_rows != length(owners), do: Repo.rollback(:busy)

      Checks.budget!(deadline)

      done =
        case Repo.cached_query!(
               "SELECT repair_done FROM notification_windows WHERE id=$1 FOR UPDATE",
               [
                 key
               ]
             ).rows do
          [[done]] -> done
          [] -> Repo.rollback(:stale_window)
        end

      Checks.budget!(deadline)

      case Repo.cached_query!(
             "SELECT receipt,coalesce(retried_at,admitted_at)+interval '60 seconds'<=statement_timestamp()
             AND (receipt IS NOT NULL OR NOT EXISTS(SELECT FROM oban_jobs j WHERE j.id=job_id AND j.state='executing' AND j.attempted_at<=coalesce(retried_at,admitted_at))),settled_at FROM notification_bursts WHERE id=$1 FOR UPDATE",
             [key]
           ).rows do
        [["accepted", _, t]] when not is_nil(t) and not done ->
          reconcile_late!(key, deadline)

        [[_, _, t]] when not is_nil(t) ->
          :done

        [[status, elapsed, nil]] when status == "accepted" or elapsed ->
          Checks.budget!(deadline)

          tokens =
            Repo.cached_query!(
              "SELECT token FROM notification_claims WHERE kind='burst' AND claimant=$1 AND occurrence_id=ANY($2) ORDER BY obligation_id FOR UPDATE",
              [key, ids]
            ).rows
            |> Enum.map(&hd/1)

          if length(tokens) != length(ids) or ids == [], do: Repo.rollback(:fenced)
          Checks.budget!(deadline)

          Repo.cached_query!(
            "SELECT id FROM occurrences WHERE id=ANY($1) ORDER BY id FOR UPDATE",
            [ids]
          )

          Checks.budget!(deadline)
          success = status == "accepted"

          Repo.cached_query!(
            "UPDATE attempts SET status=$2,finished_at=statement_timestamp() WHERE id=ANY($1) AND status='started'",
            [tokens, if(success, do: "accepted", else: "failed_or_ambiguous")]
          )

          Repo.cached_query!(
            "UPDATE occurrences SET collection_revision=NULL,collection_dirty=false WHERE id=ANY($1)",
            [ids]
          )

          Repo.cached_query!(
            "UPDATE occurrences SET status='delivered',delivered_at=statement_timestamp() WHERE id=ANY($1) AND status='delivering' AND $2",
            [ids, success]
          )

          Repo.cached_query!(
            "UPDATE occurrences SET status='retrying' WHERE id=ANY($1) AND status='delivering' AND NOT $2",
            [ids, success]
          )

          Repo.cached_query!(
            """
            UPDATE notification_window_members SET state=$2,released_at=statement_timestamp(),
              release_reason=CASE WHEN $2='ended' THEN 'burst_accepted' ELSE 'burst_fallback' END
            WHERE occurrence_id=ANY($1)
            """,
            [ids, if(success, do: "ended", else: "direct")]
          )

          Repo.cached_query!(
            """
            UPDATE oban_jobs j SET
              state=CASE WHEN $2 THEN 'completed'::oban_job_state
                         WHEN b.fallback_at>statement_timestamp() THEN 'scheduled'::oban_job_state
                         ELSE 'available'::oban_job_state END,
              scheduled_at=greatest(statement_timestamp(),b.fallback_at)
            FROM notification_bursts b WHERE b.id=$1 AND j.id IN
              (SELECT job_id FROM notification_window_members WHERE window_id=$1 AND frozen)
              AND j.state='scheduled'
            """,
            [key, success]
          )

          Repo.cached_query!(
            "UPDATE notification_bursts SET settled_at=statement_timestamp() WHERE id=$1",
            [key]
          )

          Repo.cached_query!("UPDATE notification_windows SET repair_done=true WHERE id=$1", [key])

          :done

        _ ->
          :wait
      end
    end)
  end

  # Direct admission takes these same assignment locks. Preserve newer claims.
  defp reconcile_late!(id, deadline) do
    Checks.budget!(deadline)

    [[number]] =
      Repo.cached_query!(
        """
          UPDATE notification_bursts SET
            possible_duplicate=EXISTS(
              SELECT FROM notification_burst_links l JOIN attempts a ON a.id=l.attempt_id
                JOIN occurrences o ON o.id=a.occurrence_id JOIN occurrences other USING(obligation_id)
                JOIN attempts later ON later.occurrence_id=other.id
              WHERE l.burst_id=$1 AND NOT EXISTS
                (SELECT FROM notification_burst_links b WHERE b.attempt_id=later.id AND b.burst_id=$1))
          WHERE id=$1 RETURNING CASE WHEN retry_id IS NULL THEN 1 ELSE 2 END
        """,
        [id]
      ).rows

    Checks.budget!(deadline)

    Repo.cached_query!(
      """
        WITH accepted AS (
          UPDATE attempts SET status='accepted',finished_at=statement_timestamp()
          WHERE id IN (SELECT attempt_id FROM notification_burst_links WHERE burst_id=$1 AND call_number=$2)
          RETURNING occurrence_id
        )
        UPDATE occurrences o SET status='delivered',delivered_at=statement_timestamp()
        WHERE id IN (SELECT occurrence_id FROM accepted) AND status IN ('retrying','pending','exhausted')
          AND NOT EXISTS(SELECT FROM occurrences v WHERE v.obligation_id=o.obligation_id AND v.message_version>o.message_version)
          AND NOT EXISTS(SELECT FROM notification_claims c WHERE c.obligation_id=o.obligation_id)
      """,
      [id, number]
    )

    Checks.budget!(deadline)
    Repo.cached_query!("UPDATE notification_windows SET repair_done=true WHERE id=$1", [id])
    :done
  end

  defp contention(s, busy, backoff_us, timed_out) do
    elapsed =
      backoff_us + System.monotonic_time(:microsecond) -
        Process.delete({__MODULE__, :acquisition})

    result =
      transact(fn ->
        lock_window!(s)

        [[degrade]] =
          Repo.cached_query!(
            """
              UPDATE notification_windows SET contention_generation=generation,
                admission_timeouts=CASE WHEN $3 THEN array_prepend(statement_timestamp(), admission_timeouts[1:2])
                                        ELSE admission_timeouts END,
                contention_us=CASE WHEN contention_generation=generation THEN contention_us ELSE 0 END + $2
              WHERE id=$1 RETURNING contention_us>=5000000
            """,
            [s.key, elapsed, timed_out]
          ).rows

        result =
          Repo.cached_query!(
            """
              WITH counts AS (
                SELECT occurrence_id,CASE WHEN busy_generation=$2 THEN busy_count+1 ELSE 1 END AS n
                FROM notification_window_members WHERE window_id=$1 AND state='waiting' AND NOT frozen
                  AND ($3 OR occurrence_id=ANY($4))
              )
              UPDATE notification_window_members m SET busy_generation=$2,busy_count=c.n,
                release_pending=$3 OR c.n>=3,
                released_at=CASE WHEN $3 OR c.n>=3 THEN statement_timestamp() ELSE released_at END,
                release_reason=CASE WHEN $3 OR c.n>=3 THEN 'contention' ELSE release_reason END,
                state=CASE WHEN $3 OR c.n>=3 THEN 'candidate' ELSE m.state END,
                detached_sealed_at=CASE WHEN $3 OR c.n>=3 THEN w.sealed_at END,
                detached_seal_reason=CASE WHEN $3 OR c.n>=3 THEN w.seal_reason END,
                window_id=CASE WHEN $3 OR c.n>=3 THEN NULL ELSE window_id END,
                due_at=CASE WHEN $3 OR c.n>=3 THEN statement_timestamp() ELSE due_at END
              FROM counts c, notification_windows w WHERE w.id=$1 AND m.occurrence_id=c.occurrence_id RETURNING m.release_pending
            """,
            [s.key, s.gen, degrade, Enum.map(busy, &dump/1)]
          )

        if [true] in result.rows do
          [[key]] =
            Repo.cached_query!(
              """
                UPDATE notification_windows SET degraded=true,generation=generation+1,contention_us=0,
                  state=CASE WHEN EXISTS(SELECT FROM notification_window_members WHERE window_id=$1 AND state='waiting') THEN 'sealed' ELSE 'empty' END
                WHERE id=$1 RETURNING partition_key
              """,
              [s.key]
            ).rows

          Oban.insert!(NotificationCollection.new(%{partition: key}))
          Mondek.NotificationBurstWorker.schedule!(s.key)
          :changed
        else
          :contended
        end
      end)

    if result == {:ok, :changed}, do: report(s.key, :contention_release)
    result
  end
end
