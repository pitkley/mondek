# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule NotificationBurstRestart do
  @moduledoc "Crash a separate controller VM while its database and HTTP receiver survive."
  alias Mondek.{NotificationScheduler, Repo}
  alias NotificationWindowsProfile, as: Windows

  def run(phase, database, port) do
    calibration = NotificationMatched.calibrate()
    ids = Windows.seed(1)
    Windows.policy(ids, "on", ~w(sink peer))
    Windows.ingest(ids)
    Windows.align("live", 10)
    path = Path.join(System.tmp_dir!(), database <> "-child.json")

    try do
      command = fn mode ->
        {output, status} =
          System.cmd(
            "mix",
            [
              "run",
              "--no-compile",
              "--no-start",
              "profiles/notification_routed.exs",
              "--restart-child",
              mode,
              database,
              to_string(port)
            ],
            stderr_to_stdout: true
          )

        if mode == "recover" do
          IO.puts(
            Jason.encode!(%{phase: phase, calibration: calibration, recovery_status: status})
          )

          for "recovery " <> json <- String.split(output, "\n"), do: IO.puts(json)
        end

        unless status == if(mode == "recover", do: 0, else: 137),
          do: raise("child failed: #{output}")
      end

      command.(phase)

      members = member_jobs(false)
      20 = length(members)
      20 = length(Enum.uniq_by(members, &List.last/1))
      original = closers()

      [[_, _, 1, "executing", "sealed", false], [_, _, 1, "executing", "sealed", false]] =
        original

      expected = if phase == "sealed", do: 0, else: 2

      [[^expected, ^expected]] =
        Repo.query!(
          "SELECT count(*),count(*) FILTER(WHERE receipt='accepted' AND settled_at IS NULL) FROM notification_bursts"
        ).rows

      expected_members = expected * 10

      [[^expected_members]] =
        Repo.query!("SELECT count(*) FROM attempts WHERE status='started'").rows

      [[^expected_members]] = Repo.query!("SELECT count(*) FROM notification_claims").rows
      started = System.monotonic_time(:millisecond)
      command.("recover")
      elapsed = System.monotonic_time(:millisecond) - started

      calls =
        for _ <- 1..2 do
          receive do
            {:sample, id, path, %{"kind" => "routine_burst", "count" => 10} = doc, time} ->
              {id, path, doc, time}
          after
            1000 -> raise "missing accepted burst"
          end
        end

      receive do
        {:sample, _, _, _, _} -> raise "unexpected additional delivery across restart"
      after
        0 -> :ok
      end

      rescued =
        for [window, job, _, _, _, _] <- original,
            do: [window, job, 2, "completed", "sealed", true]

      ^rescued = closers()
      ^members = member_jobs(true)
      ["/peer", "/sink"] = Enum.sort(for {_, path, _, _} <- calls, do: path)
      NotificationMatched.verify_coverage!(ids, [], ~w(sink peer))
      NotificationMatched.verify_receivers!(calls)
      Windows.check_payloads(for({id, _, doc, _} <- calls, do: {id, doc}), ids, 2)
      Windows.check_receipts(20)
      [[20]] = Repo.query!("SELECT count(*) FROM correlation_credits WHERE spent=1").rows
      [[20]] = Repo.query!("SELECT count(*) FROM attempts WHERE status='accepted'").rows

      %{
        phase: phase,
        calibration: calibration,
        recovery_ms: elapsed,
        calls: length(calls),
        accepted: 20
      }
    after
      File.rm(path)
    end
  end

  defp member_jobs(completed) do
    Repo.query!(
      """
      SELECT m.occurrence_id::text, m.job_id
      FROM notification_window_members m JOIN oban_jobs j ON j.id=m.job_id
      WHERE j.args->>'occurrence_id'=m.occurrence_id::text
        AND (NOT $1::boolean OR (j.state='completed' AND m.frozen AND m.state='ended'))
      ORDER BY m.occurrence_id
      """,
      [completed]
    ).rows
  end

  defp closers do
    Repo.query!("""
    SELECT w.id::text, w.closer_job, j.attempt, j.state::text, w.state, w.repair_done
    FROM notification_windows w JOIN oban_jobs j ON j.id=w.closer_job ORDER BY w.id
    """).rows
  end

  def child(phase, database, port, configure) do
    :test = Mix.env()
    Logger.configure(level: :warning)
    nil = System.get_env("DATABASE_URL")
    nil = System.get_env("MONDEK_NOTIFICATION_CONFIG_FILE")
    true = Regex.match?(~r/^mondek_routed_[a-f0-9]{32}$/, database)
    true = phase in ~w(sealed accepted recover)

    config =
      Repo.config()
      |> Keyword.delete(:url)
      |> Keyword.merge(database: database, pool: DBConnection.ConnectionPool, pool_size: 12)

    Application.put_env(:mondek, Repo, config)
    configure.(Path.join(System.tmp_dir!(), database <> "-child.json"), port)
    oban = Config.Reader.read!("config/config.exs", env: :prod)[:mondek][Oban]
    Application.put_env(:mondek, Oban, oban)
    {:ok, _} = Application.ensure_all_started(:telemetry)

    :ok =
      :telemetry.attach_many(
        __MODULE__,
        [[:oban, :job, :start], [:mondek, :burst, :locking]],
        &__MODULE__.barrier/4,
        {phase, self()}
      )

    {:ok, _} = Application.ensure_all_started(:mondek)
    {:ok, scheduler} = NotificationScheduler.start_link([])

    if phase == "recover" do
      try do
        await_repair(System.monotonic_time(:second) + 230)
        Mondek.NotificationCollection.tick()
        Process.sleep(2500)
      after
        report_recovery()
      end

      GenServer.stop(scheduler)
      Application.stop(:mondek)
    else
      workers =
        for _ <- 1..2 do
          receive do
            {:paused, pid} -> pid
          after
            90_000 -> raise "missing crash checkpoint"
          end
        end

      2 = length(Enum.uniq(workers))
      System.cmd("kill", ["-KILL", System.pid()])
      raise "controller survived kill"
    end
  end

  def barrier(
        [:oban, :job, :start],
        _,
        %{worker: "Mondek.NotificationBurstWorker"},
        {"sealed", owner}
      ),
      do: pause(owner)

  def barrier([:mondek, :burst, :locking], _, %{phase: :settle}, {"accepted", owner}),
    do: pause(owner)

  def barrier(_, _, _, _), do: :ok

  defp pause(owner) do
    send(owner, {:paused, self()})
    Process.sleep(:infinity)
  end

  defp report_recovery do
    evidence = %{
      admission: Mondek.NotificationTransactions.status().admission,
      windows: closers(),
      members:
        Repo.query!(
          "SELECT state, frozen, count(*) FROM notification_window_members GROUP BY 1,2"
        ).rows,
      attempts: Repo.query!("SELECT status, count(*) FROM attempts GROUP BY 1").rows,
      occurrences: Repo.query!("SELECT status, count(*) FROM occurrences GROUP BY 1").rows,
      claims: Repo.query!("SELECT count(*) FROM notification_claims").rows
    }

    IO.puts("recovery " <> Jason.encode!(evidence))
  end

  defp await_repair(deadline) do
    case Repo.query!("""
           SELECT count(*) FROM notification_windows w JOIN oban_jobs j ON j.id=w.closer_job
           JOIN notification_bursts b ON b.id=w.id
           WHERE w.repair_done AND b.receipt='accepted' AND b.settled_at IS NOT NULL AND j.state='completed' AND j.attempt>=2
         """).rows do
      [[2]] ->
        :ok

      _ ->
        if System.monotonic_time(:second) > deadline, do: raise("rescue timed out")
        Process.sleep(500)
        await_repair(deadline)
    end
  end
end
