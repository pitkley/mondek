# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationStagingWorker do
  @moduledoc """
  Durable handoff from a live transition or a later eligibility check.
  A replay uses the same obligations. No receiver I/O runs on this queue.
  """
  use Oban.Worker, queue: :notification_staging, max_attempts: 20
  alias Mondek.{NotificationPolicy, NotificationQualification, Repo}

  def enqueue!(event) do
    # Capture and comparison already own the decision row. A concurrent
    # change after the worker reads its version needs exactly one more pass.
    id = Ecto.UUID.dump!(event)

    [[kind, active]] =
      Repo.query!(
        """
          UPDATE notification_decision_work w SET staging_version=staging_version+1
          WHERE event_id=$1 RETURNING kind, EXISTS (
            SELECT FROM oban_jobs WHERE id=w.staging_job AND state IN ('available','scheduled','executing','retryable'))
        """,
        [id]
      ).rows

    unless active do
      queue = if kind == "monitoring", do: :monitoring_staging, else: :notification_staging
      job = new(%{event_id: event}, queue: queue) |> Oban.insert!()

      Repo.query!("UPDATE notification_decision_work SET staging_job=$2 WHERE event_id=$1", [
        id,
        job.id
      ])
    end
  end

  @impl true
  def perform(%Oban.Job{id: job, args: %{"event_id" => event}}) do
    id = Ecto.UUID.dump!(event)

    case Repo.query!(
           "SELECT policy_revision,staging_version FROM notification_decision_work WHERE event_id=$1 AND staging_job=$2",
           [id, job]
         ).rows do
      [[revision, version]] ->
        case stage(event, revision) do
          :ok ->
            case Repo.query!(
                   "UPDATE notification_decision_work SET staging_job=NULL WHERE event_id=$1 AND staging_job=$2 AND staging_version=$3",
                   [id, job, version]
                 ).num_rows do
              1 -> :ok
              0 -> {:snooze, 0}
            end

          other ->
            other
        end

      [] ->
        :ok
    end
  end

  defp stage(event, revision) do
    if NotificationPolicy.live?(revision) and NotificationPolicy.live?() do
      case NotificationQualification.stage(event) do
        {:ok, _} -> :ok
        {:error, :stale_notification_config} -> {:snooze, 1}
        {:error, :unknown_event} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      :ok
    end
  end
end
