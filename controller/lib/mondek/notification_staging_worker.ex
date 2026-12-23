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
    new(%{event_id: event}) |> Oban.insert!()
  end

  @impl true
  def perform(%Oban.Job{args: %{"event_id" => event}}) do
    case Repo.query!(
           "SELECT policy_revision FROM notification_decision_work WHERE event_id=$1",
           [Ecto.UUID.dump!(event)]
         ).rows do
      [[revision]] ->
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

      [] ->
        :ok
    end
  end
end
