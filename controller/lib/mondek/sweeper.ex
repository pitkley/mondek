# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Sweeper do
  @moduledoc "Reconstructable freshness ticks and reference-aware history cleanup."
  use GenServer
  import Ecto.Query
  alias Mondek.{Repo, Monitoring, MonitoringLoss, Occurrence}
  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def init(_),
    do:
      (
        Process.send_after(self(), :tick, 1000)
        {:ok, 0}
      )

  def handle_info(:tick, count) do
    at = Monitoring.now()
    Mondek.MaintenanceSchedules.refill_due(at)
    MonitoringLoss.reconcile(at)
    Monitoring.notify()
    wake_held_notifications(Monitoring.now())
    Mondek.ConsumerState.cleanup()
    Repo.transaction(fn -> Mondek.CorrelationDelivery.repair!() end)

    if rem(count, 60) == 0, do: Mondek.OperatorSessions.cleanup()

    Process.send_after(self(), :tick, 1000)
    {:noreply, count + 1}
  end

  @doc "Wake durable holds after a gate edit, including edits racing Oban's snooze commit."
  def wake_held_notifications(at) do
    result =
      Repo.transaction(fn ->
        candidates =
          Repo.all(
            from j in Oban.Job,
              join: o in Occurrence,
              on: fragment("?->>'occurrence_id'", j.args) == type(o.id, :string),
              where:
                j.worker == "Mondek.NotificationWorker" and
                  j.state in ["scheduled", "retryable"] and
                  o.status not in ["delivered", "exhausted", "suppressed"] and
                  fragment("(?->>'mondek_hold_revision') IS NOT NULL", j.args) and
                  fragment("(?->>'mondek_hold_revision')::bigint", j.args) != o.gate_revision,
              order_by: j.id,
              limit: 1000,
              select: j.id
          )

        Repo.update_all(
          from(j in Oban.Job,
            where: j.id in ^candidates and j.state in ["scheduled", "retryable"]
          ),
          set: [scheduled_at: at, state: "available"]
        )
      end)

    if match?({:ok, {count, _}} when count > 0, result),
      do: Oban.Notifier.notify(Oban, :insert, %{"queue" => "notifications"})

    result
  end

  @doc "Run one pass of independently committed history cleanup steps."
  defdelegate sweep(at, limit \\ 1000), to: Mondek.RetentionSweeper
end
