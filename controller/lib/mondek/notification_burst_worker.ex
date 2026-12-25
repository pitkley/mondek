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
              WHERE w.state='sealed' AND NOT w.repair_done AND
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

    case Repo.query!(
           "SELECT repair_done FROM notification_bursts JOIN notification_windows USING(id) WHERE id=$1",
           [id]
         ).rows do
      [[true]] ->
        :ok

      [[false]] ->
        settle(id)

      [] ->
        attempt(job, id, left, backoff_us, stop)
    end
  end

  defp attempt(job, id, left, backoff_us, stop) do
    case NotificationBurst.admit(job, backoff_us, 262_144, stop) do
      {:ok, {:send, encoded}} ->
        result = send_once(encoded)
        record_result(id, job.id, result, 1)

        if result == :transient, do: retry_after(id, job, encoded, stop, 1000)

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

  # No permit or connection held during backoff. The final UPDATE rechecks
  # both the absolute admission fence and ownership after preparation.
  defp retry_after(id, job, encoded, stop, delay) do
    if System.monotonic_time(:millisecond) + delay < stop and
         Repo.query!(
           "SELECT FROM notification_bursts WHERE id=$1 AND receipt='failed' AND retry_at IS NOT NULL AND settled_at IS NULL AND admitted_at+interval '30 seconds'>clock_timestamp()+$2::integer*interval '1 millisecond'",
           [id, delay]
         ).num_rows == 1 do
      Process.sleep(delay)

      case NotificationBurst.retry(id, job, encoded, stop) do
        {:ok, :send} ->
          record_result(id, job.id, send_once(encoded), 2)

        {:error, why} when why in [:busy, :budget, :notification_lock_timeout] ->
          retry_after(id, job, encoded, stop, 49 + :rand.uniform(101))

        _ ->
          :ok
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

  # Publish the receipt and reopen repair atomically before trying any
  # assignment. A crash or busy owner only postpones reconciliation.
  defp late_acceptance(id, job, number) do
    {:ok, pending} =
      Repo.transaction(fn ->
        Repo.query!("SELECT id FROM notification_windows WHERE id=$1 FOR UPDATE", [id])

        Repo.query!(
          """
          WITH accepted AS (
            UPDATE notification_bursts SET receipt='accepted'
            WHERE id=$1 AND job_id=$2 AND settled_at IS NOT NULL AND receipt IS NULL AND (retry_id IS NULL)=$3
            RETURNING id
          )
          UPDATE notification_windows SET repair_done=false WHERE id IN (SELECT id FROM accepted)
          """,
          [id, job, number == 1]
        ).num_rows == 1
      end)

    if pending, do: settle(id)
  end

  defp settle(id) do
    case NotificationBurst.settle(id) do
      {:ok, :done} -> :ok
      _ -> {:snooze, 1}
    end
  end
end
