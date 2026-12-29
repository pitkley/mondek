# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule NotificationIngestion do
  @moduledoc """
  One independent runner submitting fresh OK evidence during a queue profile.
  Measures controller ingestion including commit, excluding HTTP and report construction.
  """
  alias Mondek.{Assignment, Configuration, Inventory, Monitoring, Repo, ResultStream}

  @period_ms 100

  def start do
    :test = Mix.env()
    start(seed!())
  end

  def start({runner, assignment}) do
    :test = Mix.env()

    Task.async(fn ->
      handler = {__MODULE__, self()}
      :ok = :telemetry.attach(handler, [:mondek, :repo, :query], &__MODULE__.checkout/4, self())

      try do
        run(runner, assignment, 1, [])
      after
        :telemetry.detach(handler)
      end
    end)
  end

  def stop(task) do
    send(task.pid, :stop)
    samples = Task.await(task, 30_000)

    %{
      requests: length(samples),
      errors: Enum.count(samples, &(not is_nil(&1.error))),
      p50_latency_ms: percentile(samples, :latency_ms, 0.50),
      max_latency_ms: percentile(samples, :latency_ms, 1.0),
      p95_latency_ms: percentile(samples, :latency_ms, 0.95),
      p95_checkout_ms: percentile(samples, :checkout_ms, 0.95),
      samples: samples
    }
  end

  # Ecto emits the transaction checkout in the calling process. Exclude all
  # queue workers, and never report missing instrumentation as zero wait.
  def checkout(
        _,
        times,
        %{query: query},
        pid
      )
      when pid == self() and
             query in [
               "SELECT generation,file_revision FROM notification_activation FOR SHARE",
               "SELECT pg_advisory_xact_lock_shared(774022)"
             ] do
    Process.put(
      :activation_ns,
      Process.get(:activation_ns, 0) +
        System.convert_time_unit(times.query_time, :native, :nanosecond)
    )

    checkout(nil, times, %{}, pid)
  end

  def checkout(_, times, %{query: "SELECT pg_advisory_xact_lock" <> _ = query}, pid)
      when pid == self() do
    if String.contains?(query, "774015") or String.contains?(query, "774016") do
      Process.put(:loss_lock, Process.get(:loss_lock, 0) + times.query_time)
    end

    checkout(nil, times, %{}, pid)
  end

  def checkout(_, %{queue_time: wait}, _, pid) when pid == self() do
    Process.put(__MODULE__, Process.get(__MODULE__, 0) + wait)
  end

  def checkout(_, _, _, _), do: :ok

  defp run(runner, assignment, sequence, samples) do
    started = System.monotonic_time(:millisecond)
    sample = measure(runner, assignment, sequence)
    samples = [sample | samples]
    delay = max(0, started + @period_ms - System.monotonic_time(:millisecond))

    receive do
      :stop -> Enum.reverse(samples)
    after
      delay ->
        # Ingestion alone doesn't establish control contact. Refresh it outside
        # the timed section so long runs cannot trigger loss notifications.
        if rem(sequence, 200) == 0, do: register!(runner)
        run(runner, assignment, sequence + 1, samples)
    end
  end

  def urgent!({runner, assignment}, sequence \\ 1) do
    nil = ingest(report(runner, assignment, sequence, "CRIT"))
  end

  defp report(runner, assignment, sequence, health) do
    now = Monitoring.iso(Monitoring.now())

    report = %{
      "id" => Ecto.UUID.generate(),
      "installation_id" => runner["installation_id"],
      "session_id" => runner["session_id"],
      "assignment_id" => assignment,
      "generation" => 1,
      "sequence" => sequence,
      "started_at" => now,
      "evaluated_at" => now,
      "complete" => true,
      "diagnostic" => "",
      "results" => [
        %{"key" => "probe", "health" => health, "summary" => "Queue profile", "source_at" => now}
      ]
    }

    Map.put(runner, "reports", [report])
  end

  defp measure(runner, assignment, sequence) do
    envelope = report(runner, assignment, sequence, "OK")
    now = Monitoring.iso(Monitoring.now())
    Process.delete(:loss_lock)
    Process.delete(:activation_ns)
    Process.delete(__MODULE__)
    started_us = System.monotonic_time(:microsecond)
    error = ingest(envelope)
    finished_us = System.monotonic_time(:microsecond)
    wait = Process.delete(__MODULE__)
    loss = Process.delete(:loss_lock)

    %{
      started_at: now,
      started_us: started_us,
      finished_us: finished_us,
      loss_lock_ms: if(loss, do: System.convert_time_unit(loss, :native, :microsecond) / 1000),
      activation_ms: (Process.delete(:activation_ns) || 0) / 1_000_000,
      latency_ms: (finished_us - started_us) / 1000,
      checkout_ms: if(wait, do: System.convert_time_unit(wait, :native, :nanosecond) / 1_000_000),
      error:
        error || if(is_nil(wait), do: "missing_checkout") ||
          if(is_nil(loss), do: "missing_loss_lock")
    }
  end

  defp ingest(envelope) do
    case Monitoring.ingest(envelope) do
      {:ok, %{"dispositions" => [%{"disposition" => "current"}]}} -> nil
      {:ok, %{"dispositions" => [%{"disposition" => other}]}} -> other
      _ -> "ingest_failed"
    end
  rescue
    error -> inspect(error.__struct__)
  catch
    :exit, _ -> "ingest_exit"
  end

  defp percentile(samples, key, rank) do
    values = for sample <- samples, value = sample[key], do: value
    if values != [], do: Enum.at(Enum.sort(values), ceil(length(values) * rank) - 1)
  end

  defp register!(runner) do
    {:ok, _} = Monitoring.control(Map.put(runner, "boot", 1))
  end

  def seed! do
    runner = %{
      "version" => 1,
      "installation_id" => Ecto.UUID.generate(),
      "session_id" => Ecto.UUID.generate()
    }

    register!(runner)
    id = Ecto.UUID.generate()
    label = "Queue ingestion probe"
    target = %{"key" => id, "kind" => "host", "label" => label}
    revision = String.duplicate("a", 64)

    assignment =
      Repo.insert!(%Assignment{
        id: id,
        runner_id: runner["installation_id"],
        kind: "python",
        source_id: id,
        source_key: "probe",
        source_revision: revision,
        definition_revision: revision,
        label: label,
        params: %{},
        expected_keys: ["probe"],
        outputs: [%{"key" => "probe", "label" => label, "target" => target}]
      })

    Repo.insert!(%Configuration{
      assignment_id: id,
      generation: 1,
      params: %{},
      definition: Inventory.definition(assignment),
      saved_at: Monitoring.now()
    })

    Repo.insert!(%ResultStream{
      assignment_id: id,
      result_key: "probe",
      label: label,
      target: target
    })

    {:ok, _} = Monitoring.control(Map.merge(runner, %{"boot" => 1, "prepared" => %{id => 1}}))
    {runner, id}
  end
end
