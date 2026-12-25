# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationBurstWorker do
  @moduledoc "Routine endpoint closer. A durable admission never authorizes a second call."
  use Oban.Worker, queue: :notifications, max_attempts: 100

  alias Mondek.{
    NotificationBurst,
    NotificationDelivery,
    NotificationQueues,
    NotificationTransactions,
    Repo
  }

  @impl true
  def timeout(_), do: 90_000

  def enqueue!(key, generation) do
    args = %{"burst_id" => Ecto.UUID.load!(key), "generation" => generation}
    job = Oban.insert!(new(args, queue: NotificationQueues.queue(args), priority: 0))

    Repo.query!(
      "UPDATE notification_windows SET closer_job=$2,queued_generation=generation WHERE id=$1",
      [key, job.id]
    )

    job
  end

  def schedule!(key) do
    for [g] <-
          Repo.query!(
            "SELECT generation FROM notification_windows WHERE id=$1 AND state='sealed' AND NOT EXISTS(SELECT FROM notification_bursts WHERE id=$1) FOR UPDATE",
            [key]
          ).rows,
        do: enqueue!(key, g)
  end

  def repair do
    NotificationTransactions.transaction(:routine, fn ->
      for [id, g] <-
            Repo.query!("""
              SELECT w.id,w.generation FROM notification_windows w
              LEFT JOIN oban_jobs j ON j.id=w.closer_job
              LEFT JOIN notification_bursts b ON b.id=w.id
              WHERE w.state='sealed' AND NOT w.repair_done AND b.settled_at IS NULL AND
                (w.queued_generation IS DISTINCT FROM w.generation OR j.id IS NULL OR
                 j.state NOT IN ('available','scheduled','executing','retryable'))
              ORDER BY w.id LIMIT 25 FOR UPDATE OF w SKIP LOCKED
            """).rows,
          do: enqueue!(id, g)
    end)
  end

  @impl true
  def perform(job),
    do:
      NotificationQueues.dispatch(job, fn ->
        run(job, 3, 0, System.monotonic_time(:millisecond) + timeout(job) - 30_000 - 10_000)
      end)

  defp run(job, left, backoff_us, stop) do
    id = Ecto.UUID.dump!(job.args["burst_id"])

    case Repo.query!("SELECT receipt,settled_at FROM notification_bursts WHERE id=$1", [id]).rows do
      [[_, settled]] when not is_nil(settled) ->
        :ok

      [[_, nil]] ->
        settle(id)

      [] ->
        case NotificationBurst.admit(job, backoff_us, 262_144, stop) do
          {:ok, {:send, encoded}} ->
            result = send_once(encoded)
            record_result(id, job.id, result, 1)

            if result == :transient and System.monotonic_time(:millisecond) + 1000 < stop do
              Process.sleep(1000)

              if NotificationBurst.retry(id, job, encoded, stop) == {:ok, :send} do
                record_result(id, job.id, send_once(encoded), 2)
              end
            end

            settle(id)

          {:ok, :contended} when left > 0 ->
            delay = 49 + :rand.uniform(101)
            Process.sleep(delay)
            run(job, left - 1, delay * 1000, stop)

          {:ok, why} when why in [:changed, :stale] ->
            :ok

          {:error, :stale_window} ->
            :ok

          _ ->
            {:snooze, 1}
        end
    end
  end

  defp send_once(%{destination: "webhook:" <> _} = encoded),
    do:
      if(NotificationDelivery.available?(encoded),
        do: Mondek.WebhookNotification.deliver(encoded, :burst),
        else: {:failed, 30}
      )

  defp send_once(encoded) do
    case NotificationDelivery.deliver_named(encoded) do
      {:ok, :smtp} ->
        :accepted

      {:error, reason} when reason in [:smtp_connection_refused, :smtp_timeout_or_ambiguous] ->
        :transient

      _ ->
        {:failed, 30}
    end
  end

  defp record_result(id, job, result, number) do
    wait =
      case result do
        {:failed, seconds} -> max(30 * number, seconds)
        _ -> 30 * number
      end

    updated =
      Repo.query!(
        """
          UPDATE notification_bursts SET receipt=$3,
            retry_at=CASE WHEN $4 THEN statement_timestamp()+interval '1 second' END,
            fallback_at=statement_timestamp()+$5::integer*interval '1 second'
          WHERE id=$1 AND job_id=$2 AND receipt IS NULL AND settled_at IS NULL
            AND (retry_id IS NULL)=$6
        """,
        [
          id,
          job,
          if(result == :accepted, do: "accepted", else: "failed"),
          result == :transient and number == 1,
          wait,
          number == 1
        ]
      )

    if updated.num_rows == 0 and result == :accepted, do: late_acceptance(id, job, number)
  end

  @doc false
  def record(id, job, "accepted"), do: record_result(id, job, :accepted, 1)
  def record(id, job, "failed"), do: record_result(id, job, {:failed, 30}, 1)

  # Direct admission takes these same assignment locks. Do not release any
  # newer token or rewrite the successor's state when recording old evidence.
  defp late_acceptance(id, job, number) do
    Repo.transaction(fn ->
      Repo.query!(
        """
        SELECT id FROM assignments WHERE id IN
          (SELECT i.assignment_id FROM incidents i JOIN notification_window_members m
           ON i.id=m.incident_id WHERE m.window_id=$1 AND m.frozen)
        ORDER BY id FOR UPDATE
        """,
        [id]
      )

      updated =
        Repo.query!(
          """
            UPDATE notification_bursts SET receipt='accepted',
              possible_duplicate=EXISTS(
                SELECT FROM notification_burst_links l JOIN attempts a ON a.id=l.attempt_id
                  JOIN occurrences o ON o.id=a.occurrence_id JOIN occurrences other USING(obligation_id)
                  JOIN attempts later ON later.occurrence_id=other.id
                WHERE l.burst_id=$1 AND NOT EXISTS
                  (SELECT FROM notification_burst_links b WHERE b.attempt_id=later.id AND b.burst_id=$1))
            WHERE id=$1 AND job_id=$2 AND settled_at IS NOT NULL AND receipt IS NULL AND (retry_id IS NULL)=$3
          """,
          [id, job, number == 1]
        )

      if updated.num_rows == 1 do
        Repo.query!(
          """
            WITH accepted AS (
              UPDATE attempts SET status='accepted',finished_at=statement_timestamp()
              WHERE id IN (SELECT attempt_id FROM notification_burst_links WHERE burst_id=$1 AND call_number=$2)
              RETURNING occurrence_id
            )
            UPDATE occurrences o SET status='delivered',delivered_at=statement_timestamp()
            WHERE id IN (SELECT occurrence_id FROM accepted) AND status='retrying'
              AND NOT EXISTS(SELECT FROM notification_claims c WHERE c.obligation_id=o.obligation_id)
          """,
          [id, number]
        )
      end
    end)
  end

  defp settle(id) do
    case NotificationBurst.settle(id) do
      {:ok, :done} -> :ok
      _ -> {:snooze, 1}
    end
  end
end
