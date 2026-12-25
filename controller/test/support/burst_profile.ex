# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.BurstProfile do
  @moduledoc false
  # The worker process owns all queries through commit. Never retain SQL,
  # parameters or receiver payloads in the measurement.
  def watch_reports do
    owner = self()
    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach({__MODULE__, owner}) end)
    key = {__MODULE__, :reports, self()}
    :ok = :telemetry.attach(key, [:mondek, :repo, :query], &__MODULE__.report_query/4, nil)
    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(key) end)
  end

  def report_query(_, m, meta, _) do
    if row = Process.get(:report_times) do
      field =
        cond do
          meta.source == "runners" and String.contains?(meta.query, "FOR NO KEY UPDATE") ->
            :runner_us

          meta.source == "assignments" and String.contains?(meta.query, "FOR UPDATE") ->
            :assignment_us

          true ->
            :other_sql_us
        end

      Process.put(:report_times, Map.update!(row, field, &(&1 + us(m.total_time))))
    end
  end

  def report(due, fun) do
    Process.put(:report_times, %{
      runner_us: 0,
      assignment_us: 0,
      other_sql_us: 0,
      start_lag_ms: System.monotonic_time(:millisecond) - due
    })

    fun.()
    Map.put(Process.delete(:report_times), :latency_ms, System.monotonic_time(:millisecond) - due)
  end

  def start(owner) do
    :ok =
      :telemetry.attach_many(
        {__MODULE__, owner},
        [[:mondek, :burst, :locking], [:mondek, :repo, :query]],
        &__MODULE__.measure/4,
        self()
      )

    Process.put(:burst_samples, [])
  end

  def measure(_, _, _, pid) when pid != self(), do: :ok

  def measure([:mondek, :burst, :locking], %{at: at}, %{phase: phase}, _) do
    Process.put(:burst_measure, {phase, at, 0, 0})
  end

  def measure(_, m, meta, _) do
    if state = Process.get(:burst_measure) do
      {phase, at, n, q} = state
      q = q + m.total_time

      if meta.query in ["commit", "rollback", "COMMIT", "ROLLBACK"] do
        elapsed = System.monotonic_time() - at

        sample = %{
          phase: phase,
          outcome: meta.query,
          queries: n + 1,
          lock_us: us(elapsed),
          sql_us: us(q),
          other_us: us(elapsed - q)
        }

        Process.put(:burst_samples, [sample | Process.get(:burst_samples)])
        Process.delete(:burst_measure)
      else
        Process.put(:burst_measure, {phase, at, n + 1, q})
      end
    end
  end

  defp us(t), do: System.convert_time_unit(t, :native, :microsecond)

  def finish do
    samples = Process.delete(:burst_samples) |> Enum.reverse()
    IO.puts("Burst timings " <> Jason.encode!(samples))

    for phase <- [:freeze, :settle] do
      true = Enum.any?(samples, &(&1.phase == phase and &1.outcome in ["commit", "COMMIT"]))
    end

    samples
  end
end
