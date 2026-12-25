# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationCaseProbe do
  @moduledoc "Offer a parked anchor to the exact case path without direct fallback."
  use Oban.Worker,
    queue: :notifications,
    max_attempts: 100,
    unique: [period: :infinity, states: [:available, :scheduled, :executing, :retryable]]

  alias Mondek.{NotificationQueues, NotificationEnvelope, Occurrence, Repo}

  def tick do
    for [id] <-
          Repo.query!("""
            SELECT DISTINCT ON (cm.case_id,m.recipient,m.endpoint,anchor.projection->>'revision',anchor.destination,m.definition->>'transport') m.occurrence_id::text
            FROM notification_window_members m
            JOIN occurrences anchor ON anchor.id=m.occurrence_id
            JOIN correlation_memberships cm ON cm.incident_id=m.incident_id AND cm.ended_at IS NULL
            JOIN correlation_cases c ON c.id=cm.case_id AND c.batching_enabled
            WHERE m.due_at IS NOT NULL AND NOT m.release_pending
              AND anchor.status='pending' AND anchor.projection->>'exact_case_eligible'='true'
              AND anchor.transport_expires_at IS NULL AND anchor.held_job_id IS NULL
              AND EXISTS(SELECT FROM correlation_memberships peer JOIN occurrences o
                ON (o.incident_id=peer.incident_id OR o.condition_incident_id=peer.condition_incident_id)
                WHERE peer.case_id=c.id AND peer.ended_at IS NULL AND peer.id<>cm.id AND o.status='pending'
                  AND o.projection->>'endpoint'=m.endpoint AND o.projection->>'recipient'=m.recipient
                  AND o.destination=anchor.destination AND o.message_version=1
                  AND o.transport_expires_at IS NULL AND o.held_job_id IS NULL
                  AND o.projection->>'revision'=anchor.projection->>'revision'
                  AND o.projection->>'exact_case_eligible'='true'
                  AND o.projection->>'purpose'='failure' AND o.projection->>'delivery_class'='routine'
                  AND o.projection->>'protected'='false' AND o.projection->>'episode' IS NULL
                  AND o.payload-'occurrence_id'=anchor.payload-'occurrence_id'
                  AND NOT EXISTS(SELECT FROM notification_window_members x WHERE x.occurrence_id=o.id
                    AND (x.release_pending OR x.frozen OR (x.due_at IS NULL AND NOT x.case_taken))))
            ORDER BY cm.case_id,m.recipient,m.endpoint,anchor.projection->>'revision',anchor.destination,m.definition->>'transport',m.first_at,m.occurrence_id LIMIT 50
          """).rows do
      args = %{"occurrence_id" => id}
      Oban.insert!(new(args, queue: NotificationQueues.queue(args), priority: 3))
    end
  end

  @impl true
  def perform(%{args: %{"receipt" => _}} = job), do: Mondek.RoutedNotificationWorker.perform(job)

  def perform(job) do
    NotificationQueues.dispatch(job, fn ->
      case Repo.get(Occurrence, job.args["occurrence_id"]) do
        %Occurrence{status: "pending", collection_revision: rev} = row when not is_nil(rev) ->
          case NotificationEnvelope.candidates(row) do
            [] -> :ok
            peers -> Mondek.RoutedNotificationWorker.group(job, row, peers, :routine)
          end

        _ ->
          :ok
      end
    end)
  end

  # All native owners and the case are already locked. Never take a
  # release-pending child or a frozen member away from its closer.
  def lock!(rows, leader) do
    ids = Enum.map(rows, &Ecto.UUID.dump!(&1.id))

    Repo.query!(
      """
      SELECT w.id FROM notification_windows w WHERE w.id IN
        (SELECT window_id FROM notification_window_members WHERE occurrence_id=ANY($1))
      ORDER BY partition_key,id FOR UPDATE
      """,
      [ids]
    )

    excluded =
      Repo.query!(
        """
        SELECT occurrence_id::text,release_pending OR frozen OR (due_at IS NULL AND NOT case_taken)
        FROM notification_window_members WHERE occurrence_id=ANY($1)
        ORDER BY obligation_id FOR UPDATE
        """,
        [ids]
      ).rows
      |> Enum.filter(&List.last/1)
      |> MapSet.new(&hd/1)

    if MapSet.member?(excluded, leader), do: Repo.rollback(:busy)
    Enum.reject(rows, &MapSet.member?(excluded, &1.id))
  end

  def take!(admitted, id) do
    tokens = Enum.map(admitted, fn {_, a} -> Ecto.UUID.dump!(a.id) end)

    Repo.query!("UPDATE notification_claims SET kind='case',claimant=$1 WHERE token=ANY($2)", [
      Ecto.UUID.dump!(id),
      tokens
    ])

    ids = for {o, _} <- admitted, do: Ecto.UUID.dump!(o.id)

    moved =
      Repo.query!(
        """
          UPDATE notification_window_members SET state='ended',case_taken=true,due_at=NULL
          WHERE occurrence_id=ANY($1) AND due_at IS NOT NULL AND NOT release_pending AND NOT frozen
          RETURNING window_id,job_id,occurrence_id
        """,
        [ids]
      ).rows

    if moved != [] do
      Repo.query!(
        "UPDATE occurrences SET collection_revision=NULL,collection_dirty=false WHERE id=ANY($1)",
        [Enum.map(moved, &List.last/1)]
      )

      Repo.query!(
        "UPDATE oban_jobs SET scheduled_at=statement_timestamp()+interval '30 seconds' WHERE id=ANY($1) AND state='scheduled'",
        [Enum.map(moved, &Enum.at(&1, 1))]
      )

      Repo.query!(
        """
          UPDATE notification_windows w SET generation=generation+1,
            state=CASE WHEN EXISTS(SELECT FROM notification_window_members m WHERE m.window_id=w.id AND m.state='waiting')
              THEN state ELSE 'empty' END WHERE id=ANY($1)
        """,
        [Enum.map(moved, &hd/1)]
      )
    end
  end
end
