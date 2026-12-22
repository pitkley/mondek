# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Sweeper do
  @moduledoc "Reconstructable freshness ticks and reference-aware history cleanup."
  use GenServer
  alias Mondek.{Repo, Monitoring, MonitoringLoss}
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
    Mondek.ConsumerState.cleanup()

    Repo.transaction(fn ->
      Mondek.NotificationActivation.lock!()
      Mondek.CorrelationDelivery.repair!()
    end)

    if rem(count, 60) == 0, do: Mondek.OperatorSessions.cleanup()

    Process.send_after(self(), :tick, 1000)
    {:noreply, count + 1}
  end

  @doc "Wake durable holds after a gate edit, including edits racing Oban's snooze commit."
  defdelegate wake_held_notifications(at), to: Mondek.NotificationScheduler, as: :wake

  @doc "Run one pass of independently committed history cleanup steps."
  defdelegate sweep(at, limit \\ 1000), to: Mondek.RetentionSweeper
end
