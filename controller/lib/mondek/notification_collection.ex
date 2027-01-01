# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationCollection do
  @moduledoc """
  Provisional collection only. Sealing releases the open key but never
  authorizes transport. A normal routed job remains parked for each child.
  """
  use Oban.Worker,
    queue: :notification_collection,
    max_attempts: 10,
    unique: [period: :infinity, states: [:available, :scheduled, :executing, :retryable]]

  import Ecto.Query

  require Mondek.Repo

  alias Mondek.{
    NotificationBatchPolicy,
    NotificationCollectionChecks,
    NotificationScheduler,
    NotificationTransactions,
    Repo
  }

  def stage!(row, job) do
    p = row.projection
    b = p["batch"]

    {renderer, _} =
      NotificationBatchPolicy.renderer(
        Application.get_env(:mondek, :notification_destinations),
        p["destination"]
      )

    opening =
      row.kind in ["firing", "update"] and p["purpose"] == "failure" and
        p["body"]["urgency"] == "routine"

    closing =
      row.kind == "resolved" and p["purpose"] == "closure" and p["delivery_class"] == "routine" and
        is_map(p["body"]) and not Mondek.NotificationBurstOrigins.busy?(p)

    if row.incident_id && row.message_version == 1 && (opening or closing) && !p["protected"] &&
         !p["episode"] && !p["released_by"] && !p["manifest"]["flap_event"] && b["host"] &&
         renderer in ~w(json teams email) &&
         NotificationBatchPolicy.sufficient_budget?() do
      definition =
        Map.take(p, ~w(revision recipient endpoint destination purpose))
        |> Map.merge(b)
        |> Map.merge(%{
          "direction" => if(opening, do: "failure", else: p["boundary"]),
          "renderer" => renderer,
          "byte_limit" => NotificationBatchPolicy.byte_limit(renderer),
          "transport" => digest(Map.delete(row.payload, "occurrence_id"))
        })

      key = digest(definition)
      estimate = byte_size(Jason.encode!(p["body"])) + 1
      stage_member(row, job, definition, key, estimate)
    end
  end

  defp digest(value),
    do: Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic])))

  defp stage_member(row, job, definition, key, estimate) do
    # Stage already owns the assignment. A successor can be a new obligation.
    p = row.projection

    history =
      Repo.cached_query!(
        """
        SELECT m.first_at,m.deadline,m.state FROM notification_window_members m
        WHERE m.incident_id=$1 AND m.recipient=$2 AND m.endpoint=$3
          AND NOT EXISTS(SELECT FROM occurrences o JOIN attempts a ON a.occurrence_id=o.id
            WHERE o.incident_id=m.incident_id AND o.projection->>'recipient'=m.recipient
            AND o.projection->>'endpoint'=m.endpoint AND o.projection->>'purpose'='failure'
            AND o.attention_revision>=m.attention_revision AND a.started_at>=m.first_at)
        ORDER BY m.attention_revision DESC,m.first_at DESC LIMIT 1
        """,
        [dump(row.incident_id), p["recipient"], p["endpoint"]]
      ).rows

    {first, deadline, released} =
      case history do
        _ when row.kind == "resolved" ->
          {row.inserted_at, DateTime.add(row.inserted_at, definition["window_seconds"]), false}

        [] ->
          ready = first_ready(row)
          {ready, DateTime.add(ready, definition["window_seconds"]), false}

        [[first, prior, state]] ->
          {first, Enum.min([prior, DateTime.add(first, definition["window_seconds"])], DateTime),
           state in ~w(direct held blocked)}
      end

    if not released and
         not (p["choice_id"] != nil and DateTime.compare(deadline, row.inserted_at) != :gt) do
      [[_]] =
        Repo.cached_query!(
          """
          WITH member AS (
            INSERT INTO notification_window_members
              (occurrence_id,obligation_id,incident_id,recipient,endpoint,attention_revision,version,epoch,
               partition_key,definition,job_id,first_at,deadline,due_at,estimated_bytes,state)
            VALUES ($1,$2,$3,$4,$5,$6,$7,1,$8,$9,$10,$11,$12,$13,$14,'candidate')
            RETURNING occurrence_id,first_at
          ), marked AS (
            UPDATE occurrences o SET collection_revision=0,
              first_eligible_at=coalesce(o.first_eligible_at,m.first_at)
            FROM member m WHERE o.id=m.occurrence_id RETURNING o.id
          )
          SELECT pg_notify('public.oban_mondek_due','{}') FROM marked
          """,
          [
            dump(row.id),
            dump(row.obligation_id),
            dump(row.incident_id),
            p["recipient"],
            p["endpoint"],
            row.attention_revision,
            row.message_version,
            key,
            definition,
            job.id,
            first,
            deadline,
            row.inserted_at,
            estimate
          ]
        ).rows

      {1, _} =
        Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id and j.state == "available"),
          set: [state: "scheduled", scheduled_at: DateTime.add(row.inserted_at, 86400)]
        )
    end
  end

  # Event time is the controller's durable capture clock. Only a known
  # release can move it forward. A superseded acknowledgement's original
  # expiry must not extend an interval after it was ended manually.
  defp first_ready(row) do
    # Staging already owns the assignment. Read the maintenance selectors
    # together without loading configuration or current measurement data.
    {incident, assignment, stream} =
      Repo.one!(
        from i in Mondek.Incident,
          join: a in Mondek.Assignment,
          on: a.id == i.assignment_id,
          left_join: s in Mondek.ResultStream,
          on: s.id == i.stream_id,
          where: i.id == ^row.incident_id,
          select:
            {struct(i, [:id, :stream_id, :environment]),
             struct(a, [:id, :source_id, :source_key]), struct(s, [:id, :target])}
      )

    [[capture, ack, case_ack]] =
      Repo.cached_query!(
        """
        SELECT e.inserted_at,
          (SELECT until FROM controls WHERE incident_id=$2 AND kind IN ('acknowledgement','acknowledgement_ended')
           ORDER BY acknowledgement_revision DESC LIMIT 1),
          (SELECT max(least(a.until,a.ended_at,w.invalidated_at))
           FROM correlation_witnesses w JOIN correlation_acknowledgements a ON a.id=w.ack_id
           WHERE w.incident_id=$2)
        FROM notification_events e WHERE e.id=$1
        """,
        [dump(row.projection["event"]), dump(incident.id)]
      ).rows

    at = row.inserted_at

    start = Enum.min([at, DateTime.from_naive!(capture, "Etc/UTC")], DateTime)

    maintenance = Mondek.Maintenance.last_release(incident, assignment, start, at, stream)
    ends = for %NaiveDateTime{} = t <- [ack, case_ack], do: DateTime.from_naive!(t, "Etc/UTC")

    [start, maintenance | ends]
    |> Enum.reject(&(is_nil(&1) or DateTime.after?(&1, at)))
    |> Enum.max(DateTime)
  end

  defp dump(id), do: Ecto.UUID.dump!(id)

  # Reuse the existing gate vocabulary in notification history. Do not
  # expose the partition key, alias or a count of unrelated recipients.
  def inspection(occurrences) do
    ids = for row <- occurrences, not is_nil(row.collection_revision), do: dump(row.id)

    if ids == [] do
      %{}
    else
      Repo.query!(
        """
        SELECT m.occurrence_id::text,coalesce(w.state,m.state),coalesce(w.closes_at,m.deadline)
        FROM notification_window_members m LEFT JOIN notification_windows w ON w.id=m.window_id
        WHERE m.occurrence_id=ANY($1) AND m.state IN ('waiting','candidate')
        """,
        [ids]
      ).rows
      |> Map.new(fn [id, state, at] ->
        {id, {:gated, ["routine_batch_" <> state], at}}
      end)
    end
  end

  def tick do
    Mondek.NotificationBurstWorker.repair()

    if Repo.query!("SELECT FROM notification_collection_changes LIMIT 1").num_rows > 0,
      do: Oban.insert!(new(%{expand: true}))

    # Dirty work survives lost notifications and worker death.
    keys =
      Repo.query!("""
      SELECT DISTINCT partition_key FROM (
        (SELECT partition_key FROM notification_window_members WHERE due_at<=statement_timestamp()
          ORDER BY due_at LIMIT 500)
        UNION ALL
        (SELECT m.partition_key FROM occurrences o JOIN notification_window_members m ON m.occurrence_id=o.id
          WHERE o.collection_dirty AND m.due_at IS NOT NULL LIMIT 500)
        UNION ALL
        (SELECT partition_key FROM notification_windows WHERE state='open' AND closes_at<=statement_timestamp()
          ORDER BY closes_at LIMIT 100)
      ) pending LIMIT 50
      """).rows

    for [key] <- keys, do: Oban.insert!(new(%{partition: key}))
    :ok
  end

  defp expand_change do
    Repo.query!("""
    WITH change AS MATERIALIZED (
      SELECT * FROM notification_collection_changes ORDER BY id LIMIT 1 FOR UPDATE SKIP LOCKED
    ), page AS MATERIALIZED (
      SELECT m.occurrence_id FROM notification_window_members m,change c
      WHERE (c.recipient IS NULL OR c.recipient=m.recipient) AND m.due_at IS NOT NULL
        AND (c.cursor_id IS NULL OR m.occurrence_id>c.cursor_id)
      ORDER BY m.occurrence_id LIMIT 100
    ), wake AS (
      UPDATE notification_window_members SET due_at=clock_timestamp()
      WHERE due_at IS NOT NULL AND occurrence_id IN (SELECT occurrence_id FROM page)
    ), advance AS (
      UPDATE notification_collection_changes SET cursor_id=(SELECT occurrence_id FROM page ORDER BY occurrence_id DESC LIMIT 1)
      WHERE id IN (SELECT id FROM change) AND EXISTS(SELECT FROM page)
    )
    DELETE FROM notification_collection_changes WHERE id IN (SELECT id FROM change) AND NOT EXISTS(SELECT FROM page)
    """)
  end

  @impl true
  def perform(%Oban.Job{args: %{"expand" => true}}) do
    expand_change()
    :ok
  end

  def perform(%Oban.Job{args: %{"partition" => key}}) do
    retry(key, 3)
  end

  # Oban snoozes have whole-second resolution. Retry briefly outside all
  # transaction permits, then yield the queue slot to other partitions.
  defp retry(key, left) do
    case reconcile(key, &NotificationScheduler.now/0) do
      {:ok, {_, false}} ->
        :ok

      _ when left > 0 ->
        Process.sleep(49 + :rand.uniform(101))
        retry(key, left - 1)

      _ ->
        {:snooze, 1}
    end
  end

  def collect(key, clock \\ &NotificationScheduler.now/0) do
    with {:ok, {count, _}} <- reconcile(key, clock), do: {:ok, count}
  end

  defp reconcile(key, clock) do
    with {:ok, _} <- NotificationTransactions.transaction(:routine, fn -> seal(key, clock.()) end) do
      join_due(key, clock)
    end
  end

  defp join_due(key, clock) do
    snapshot =
      Repo.cached_query!(
        """
        SELECT m.occurrence_id::text FROM notification_window_members m
        JOIN occurrences o ON o.id=m.occurrence_id
        WHERE m.partition_key=$1 AND m.due_at IS NOT NULL AND (o.collection_dirty OR m.due_at<=$2)
        ORDER BY m.first_at,m.obligation_id LIMIT 100
        """,
        [key, clock.()]
      ).rows

    prepared = NotificationCollectionChecks.prepare(Enum.map(snapshot, &hd/1))

    # Lifeline can rescue the collector alongside the sealed closers. Do
    # not let this local recheck consume their three busy-owner retries.

    NotificationTransactions.transaction({:collect, prepared.owners}, fn ->
      {selected, owners, deadline} = NotificationCollectionChecks.lock_subset!(prepared)

      if selected.rows == [] do
        {0, snapshot != []}
      else
        collect_locked(key, clock, snapshot, selected, owners, deadline)
      end
    end)
  rescue
    error in Postgrex.Error ->
      if error.postgres[:code] == :query_canceled,
        do: {:error, :budget},
        else: reraise(error, __STACKTRACE__)
  end

  defp collect_locked(key, clock, snapshot, selected, owners, deadline) do
    accepted = MapSet.new(selected.rows, &elem(&1, 0))
    busy = MapSet.size(accepted) < length(snapshot)
    snapshot = Enum.filter(snapshot, fn [id] -> MapSet.member?(accepted, id) end)
    ids = Enum.map(snapshot, fn [id] -> dump(id) end)
    # Serializes the first window and the handover at equality.
    Repo.cached_query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 773824))", [key])

    NotificationCollectionChecks.budget!(deadline)

    Repo.cached_query!(
      """
      SELECT id FROM notification_windows WHERE partition_key=$1 AND state<>'empty'
      AND (state='open' OR id IN (SELECT window_id FROM notification_window_members WHERE occurrence_id=ANY($2)))
      ORDER BY id FOR UPDATE
      """,
      [key, ids]
    )

    NotificationCollectionChecks.budget!(deadline)

    members =
      Repo.cached_query!(
        """
        SELECT occurrence_id::text,job_id,deadline,state,estimated_bytes,definition,release_pending
        FROM notification_window_members WHERE occurrence_id=ANY($1)
        AND state IN ('candidate','waiting') AND NOT frozen ORDER BY obligation_id FOR UPDATE
        """,
        [ids]
      ).rows
      |> Map.new(fn [id | data] -> {id, data} end)

    if map_size(members) != length(ids), do: Repo.rollback(:stale_member)

    checks =
      NotificationCollectionChecks.evaluate!(selected, owners, deadline)
      |> Map.new(&{&1.row.id, &1})

    eligible = credited(ids)
    # Apply departures before selecting the remaining capacity. A departed
    # member cannot extend a surviving window or consume a second allowance.
    ready =
      Enum.flat_map(snapshot, fn [id] ->
        check = checks[id]
        [job, deadline, state, size, definition, pending] = members[id]

        case check.result do
          {:ok, p} when p == check.row.projection ->
            if not pending and MapSet.member?(eligible, id) do
              [{id, state, deadline, size, definition}]
            else
              release(
                check,
                job,
                "direct",
                if(pending, do: "contention", else: "credit_exhausted")
              )

              []
            end

          other ->
            disposition =
              case other do
                :requalify -> "direct"
                :held -> "held"
                :blocked -> "blocked"
                {:ok, _} -> "direct"
                _ -> "ended"
              end

            reason = if disposition == "direct", do: "projection_changed", else: disposition
            release(check, job, disposition, reason)
            []
        end
      end)

    at = clock.()
    overdue = assign_windows(key, ready, at)
    for id <- overdue, do: release(checks[id], hd(members[id]), "direct", "deadline")
    retained = for {id, _, _, _, _} <- ready, id not in overdue, do: dump(id)

    if retained != [] do
      Repo.cached_query!(
        "UPDATE notification_window_members SET due_at=$2 WHERE occurrence_id=ANY($1)",
        [retained, DateTime.add(at, 30)]
      )

      # The rows are locked. Never clear a generation that wasn't checked.
      revisions =
        for {id, _, _, _, _} <- ready, id not in overdue, do: checks[id].row.collection_revision

      Repo.cached_query!(
        """
        UPDATE occurrences o SET collection_dirty=false
        FROM unnest($1::uuid[],$2::bigint[]) AS x(id,rev)
        WHERE o.id=x.id AND o.collection_revision=x.rev AND o.collection_dirty
        """,
        [retained, revisions]
      )
    end

    {length(ids), busy}
  end

  def credited(ids) do
    Repo.cached_query!(
      """
      SELECT o.id::text FROM occurrences o JOIN correlation_credits c ON c.occurrence_id=o.id
      WHERE o.id=ANY($1) AND c.epoch=1 AND c.spent=0 AND c."limit">=2 AND o.message_version=1
        AND o.transport_expires_at IS NULL AND o.collection_revision IS NOT NULL
        AND NOT EXISTS(SELECT FROM notification_claims WHERE obligation_id=o.obligation_id)
        AND NOT EXISTS(SELECT FROM correlation_reservations WHERE occurrence_id=o.id)
        AND NOT EXISTS(SELECT FROM occurrences v LEFT JOIN attempts a ON a.occurrence_id=v.id
          WHERE v.obligation_id=o.obligation_id AND (v.message_version>1 OR a.id IS NOT NULL))
      """,
      [ids]
    ).rows
    |> MapSet.new(&hd/1)
  end

  defp seal(key, at) do
    Repo.cached_query!(
      "UPDATE notification_windows SET state='sealed',generation=generation+1,sealed_at=statement_timestamp(),seal_reason='deadline' WHERE partition_key=$1 AND state='open' AND closes_at<=$2 RETURNING id,generation",
      [key, at]
    ).rows
    |> Enum.each(fn [id, g] -> Mondek.NotificationBurstWorker.enqueue!(id, g) end)
  end

  defp assign_windows(_, [], _), do: []

  defp assign_windows(key, ready, at) do
    [{_, _, _, _, definition} | _] = ready
    unless Enum.all?(ready, &(elem(&1, 4) == definition)), do: Repo.rollback(:partition_collision)

    open =
      case Repo.cached_query!(
             """
             SELECT w.id,w.closes_at,w.definition,count(m.occurrence_id),coalesce(sum(m.estimated_bytes),0)
             FROM notification_windows w LEFT JOIN notification_window_members m ON m.window_id=w.id AND m.state='waiting'
             WHERE w.partition_key=$1 AND w.state='open' GROUP BY w.id
             """,
             [key]
           ).rows do
        [] ->
          nil

        [[id, close, ^definition, count, bytes]] ->
          if DateTime.compare(at, close) != :lt, do: Repo.rollback(:due_window)
          %{id: id, close: close, count: count, bytes: bytes, joined: [], sealed: false}

        _ ->
          Repo.rollback(:partition_collision)
      end

    limit = if definition["renderer"] == "teams", do: 24000, else: 262_144
    candidates = for {id, "candidate", deadline, size, _} <- ready, do: {id, deadline, size}
    {groups, direct} = Mondek.NotificationWindow.group(open, candidates, at, limit)

    for group <- groups do
      window = group.id || Ecto.UUID.bingenerate()
      state = if group.sealed, do: "sealed", else: "open"

      # A full window can seal on the same join that creates it.
      [[joined_at]] =
        Repo.cached_query!(
          """
          INSERT INTO notification_windows(id,partition_key,definition,closes_at,state,sealed_at,seal_reason)
          VALUES ($1,$2,$3,$4,$5,CASE WHEN $5='sealed' THEN statement_timestamp() END,
            CASE WHEN $5='sealed' THEN 'capacity' END)
          ON CONFLICT(id) DO UPDATE SET generation=notification_windows.generation+1,
            closes_at=excluded.closes_at,state=excluded.state,
            sealed_at=excluded.sealed_at,seal_reason=excluded.seal_reason
          RETURNING statement_timestamp()
          """,
          [window, key, definition, group.close, state]
        ).rows

      Repo.cached_query!(
        "UPDATE notification_window_members SET window_id=$2,state='waiting',first_joined_at=coalesce(first_joined_at,$3) WHERE occurrence_id=ANY($1)",
        [Enum.map(group.joined, &dump/1), window, joined_at]
      )

      if group.sealed do
        [[generation]] =
          Repo.cached_query!("SELECT generation FROM notification_windows WHERE id=$1", [window]).rows

        Mondek.NotificationBurstWorker.enqueue!(window, generation)
      end
    end

    direct
  end

  def release(check, job_id, state, reason) do
    id = dump(check.row.id)
    job = Repo.one!(from j in Oban.Job, where: j.id == ^job_id, lock: "FOR UPDATE")

    unless job.state in ["scheduled", "available"] and job.args["occurrence_id"] == check.row.id and
             is_nil(job.args["receipt"]),
           do: Repo.rollback(:busy)

    [[window]] =
      Repo.cached_query!(
        """
        UPDATE notification_window_members SET state=$2,due_at=NULL,release_pending=false,oversized=$3,
          released_at=coalesce(released_at,statement_timestamp()),release_reason=coalesce(release_reason,$4)
        WHERE occurrence_id=$1 RETURNING window_id
        """,
        [id, state, reason == "oversized", reason]
      ).rows

    Repo.cached_query!(
      "UPDATE occurrences SET collection_revision=NULL,collection_dirty=false WHERE id=$1",
      [id]
    )

    if window do
      Repo.cached_query!(
        """
        UPDATE notification_windows SET generation=generation+1,
          state=CASE WHEN EXISTS(SELECT FROM notification_window_members WHERE window_id=$1 AND state='waiting') THEN state ELSE 'empty' END
        WHERE id=$1
        """,
        [window]
      )
    end

    if state == "held" do
      {:held, seconds} = NotificationScheduler.routed_result(check, job, :held)

      Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id),
        set: [state: "scheduled", scheduled_at: DateTime.add(check.at, seconds)]
      )
    else
      Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id),
        set: [state: "available", scheduled_at: check.at]
      )
    end
  end
end
