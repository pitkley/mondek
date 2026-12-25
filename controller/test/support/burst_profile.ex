# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.BurstProfile do
  @moduledoc false
  # The worker process owns all queries through commit. Never retain SQL,
  # parameters or receiver payloads in the measurement.
  def start do
    :ok =
      :telemetry.attach_many(
        {__MODULE__, self()},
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
    :telemetry.detach({__MODULE__, self()})
    samples = Process.delete(:burst_samples) |> Enum.reverse()
    IO.puts("Burst timings " <> Jason.encode!(samples))
    true = Enum.any?(samples, &(&1.phase == :freeze and &1.outcome in ["commit", "COMMIT"]))
  end
end
