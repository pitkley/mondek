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
  require Mondek.Repo
  alias Mondek.{NotificationCaseProbe, Repo}

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    send(self(), :probe)

    {:ok, %{listening: false, timer: nil, probe: %NotificationCaseProbe{}, running: nil},
     {:continue, :scan}}
  end

  @impl true
  def handle_continue(:scan, state) do
    listening = state.listening or Oban.Notifier.listen(Oban, :mondek_due) == :ok
    delay = scan_delay()
    {:noreply, %{state | listening: listening, timer: :erlang.start_timer(delay, self(), :scan)}}
  end

  defp scan_delay do
    wake(now())
    Mondek.NotificationComparison.tick()
    Mondek.NotificationRoutingHealth.tick()
    Mondek.NotificationCollection.tick()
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

  # Discovery and Oban insertion can both block. Only one supervised task
  # runs per scheduler and only its completion arms the next probe.
  @impl true
  def handle_info(:probe, %{running: nil, probe: cursor} = state) do
    owner = self()

    case Task.Supervisor.start_child(Mondek.NotificationProbeTasks, fn ->
           send(owner, {:probed, self(), NotificationCaseProbe.tick(cursor)})
         end) do
      {:ok, pid} ->
        {:noreply, %{state | running: {pid, Process.monitor(pid)}}}

      {:error, :max_children} ->
        # A previous scheduler generation still owns the only slot.
        Process.send_after(self(), :probe, 1000)
        {:noreply, state}
    end
  end

  def handle_info({:probed, pid, cursor}, %{running: {pid, ref}} = state) do
    Process.demonitor(ref, [:flush])
    Process.send_after(self(), :probe, cursor.delay)
    {:noreply, %{state | running: nil, probe: cursor}}
  end

  def handle_info({:DOWN, ref, :process, pid, _}, %{running: {pid, ref}} = state) do
    Process.send_after(self(), :probe, 8000)
    {:noreply, %{state | running: nil}}
  end

  def handle_info({:timeout, timer, :scan}, %{timer: timer} = state),
    do: {:noreply, state, {:continue, :scan}}

  def handle_info({:timeout, _, :scan}, state), do: {:noreply, state}

  def handle_info({:notification, :mondek_due, _}, state) do
    :erlang.cancel_timer(state.timer)
    {:noreply, state, {:continue, :scan}}
  end

  def now do
    [[at]] = Repo.cached_query!("SELECT clock_timestamp()").rows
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

  # The acknowledgement writer already holds the incident and occurrence
  # locks. Park never-started, immediately available individual failures here
  # so a large set of acknowledgements does not occupy the receiver even
  # once. Leave executing jobs, receipts, retries, and shared decisions to
  # native admission. SKIP LOCKED lets a concurrent dispatch take that path.
  def acknowledged!(incident, at, until) do
    Repo.query!(
      """
      WITH waiting AS MATERIALIZED (
        SELECT o.id, j.id AS job_id, o.gate_revision FROM occurrences o
        JOIN oban_jobs j ON j.args @> jsonb_build_object('occurrence_id',o.id::text)
        WHERE o.incident_id=$1 AND o.attention_revision=$2 AND o.status='pending'
          AND o.projection->>'purpose'='failure' AND o.message_version=1
          AND o.transport_expires_at IS NULL AND o.held_job_id IS NULL AND o.collection_revision IS NULL
          AND j.worker='Mondek.RoutedNotificationWorker' AND j.state='available'
          AND j.attempt=0 AND NOT (j.args ? 'receipt')
        FOR UPDATE OF j SKIP LOCKED
      ), parked AS (
        UPDATE oban_jobs j SET state='scheduled', scheduled_at=$3,
          args=j.args || jsonb_build_object('mondek_hold_revision', w.gate_revision)
        FROM waiting w WHERE j.id=w.job_id RETURNING w.*
      )
      UPDATE occurrences o SET held_job_id=p.job_id, processed_revision=p.gate_revision,
        hold_reasons=ARRAY['acknowledgement'], next_due_at=$4
      FROM parked p WHERE o.id=p.id
      """,
      [
        Ecto.UUID.dump!(incident.id),
        incident.attention_revision,
        until || DateTime.add(at, 86_400),
        until
      ]
    )
  end

  # Bind the job to the exact version that held it, including a successor
  # reached via the original obligation. Control edits after this commit
  # invalidate the recorded revision even before Oban commits the snooze.
  def routed_result(_, nil, result), do: result

  def routed_result(c, job, :held) do
    fact = c.row.projection["fact"]
    gates = for %{fact: ^fact} = gate <- c.gates, do: gate
    reasons = Enum.uniq(Enum.map(gates, & &1.reason))
    reasons = if reasons == [], do: ["routing_support"], else: reasons
    deadlines = for %{until: %DateTime{} = until} <- gates, do: until
    due = Enum.min(deadlines, DateTime, fn -> nil end)

    args =
      Map.merge(job.args, %{
        "occurrence_id" => c.row.id,
        "mondek_hold_revision" => c.row.gate_revision
      })

    # Never overwrite a newer execution or a receipt awaiting persistence.
    result =
      Repo.query!(
        """
        UPDATE oban_jobs SET args=$1
        WHERE id=$2 AND worker='Mondek.RoutedNotificationWorker' AND args=$3
          AND attempted_at IS NOT DISTINCT FROM $4
          AND state IN ('available','executing','scheduled','retryable')
        """,
        [args, job.id, job.args, job.attempted_at]
      )

    if result.num_rows != 1, do: Repo.rollback(:stale_job)
    record!(c.row, job, c.at, reasons, due, false)

    seconds =
      if due, do: max(1, ceil(DateTime.diff(due, c.at, :microsecond) / 1_000_000)), else: 86_400

    {:held, min(seconds, 86_400)}
  end

  # Oban can release a timed snooze itself before the scheduler runs. Clear
  # that hold before transport so a later edit cannot shorten retry backoff.
  def routed_result(
        _,
        %{args: %{"mondek_hold_revision" => revision, "occurrence_id" => id}} = job,
        result
      ) do
    Repo.query!(
      """
      UPDATE occurrences SET held_job_id=NULL,next_due_at=NULL,hold_reasons=NULL
      WHERE id=$1 AND held_job_id=$2 AND processed_revision=$3
      """,
      [Ecto.UUID.dump!(id), job.id, revision]
    )

    result
  end

  def routed_result(_, _, result), do: result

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
            AND ((j.worker = 'Mondek.NotificationWorker' AND o.projection IS NULL)
              OR (j.worker = 'Mondek.RoutedNotificationWorker' AND o.projection IS NOT NULL
                  AND NOT (j.args ? 'receipt')))
            AND j.args->>'occurrence_id' = o.id::text
            AND j.args->>'mondek_hold_revision' = o.processed_revision::text
          ORDER BY o.next_due_at, o.id LIMIT 1000 FOR UPDATE OF o, j SKIP LOCKED
        ), released AS (
          UPDATE oban_jobs j SET scheduled_at = $1, state = 'available',
            args = CASE WHEN j.worker = 'Mondek.RoutedNotificationWorker'
                   THEN j.args - 'mondek_hold_revision' ELSE j.args END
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
