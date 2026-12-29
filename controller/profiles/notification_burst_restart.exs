# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule NotificationBurstRestart do
  @moduledoc "Crash a separate controller VM while its database and HTTP receiver survive."
  alias Mondek.{NotificationScheduler, Repo}
  alias NotificationWindowsProfile, as: Windows

  # Start at the last migration shipped in 0.0.19. Stop the old pool
  # before each release startup, including the rejected starts.
  def upgrade!(manifest) do
    {:ok, history, _} =
      Ecto.Migrator.with_repo(Repo, fn _ ->
        Ecto.Migrator.run(Repo, :up, to: 20_261_227_020_000, log: false)
        NotificationUpgradeHistory.seed(manifest)
      end)

    [] = incomplete_groups()
    :ok = Mondek.Release.check_group_receipts()
    reserved = history.reserved

    change = fn sql ->
      {:ok, %{num_rows: 1}, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          Repo.query!(sql, [reserved])
        end)
    end

    change.("UPDATE correlation_credits SET epoch=epoch+1 WHERE occurrence_id=$1")
    rejected!("invalid reserved notification budget")
    change.("UPDATE correlation_credits SET epoch=epoch-1 WHERE occurrence_id=$1")

    change.("UPDATE occurrences SET status='delivering' WHERE id=$1")

    change.(
      "INSERT INTO attempts(id,occurrence_id,status,started_at) VALUES(gen_random_uuid(),$1,'started',now())"
    )

    rejected!("notification_claims_pkey")
    change.("DELETE FROM attempts WHERE occurrence_id=$1 AND status='started'")
    change.("UPDATE occurrences SET status='pending' WHERE id=$1")

    for key <- ~w(group attempt) do
      {:ok, job, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          [[id]] =
            Repo.query!(
              """
                INSERT INTO oban_jobs(worker,queue,args,state,scheduled_at,attempt,max_attempts)
                VALUES ('Mondek.RoutedNotificationWorker','notifications',$1,'scheduled',now(),0,100)
                RETURNING id
              """,
              [%{"receipt" => %{key => Ecto.UUID.generate()}}]
            ).rows

          id
        end)

      rejected!("pending notification receipt lacks attempt evidence")

      {:ok, _, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          Repo.query!("DELETE FROM oban_jobs WHERE id=$1", [job])
        end)
    end

    {:ok, _, _} =
      Ecto.Migrator.with_repo(Repo, fn _ ->
        %{num_rows: 1} =
          Repo.query!("DELETE FROM correlation_credits WHERE occurrence_id=$1", [
            history.successor
          ])
      end)

    rejected!("null value in column \"epoch\"")

    {:ok, _, _} =
      Ecto.Migrator.with_repo(Repo, fn _ ->
        Repo.query!(
          ~s|INSERT INTO correlation_credits(occurrence_id,epoch,"limit",spent) VALUES($1,2,3,1)|,
          [history.successor]
        )
      end)

    # One surviving peer is insufficient evidence, even at position zero.
    {:ok, [[attempt, digest, leader]], _} =
      Ecto.Migrator.with_repo(Repo, fn _ ->
        Repo.query!(
          "DELETE FROM notification_envelope_members WHERE envelope_id=$1 AND position=1 RETURNING attempt_id,digest,leader_job_id",
          [history.group]
        ).rows
      end)

    [^leader] = incomplete_groups()
    reason = "Incomplete or inconsistent notification group evidence for job #{leader}"

    try do
      Mondek.Release.check_group_receipts()
      raise "preflight accepted partial group"
    rescue
      error in RuntimeError -> ^reason = error.message
    end

    rejected!(reason)

    {:ok, _, _} =
      Ecto.Migrator.with_repo(Repo, fn _ ->
        Repo.query!(
          "INSERT INTO notification_envelope_members(attempt_id,envelope_id,position,digest,leader_job_id) VALUES ($1,$2,1,$3,$4)",
          [attempt, history.group, digest, leader]
        )
      end)

    Mondek.Release.migrate()
    Mondek.Release.migrate()

    {:ok, _, _} =
      Ecto.Migrator.with_repo(Repo, fn _ ->
        NotificationUpgradeHistory.verify!(history)
        # Keep the separate operator summary out of the receiver trace.
        Repo.query!("UPDATE notification_routing_health SET next_scan=now()+interval '1 day'")
      end)

    history
  end

  # Postgrex accepts one statement. Run the operator query without its
  # psql transaction wrapper against this isolated, stopped fixture.
  defp incomplete_groups do
    query =
      Path.expand("../../scripts/notification_upgrade_check.sql", __DIR__)
      |> File.read!()
      |> String.split("READ ONLY;")
      |> List.last()
      |> String.split(";")
      |> hd()

    {:ok, rows, _} = Ecto.Migrator.with_repo(Repo, fn _ -> Repo.query!(query).rows end)
    for ["incomplete group evidence", id, nil, nil] <- rows, do: id
  end

  defp rejected!(reason) do
    try do
      Mondek.Release.migrate()
      raise "invalid ownership passed startup"
    rescue
      error in [Postgrex.Error, RuntimeError] ->
        unless String.contains?(Exception.message(error), reason),
          do: reraise(error, __STACKTRACE__)
    end

    {:ok, _, _} =
      Ecto.Migrator.with_repo(Repo, fn _ ->
        [[nil]] = Repo.query!("SELECT to_regclass('notification_claims')::text").rows
      end)
  end

  def run(phase, database, port, history) do
    prior = Repo.query!("SELECT id FROM occurrences").rows |> List.flatten()
    expected = if history, do: history.ids, else: []
    true = Enum.sort(prior) == Enum.sort(expected)
    calibration = NotificationMatched.calibrate()
    ids = Windows.seed(1)
    Windows.policy(ids, "on", ~w(sink peer))
    prior_events = Repo.query!("SELECT id FROM notification_events").rows |> List.flatten()
    Windows.ingest(ids)
    Windows.align("live", 10, prior_events)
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
        Repo.query!(
          "SELECT count(*) FROM attempts WHERE status='started' AND NOT (occurrence_id=ANY($1))",
          [prior]
        ).rows

      [[^expected_members]] =
        Repo.query!(
          "SELECT count(*) FROM notification_claims WHERE NOT (occurrence_id=ANY($1))",
          [prior]
        ).rows

      if history do
        {:ok, _} = Mondek.RetentionSweeper.sweep(Mondek.Monitoring.now())
        NotificationUpgradeHistory.verify!(history)
        Mondek.Release.migrate()
      end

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
      NotificationMatched.verify_coverage!(ids, [], ~w(sink peer), prior)
      NotificationMatched.verify_receivers!(calls, prior)
      Windows.check_payloads(for({id, _, doc, _} <- calls, do: {id, doc}), ids, 2, 10, prior)

      if history do
        {:ok, _} = Mondek.RetentionSweeper.sweep(Mondek.Monitoring.now())
        NotificationUpgradeHistory.verify!(history)
        # Both child startups fenced this parent. Start a fresh generation
        # through the ordinary supervision tree before executing old work.
        :ok = Application.stop(:mondek)
        {:ok, _} = Application.ensure_all_started(:mondek)
        NotificationUpgradeHistory.settle!(history)

        receive do
          {:sample, _, _, _, _} -> raise "receipt replay sent another delivery"
        after
          0 -> :ok
        end
      else
        Windows.check_receipts(20)
      end

      [[20, 20, 20, 20, 20, 0]] =
        Repo.query!(
          """
            SELECT count(DISTINCT o.id), count(*) FILTER(WHERE o.status='delivered'),
              count(*) FILTER(WHERE c.spent=1), count(a.id),
              count(*) FILTER(WHERE a.status='accepted'), count(cl.token)
            FROM occurrences o LEFT JOIN correlation_credits c ON c.occurrence_id=o.id
            LEFT JOIN attempts a ON a.occurrence_id=o.id
            LEFT JOIN notification_claims cl ON cl.occurrence_id=o.id
            WHERE NOT (o.id=ANY($1))
          """,
          [prior]
        ).rows

      %{
        upgraded_occurrences: length(prior),
        rejected_starts:
          if(history, do: ~w(epoch conflict group attempt credit partial_group), else: []),
        historical_receipts_settled: if(history, do: 3, else: 0),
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
