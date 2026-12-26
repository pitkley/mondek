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

  def p95(values), do: Enum.at(Enum.sort(values), div(95 * length(values) - 1, 100))

  def drive(pending, :independent, send_rows) do
    pending
    |> Task.async_stream(
      fn {due, row} ->
        Process.sleep(max(0, due - now()))
        report(due, [row], send_rows, :independent)
      end,
      max_concurrency: 8
    )
    |> Enum.map(fn {:ok, result} -> result end)
  end

  def drive([], :single, _), do: []

  def drive([{due, _} | _] = pending, :single, send_rows) do
    # Model the runner spool in sequence order. These fixed-size reports
    # always fit the byte limit even when a full 32 are ready.
    Process.sleep(max(0, due - now()))
    at = now()
    ready = pending |> Enum.take(32) |> Enum.take_while(fn {t, _} -> t <= at end)
    rows = Enum.map(ready, &elem(&1, 1))
    true = byte_size(Jason.encode!(rows)) <= 240_000
    result = report(due, rows, send_rows, :single)
    rest = Enum.drop(pending, length(rows))
    if rest != [], do: Process.sleep(100)
    [result | drive(rest, :single, send_rows)]
  end

  defp report(due, rows, send_rows, layout) do
    started = now()

    Process.put(:report_times, %{
      runner_us: 0,
      assignment_us: 0,
      other_sql_us: 0,
      count: length(rows),
      start_lag_ms: started - due,
      due: due
    })

    send_rows.(rows)
    base = if layout == :single, do: started, else: due
    Map.put(Process.delete(:report_times), :latency_ms, now() - base)
  end

  defp now, do: System.monotonic_time(:millisecond)

  def observe do
    for kind <- [:heartbeat, :database], do: Task.async(fn -> sample(kind, now(), []) end)
  end

  def stop(tasks, start) do
    for task <- tasks, do: send(task.pid, :stop)

    for events <- Task.await_many(tasks),
        {at, kind, value} <- events,
        do: [at - start, kind, value]
  end

  defp sample(kind, last, events) do
    receive do
      :stop -> Enum.reverse(events)
    after
      10 ->
        at = now()
        events = if at - last >= 30, do: [{at, kind, at - last} | events], else: events

        events =
          if kind == :database do
            waits =
              Mondek.Repo.query!("""
              SELECT pid,wait_event,pg_blocking_pids(pid)
              FROM pg_stat_activity WHERE datname=current_database() AND pid<>pg_backend_pid()
              AND state='active' AND (wait_event_type='Lock' OR wait_event LIKE 'WAL%')
              """).rows

            if waits == [], do: events, else: [{now(), :waits, waits} | events]
          else
            events
          end

        sample(kind, at, events)
    end
  end

  def start(owner, start_ms) do
    Process.put(:burst_origin, System.convert_time_unit(start_ms, :millisecond, :native))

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
    Process.put(:burst_measure, {phase, at, 0, 0, [], nil})
  end

  def measure(_, m, meta, _) do
    if state = Process.get(:burst_measure) do
      finished = System.monotonic_time()
      {phase, at, n, q, statements, backend} = state
      origin = Process.get(:burst_origin)
      backend = backend || backend_pid(meta.result)
      q = q + m.total_time

      statement = %{
        ordinal: n + 1,
        end_us: us(finished - origin),
        total_us: us(m.total_time),
        queue_us: us(Map.get(m, :queue_time, 0)),
        decode_us: us(Map.get(m, :decode_time, 0))
      }

      statements = [statement | statements]

      if meta.query in ["commit", "rollback", "COMMIT", "ROLLBACK"] do
        elapsed = finished - at

        sample = %{
          phase: phase,
          start_us: us(at - origin),
          backend: backend,
          statements: Enum.reverse(statements),
          outcome: meta.query,
          queries: n + 1,
          lock_us: us(elapsed),
          sql_us: us(q),
          other_us: us(elapsed - q)
        }

        Process.put(:burst_samples, [sample | Process.get(:burst_samples)])
        Process.delete(:burst_measure)
      else
        Process.put(:burst_measure, {phase, at, n + 1, q, statements, backend})
      end
    end
  end

  defp backend_pid({:ok, %Postgrex.Result{connection_id: pid}}), do: pid
  defp backend_pid(_), do: nil

  defp us(t), do: System.convert_time_unit(t, :native, :microsecond)

  def finish do
    samples = Process.delete(:burst_samples) |> Enum.reverse()

    for phase <- [:freeze, :settle] do
      true = Enum.any?(samples, &(&1.phase == phase and &1.outcome in ["commit", "COMMIT"]))
    end

    samples
  end
end
