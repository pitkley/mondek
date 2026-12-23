# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationScheduler do
  @moduledoc """
  Reconcile timed holds and control edits independently of measurement arrival.
  Native wakes make existing jobs runnable. Comparison ticks lease separate
  evaluation jobs. Oban owns execution, rescue and retries.
  """
  use GenServer
  require Logger
  alias Mondek.Repo

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_), do: {:ok, %{listening: false}, {:continue, :scan}}

  @impl true
  def handle_continue(:scan, state) do
    listening = state.listening or Oban.Notifier.listen(Oban, :mondek_due) == :ok
    delay = scan_delay()
    {:noreply, %{listening: listening, timer: :erlang.start_timer(delay, self(), :scan)}}
  end

  defp scan_delay do
    wake(now())
    Mondek.NotificationComparison.tick()
    Mondek.NotificationRoutingHealth.tick()
    # Ignore overdue jobs still executing while Oban commits its snooze.
    # The next repair tick picks them up even if the revision signal was lost.
    [[delay]] =
      Repo.query!("""
      SELECT COALESCE(ceil(extract(epoch FROM (min(next_due_at) - statement_timestamp() AT TIME ZONE 'UTC')) * 1000)::bigint, 1000)
      FROM occurrences WHERE next_due_at > statement_timestamp() AT TIME ZONE 'UTC'
      """).rows

    min(1000, max(1, delay))
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning(
        "Notification scheduling interrupted (#{inspect(error.__struct__)}), retrying in one second"
      )

      1000
  end

  @impl true
  def handle_info({:timeout, timer, :scan}, %{timer: timer} = state),
    do: {:noreply, state, {:continue, :scan}}

  def handle_info({:timeout, _, :scan}, state), do: {:noreply, state}

  def handle_info({:notification, :mondek_due, _}, state) do
    :erlang.cancel_timer(state.timer)
    {:noreply, state, {:continue, :scan}}
  end

  def now do
    [[at]] = Repo.query!("SELECT clock_timestamp()").rows
    at
  end

  def record!(occurrence, job, at, reasons, due, eligible?) do
    held_job_id = if reasons && job, do: job.id
    # Gate evaluation can itself reconcile a case and advance the revision.
    # Record the same observed revision as the job to preserve that wake.
    Repo.query!(
      """
      UPDATE occurrences SET processed_revision = $7,
        held_job_id = $2, hold_reasons = $3, next_due_at = $4,
        first_eligible_at = CASE WHEN $5 THEN coalesce(first_eligible_at, $6) ELSE first_eligible_at END
      WHERE id = $1
      """,
      [
        Ecto.UUID.dump!(occurrence.id),
        held_job_id,
        reasons,
        held_job_id && due,
        eligible?,
        at,
        occurrence.gate_revision
      ]
    )
  end

  # No scheduler claim survives this statement. Concurrent reconcilers skip
  # locked rows, and rollback releases both locks without losing the deadline.
  def wake(at) do
    result =
      Repo.query!(
        """
        WITH due AS MATERIALIZED (
          SELECT o.id, j.id AS job_id FROM occurrences o
          JOIN oban_jobs j ON j.id = o.held_job_id
          WHERE o.next_due_at <= $1 AND j.state IN ('scheduled', 'retryable')
            AND j.worker = 'Mondek.NotificationWorker'
            AND j.args->>'occurrence_id' = o.id::text
            AND j.args->>'mondek_hold_revision' = o.processed_revision::text
          ORDER BY o.next_due_at, o.id LIMIT 1000 FOR UPDATE OF o, j SKIP LOCKED
        ), released AS (
          UPDATE oban_jobs j SET scheduled_at = $1, state = 'available'
          FROM due WHERE j.id = due.job_id RETURNING due.id, j.queue
        )
        UPDATE occurrences o SET held_job_id = NULL, next_due_at = NULL, hold_reasons = NULL
        FROM released WHERE o.id = released.id RETURNING released.queue
        """,
        [at]
      )

    for [queue] <- Enum.uniq(result.rows) do
      Oban.Notifier.notify(Oban, :insert, %{"queue" => queue})
    end

    {:ok, {result.num_rows, nil}}
  end
end
