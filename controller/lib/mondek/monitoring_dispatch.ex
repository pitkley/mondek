# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.MonitoringDispatch do
  @moduledoc "Whole-event delivery for staged interruptions."
  import Ecto.Query

  alias Mondek.{
    MonitoringLoss,
    NotificationActivation,
    NotificationDelivery,
    NotificationProjection,
    NotificationQueues,
    NotificationScheduler,
    Occurrence,
    Repo,
    RoutedNotificationWorker
  }

  # The last staging page holds the native lock. Give each homogeneous
  # audience a single job. Only the routing anchor goes into Oban.
  def ready!(event) do
    groups =
      Repo.query!(
        """
          SELECT array_agg(id ORDER BY id) FROM occurrences
          WHERE monitoring_incident_id IS NOT NULL AND projection IS NOT NULL
            AND monitoring_dispatch_id IS NULL AND status='pending'
            AND coalesce(projection->>'stage_event',projection->>'event')=$1
            AND NOT projection ? 'released_by'
          GROUP BY monitoring_incident_id, destination, payload-'occurrence_id',
            projection->>'event',projection->>'recipient',projection->>'endpoint',projection->>'destination',
            projection->>'purpose',projection->>'boundary',projection->>'revision',projection->>'delivery_class'
        """,
        [event]
      ).rows

    for [ids] <- groups do
      schedule!(ids, 0)
    end

    :ok
  end

  defp schedule!([first | _] = ids, delay) do
    row = Repo.get!(Occurrence, Ecto.UUID.load!(first))
    args = %{occurrence_id: row.id, monitoring_event: row.projection["event"]}
    opts = [queue: NotificationQueues.classify(row)]
    opts = if delay > 0, do: Keyword.put(opts, :schedule_in, delay), else: opts
    job = RoutedNotificationWorker.new(args, opts) |> Oban.insert!()
    assign!(ids, job.id)
  end

  @doc false
  def assign!(ids, job) do
    count = length(ids)

    %{num_rows: ^count} =
      Repo.query!("UPDATE occurrences SET monitoring_dispatch_id=$2 WHERE id=ANY($1::uuid[])", [
        ids,
        job
      ])

    :ok
  end

  # Under the monitoring lock, join other reviewed retries while they
  # are still scheduled. Never enlarge an already executing envelope.
  def retry!(%{projection: %{"released_by" => actor}} = row) when is_binary(actor),
    do: RoutedNotificationWorker.enqueue!(row)

  def retry!(row) do
    p = row.projection

    case Repo.query!(
           """
             SELECT j.id FROM occurrences o JOIN oban_jobs j ON j.id=o.monitoring_dispatch_id
             WHERE o.status='pending' AND o.monitoring_incident_id=$1 AND j.state='scheduled'
               AND j.args->>'monitoring_event'=$2 AND NOT j.args ? 'receipt' AND j.attempted_at IS NULL
               AND o.projection @> $3 AND o.payload-'occurrence_id'=$4::jsonb
             LIMIT 1 FOR UPDATE OF j
           """,
           [
             Ecto.UUID.dump!(row.monitoring_incident_id),
             p["event"],
             Map.take(
               p,
               ~w(recipient endpoint purpose destination boundary delivery_class revision)
             ),
             Map.delete(row.payload, "occurrence_id")
           ]
         ).rows do
      [[job]] -> assign!([Ecto.UUID.dump!(row.id)], job)
      [] -> schedule!([Ecto.UUID.dump!(row.id)], 5)
    end
  end

  def rows(job, at) do
    [[until]] =
      Repo.query!(
        "SELECT max(retry_at) FROM notification_envelope_members WHERE leader_job_id=$1 AND retry_at>$2",
        [job.id, at]
      ).rows

    if until,
      do:
        {:wait, ceil(NaiveDateTime.diff(until, DateTime.to_naive(at), :microsecond) / 1_000_000)},
      else: lock_rows(job)
  end

  defp lock_rows(job) do
    Repo.all(
      from o in Occurrence,
        join: credit in Mondek.CorrelationCredit,
        on: credit.occurrence_id == o.id,
        where:
          fragment("?.monitoring_dispatch_id=?", o, ^job.id) and
            o.status in ~w(pending retrying delivering),
        order_by: o.id,
        lock: "FOR UPDATE",
        select: {o, credit}
    )
  end

  def admit(c, job, groups) do
    for {status, rows} <- groups do
      ids = Enum.map(rows, &Ecto.UUID.dump!(&1.id))

      case status do
        :ended ->
          set_status(ids, "superseded")

        :expired ->
          set_status(ids, "expired")

        :exhausted ->
          set_status(ids, "exhausted")

        :held ->
          Repo.query!(
            "UPDATE occurrences SET transport_expires_at=NULL WHERE id=ANY($1::uuid[]) AND transport_expires_at IS NOT NULL",
            [ids]
          )

        :blocked ->
          Repo.query!(
            "UPDATE occurrences SET transport_expires_at=coalesce(transport_expires_at,$2) WHERE id=ANY($1::uuid[])",
            [ids, NotificationDelivery.transport_deadline(c.at)]
          )

        _ ->
          :ok
      end
    end

    sendable = Map.get(groups, :send, [])
    held = Map.get(groups, :held, [])
    blocked = Map.get(groups, :blocked, [])

    cond do
      sendable != [] ->
        if held ++ blocked != [],
          do: schedule!(Enum.map(held ++ blocked, &Ecto.UUID.dump!(&1.id)), 1)

        NotificationScheduler.routed_result(c, job, :ready)
        send_group(c, job, sendable)

      blocked != [] and held == [] ->
        :blocked

      held != [] ->
        if blocked != [], do: schedule!(Enum.map(blocked, &Ecto.UUID.dump!(&1.id)), 30)
        row = hd(held)
        # One anchor is enough to wake the event. Use the earliest end
        # of any included hold, even when the anchor is held indefinitely.
        ids = MapSet.new(held, & &1.projection["fact"])

        gates =
          for %{fact: fact} = g <- c.gates, fact in ids, do: %{g | fact: row.projection["fact"]}

        NotificationScheduler.routed_result(%{c | row: row, gates: gates}, job, :held)

      true ->
        :ended
    end
  end

  defp set_status(ids, status),
    do: Repo.query!("UPDATE occurrences SET status=$2 WHERE id=ANY($1::uuid[])", [ids, status])

  defp send_group(c, job, [first | _] = rows) do
    id = Ecto.UUID.generate()
    excerpt = Enum.take(rows, 20) |> Enum.map(& &1.projection["body"])

    bytes =
      NotificationProjection.body(%{
        "kind" => "interruptions",
        "count" => length(rows),
        "members" => excerpt,
        "path" => "/notifications"
      })

    with {:ok, encoded} <- NotificationDelivery.render_group(%{first | id: id}, bytes) do
      ids = Enum.map(rows, &Ecto.UUID.dump!(&1.id))
      count = length(ids)
      digest = :crypto.hash(:sha256, bytes)

      %{num_rows: ^count} =
        Repo.query!(
          """
            WITH spent AS (
              UPDATE correlation_credits SET spent=spent+1 WHERE occurrence_id=ANY($1::uuid[]) AND spent<"limit"
              RETURNING occurrence_id
            ), inserted AS (
              INSERT INTO attempts(id,occurrence_id,status,started_at)
              SELECT gen_random_uuid(),occurrence_id,'started',$2 FROM spent RETURNING id,occurrence_id
            )
            INSERT INTO notification_envelope_members(attempt_id,envelope_id,position,digest,leader_job_id)
            SELECT id,$3,row_number() OVER (ORDER BY occurrence_id)-1,$4,$5 FROM inserted
          """,
          [ids, c.at, Ecto.UUID.dump!(id), digest, job.id]
        )

      Repo.query!(
        "UPDATE occurrences SET status='delivering',transport_expires_at=NULL WHERE id=ANY($1::uuid[])",
        [ids]
      )

      %{id: id, encoded: encoded, member: first.id}
    else
      _ ->
        ids = Enum.map(rows, &Ecto.UUID.dump!(&1.id))

        Repo.query!(
          "UPDATE occurrences SET transport_expires_at=coalesce(transport_expires_at,$2) WHERE id=ANY($1::uuid[])",
          [ids, NotificationDelivery.transport_deadline(c.at)]
        )

        :blocked
    end
  end

  def finish(id, status, delay) do
    NotificationActivation.lock!()
    MonitoringLoss.lock!()
    at = NotificationScheduler.now()

    Repo.query!(
      """
        WITH settled AS (
          UPDATE attempts a SET status=$2,finished_at=$3 FROM notification_envelope_members m
          WHERE m.envelope_id=$1 AND m.attempt_id=a.id AND a.status='started'
          RETURNING a.occurrence_id,a.started_at
        )
        UPDATE occurrences o SET status=CASE WHEN $4 THEN 'delivered' ELSE 'retrying' END,
          delivered_at=CASE WHEN $4 THEN $3 ELSE NULL END
        FROM settled s WHERE o.id=s.occurrence_id AND (o.status='delivering' OR ($4 AND o.status IN ('retrying','pending','exhausted')))
          AND ($4 OR NOT EXISTS(SELECT FROM attempts newer WHERE newer.occurrence_id=o.id AND newer.started_at>s.started_at))
      """,
      [
        Ecto.UUID.dump!(id),
        if(status == :accepted, do: "accepted", else: "failed_or_ambiguous"),
        at,
        status == :accepted
      ]
    )

    if status == :failed, do: Mondek.NotificationEnvelope.defer!(id, delay)
    {:ok, :ok}
  end
end
