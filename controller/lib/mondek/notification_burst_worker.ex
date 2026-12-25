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
  def perform(job), do: NotificationQueues.dispatch(job, fn -> run(job, 3, 0) end)

  defp run(job, left, backoff_us) do
    id = Ecto.UUID.dump!(job.args["burst_id"])

    case Repo.query!("SELECT receipt,settled_at FROM notification_bursts WHERE id=$1", [id]).rows do
      [[_, settled]] when not is_nil(settled) ->
        :ok

      [[_, nil]] ->
        settle(id)

      [] ->
        case NotificationBurst.admit(job, backoff_us) do
          {:ok, {:send, encoded}} ->
            status =
              case NotificationDelivery.deliver_named(encoded) do
                {:ok, {{_, code, _}, _, _}} when code in 200..299 -> "accepted"
                _ -> "failed"
              end

            record(id, job.id, status)
            settle(id)

          {:ok, :contended} when left > 0 ->
            delay = 49 + :rand.uniform(101)
            Process.sleep(delay)
            run(job, left - 1, delay * 1000)

          {:ok, why} when why in [:changed, :stale] ->
            :ok

          {:error, :stale_window} ->
            :ok

          _ ->
            {:snooze, 1}
        end
    end
  end

  def record(id, job, status) do
    Repo.query!(
      "UPDATE notification_bursts SET receipt=$3 WHERE id=$1 AND job_id=$2 AND receipt IS NULL AND settled_at IS NULL",
      [id, job, status]
    )
  end

  defp settle(id) do
    case NotificationBurst.settle(id) do
      {:ok, :done} -> :ok
      _ -> {:snooze, 1}
    end
  end
end
