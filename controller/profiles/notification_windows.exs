# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule NotificationWindowsProfile do
  @moduledoc """
  Disposable routed workload. Invoked by notification_routed.exs --windows.
  Only the private database created by the parent profile receives a batch policy.
  """
  import Ecto.Query

  alias Mondek.{
    Attempt,
    Fixtures,
    NotificationPolicy,
    NotificationScheduler,
    NotificationStagingWorker,
    Occurrence,
    Repo
  }

  @timed ~w(live page-on page-off)

  def staging_workers do
    case System.argv() do
      ["--windows", "live", _, "3"] -> 3
      _ -> 2
    end
  end

  def run(mode, hosts, workers, probes) do
    true = hosts in 2..100 and (mode != "fence" or hosts == 2)
    "mondek_routed_" <> _ = Repo.config()[:database]
    ids = seed(hosts)
    policy(ids, mode)

    {stage_us, :ok} =
      :timer.tc(fn ->
        ingest(ids)
        if mode in @timed, do: :ok, else: stage(ids)
      end)

    IO.puts("Prepared #{length(ids)} Routine inputs in #{stage_us / 1_000_000} s")
    align(mode, length(ids))
    table = :ets.new(:waits, [:duplicate_bag, :public])
    :ok = :telemetry.attach(__MODULE__, [:mondek, :repo, :query], &__MODULE__.query/4, table)
    started = now()

    try do
      workers.(3, fn ->
        {:ok, scheduler} = NotificationScheduler.start_link([])

        try do
          case mode do
            layout when layout in @timed -> live(layout, ids, started, table)
            "fence" -> fence()
            _ -> backlog(mode, hosts, ids, probes, started, stage_us, table)
          end
        after
          GenServer.stop(scheduler)
        end
      end)
    after
      :telemetry.detach(__MODULE__)
      :ets.delete(table)
    end
  end

  defp backlog(mode, hosts, ids, probes, started, stage_us, table) do
    wave = for _ <- 1..2, do: arrival(50_000)
    {urgent, locked} = probes.()

    for {pid, _, at} <- wave do
      Process.sleep(max(0, ceil((at + 10_000_000 - now()) / 1000)))
      send(pid, :release)
    end

    count = if mode == "on", do: hosts, else: length(ids)

    rest =
      for _ <- 1..(count - 2)//1 do
        {pid, _, _} = call = arrival(15_000)
        send(pid, :release)
        call
      end

    calls = wave ++ rest
    await_receipts(length(ids) + 2, now() + 10_000_000)
    verify(calls, ids, mode)

    %{
      mode: mode,
      hosts: hosts,
      routine: length(ids),
      calls: count,
      staging_ms: stage_us / 1000,
      immediate: urgent,
      case_lock: locked,
      first_call_ms: (elem(hd(wave), 2) - started) / 1000,
      last_call_ms: (elem(List.last(calls), 2) - started) / 1000,
      windows: metrics(),
      database: database(table)
    }
  end

  # Insert a page while the Routine queue has a committed backlog.
  defp page do
    [[waiting]] =
      Repo.query!(
        "SELECT count(*) FROM oban_jobs WHERE worker='Mondek.NotificationStagingWorker' AND state='available'"
      ).rows

    true = waiting > 0
    start = now()

    report =
      Fixtures.measurement("CRIT", 1, %{"assignment_id" => "10000000-0000-4000-8000-000000000001"})

    "current" = Fixtures.disposition(Fixtures.ingest(report))
    {waiting, start, now()}
  end

  defp page_result(nil), do: nil

  defp page_result({waiting, start, eligible}) do
    receive do
      {"immediate", _, "/sink", id, at} ->
        [[lag]] =
          Repo.query!(
            """
              SELECT extract(epoch FROM (min(s.attempted_at)-min(s.inserted_at)))::float8*1000
              FROM occurrences o JOIN oban_jobs s ON s.args->>'event_id'=o.projection->>'event'
              WHERE o.id=$1 AND s.worker='Mondek.NotificationStagingWorker'
            """,
            [Ecto.UUID.dump!(id)]
          ).rows

        %{
          waiting: waiting,
          first_call_ms: (at - eligible) / 1000,
          end_to_end_ms: (at - start) / 1000,
          staging_lag_ms: lag
        }
    after
      30_000 -> raise "missing Immediate call"
    end
  end

  defp live(mode, ids, started, table) do
    probe = if mode != "live", do: page()
    total = length(ids) + if(probe, do: 1, else: 0)
    docs = drain(length(ids), [])
    calls = length(docs)
    direct = Enum.count(docs, fn {_, doc} -> doc["kind"] != "routine_burst" end)
    urgent = page_result(probe)
    await_receipts(total, now() + 10_000_000)
    stats = metrics()

    result = %{
      mode: mode,
      immediate: urgent,
      staging_workers: staging_workers(),
      routine_staging: staging_completion(),
      messages: length(ids),
      calls: calls,
      direct: direct,
      elapsed_ms: (now() - started) / 1000,
      windows: stats,
      database: database(table)
    }

    check_payloads(docs, ids)
    check_receipts(total)

    issues =
      for {reason, true} <- [
            {:collection,
             mode != "page-off" and
               (stats.members != length(ids) or stats.missed > 0 or direct > 0)},
            {:immediate, not is_nil(urgent) and urgent.first_call_ms > 250}
          ],
          do: reason

    if issues != [] do
      IO.puts(Jason.encode!(result))
      raise "capacity thresholds missed #{inspect(issues)}"
    end

    result
  end

  defp staging_completion do
    [[jobs, completed, last_ms]] =
      Repo.query!("""
        SELECT count(*), count(j.completed_at),
          max(extract(epoch FROM j.completed_at-e.inserted_at)*1000)::float8
        FROM oban_jobs j JOIN notification_events e ON e.id=(j.args->>'event_id')::uuid
        WHERE j.queue='notification_staging' AND j.worker='Mondek.NotificationStagingWorker'
      """).rows

    %{jobs: jobs, completed: completed, last_ms: last_ms}
  end

  defp drain(0, docs), do: docs

  defp drain(left, docs) when left > 0 do
    {pid, id, _} = arrival(90_000)
    send(pid, :release)

    receive do
      {:payload, ^id, doc} ->
        drain(left - Map.get(doc, "count", 1), [{id, doc} | docs])
    after
      1000 -> raise "missing payload"
    end
  end

  # Observe the actual executor so only the isolated, in-flight opening is killed.
  def executor(
        _,
        _,
        %{worker: "Mondek.NotificationBurstWorker", args: %{"burst_id" => id}},
        parent
      ),
      do: send(parent, {:executor, id, self()})

  def executor(_, _, _, _), do: :ok

  defp fence do
    key = {__MODULE__, :executor}
    :ok = :telemetry.attach(key, [:oban, :job, :start], &__MODULE__.executor/4, self())

    try do
      {receiver, id, _} = arrival(8000)
      {other, _, _} = arrival(8000)
      send(other, :release)

      worker =
        receive do
          {:executor, ^id, pid} -> pid
        after
          1000 -> raise "missing executor"
        end

      burst = Ecto.UUID.dump!(id)

      [[assignment]] =
        Repo.query!(
          "SELECT i.assignment_id::text FROM notification_window_members m JOIN incidents i ON i.id=m.incident_id WHERE window_id=$1 LIMIT 1",
          [burst]
        ).rows

      openings =
        Repo.query!(
          """
          SELECT m.occurrence_id::text FROM notification_window_members m
          JOIN incidents i ON i.id=m.incident_id WHERE m.window_id=$1 AND i.assignment_id::text<>$2
          """,
          [burst, assignment]
        ).rows
        |> List.flatten()

      9 = length(openings)

      "current" =
        Fixtures.measurement("OK", 2, %{"assignment_id" => assignment})
        |> Fixtures.ingest()
        |> Fixtures.disposition()

      # Require the spare slot to actually execute the closure while the opening is busy.
      closure = await_closure(now() + 8_000_000)
      [[0]] = Repo.query!("SELECT count(*) FROM attempts WHERE occurrence_id=$1", [closure]).rows
      monitor = Process.monitor(worker)
      Process.exit(worker, :kill)

      receive do
        {:DOWN, ^monitor, :process, ^worker, :killed} -> :ok
      after
        2000 -> raise "opening worker survived"
      end

      send(receiver, :release)
      # A recovery may omit urgency. Only Routine requests wait at the HTTP barrier.
      closure_id = Ecto.UUID.load!(closure)

      recovered =
        for _ <- 1..10 do
          receive do
            {_, pid, "/sink", message, _} when is_pid(pid) ->
              send(pid, :release)
              message
          after
            90_000 -> raise "missing fallback or closure"
          end
        end

      true = Enum.sort(recovered) == Enum.sort([closure_id | openings])
      await_receipts(20, now() + 8_000_000)

      [[elapsed, repair]] =
        Repo.query!(
          """
          SELECT extract(epoch FROM a.started_at-b.admitted_at)::float8,extract(epoch FROM b.settled_at-b.admitted_at)::float8
          FROM notification_bursts b JOIN attempts a ON a.occurrence_id=$2
          WHERE b.id=$1 AND a.status='accepted' AND b.receipt IS NULL
          """,
          [burst, closure]
        ).rows

      true = elapsed >= 60 and repair >= 60
      [[0]] = Repo.query!("SELECT count(*) FROM notification_claims").rows

      for message <- recovered do
        [[expected]] =
          Repo.query!("SELECT projection->'body' FROM occurrences WHERE id::text=$1", [message]).rows

        receive do
          {:payload, ^message, ^expected} -> :ok
        after
          1000 -> raise "missing or mismatched recovery payload"
        end
      end

      Mondek.NotificationCollection.tick()

      receive do
        {_, pid, path, _, _} when is_pid(pid) and is_binary(path) ->
          send(pid, :release)
          raise "unexpected delivery after repair"
      after
        2500 -> :ok
      end

      30 = Repo.aggregate(Attempt, :count)

      [[2, 2]] =
        Repo.query!(
          "SELECT count(*), count(*) FILTER (WHERE repair_done) FROM notification_windows"
        ).rows

      [[0]] = Repo.query!("SELECT count(*) FROM attempts WHERE status='started'").rows

      [[10, 10]] =
        Repo.query!(
          "SELECT count(*),count(*) FILTER (WHERE state='completed') FROM oban_jobs WHERE args->>'occurrence_id'=ANY($1)",
          [recovered]
        ).rows

      [[21, 0]] =
        Repo.query!(
          """
          SELECT count(*), count(*) FILTER (WHERE c.spent IS DISTINCT FROM
            CASE WHEN o.id::text=ANY($1) THEN 2 ELSE 1 END)
          FROM occurrences o LEFT JOIN correlation_credits c ON c.occurrence_id=o.id
          """,
          [openings]
        ).rows

      [[0]] = Repo.query!("SELECT count(*) FROM notification_claims").rows
      %{mode: "fence", closure_seconds: elapsed, abandoned_seconds: repair}
    after
      :telemetry.detach(key)
    end
  end

  defp await_closure(deadline) do
    case Repo.query!("""
         SELECT o.id FROM occurrences o JOIN oban_jobs j ON j.args->>'occurrence_id'=o.id::text
         WHERE o.kind='resolved' AND j.attempted_at IS NOT NULL AND j.state='scheduled'
         """).rows do
      [[id]] ->
        id

      [] ->
        if now() > deadline, do: raise("closure never snoozed in spare slot")
        Process.sleep(50)
        await_closure(deadline)
    end
  end

  def query(_, times, meta, table) do
    if wait = times[:queue_time],
      do: :ets.insert(table, {:checkout, System.convert_time_unit(wait, :native, :microsecond)})

    case meta.result do
      {:error, %Postgrex.Error{postgres: %{code: code}}}
      when code in [:lock_not_available, :query_canceled] ->
        :ets.insert(table, {:timeout, code})

      _ ->
        :ok
    end
  end

  def database(table) do
    waits = for {:checkout, us} <- :ets.lookup(table, :checkout), do: us

    %{
      checkouts: length(waits),
      p95_checkout_ms: Mondek.BurstProfile.p95(waits) / 1000,
      max_checkout_ms: Enum.max(waits) / 1000,
      lock_or_statement_timeouts: length(:ets.lookup(table, :timeout))
    }
  end

  defp now, do: System.monotonic_time(:microsecond)

  def seed(hosts) do
    ids =
      for i <- 1..(hosts * 10) do
        {:ok, a} =
          Fixtures.create_source_fixture("service", "Service #{i}", %{
            "path" => "/",
            "warn_percent" => 80,
            "crit_percent" => 90
          })

        a["id"]
      end

    for chunk <- Enum.chunk_every(ids, 500) do
      {:ok, _} = Fixtures.connect(%{"prepared" => Map.new(chunk, &{&1, 1})})
    end

    Repo.query!("UPDATE result_streams SET environment='prod'")
    ids
  end

  # Replay identical inputs under rollback. A transaction miss cannot populate
  # the cache. Alternate the order across phases to reduce first-run bias.
  def cache(size) do
    "mondek_routed_" <> _ = Repo.config()[:database]
    ids = Enum.take(seed(4), 32)
    id = hd(ids)
    policy(ids ++ Enum.map(33..size, fn _ -> Ecto.UUID.generate() end), "off")
    cache = Mondek.NotificationPolicyCache
    samples = :counters.new(1, [])
    :ok = :telemetry.attach(__MODULE__, [:mondek, :repo, :query], &__MODULE__.loads/4, samples)

    try do
      capture = compare(samples, fn -> ingest([id]) end, [:cold, :warm])
      upload = compare(samples, fn -> ingest(ids) end, [:warm, :cold], 5)
      ingest([id])
      [[event]] = Repo.query!("SELECT event_id::text FROM notification_decision_work").rows

      stage = fn ->
        {:ok, [row]} = Mondek.NotificationQualification.stage(event)
        row
      end

      staging = compare(samples, stage, [:warm, :cold])
      row = stage.()

      admission =
        compare(
          samples,
          fn ->
            {:ok, {_, _, _}} = Mondek.NotificationQualification.admit_routed(row.id)
          end,
          [:cold, :warm]
        )

      bytes = :ets.info(cache, :memory) * :erlang.system_info(:wordsize)

      {copy_us, _} =
        :timer.tc(fn -> Enum.each(1..200, fn _ -> NotificationPolicy.compiled!(2) end) end)

      check_database!()

      %{
        hosts: size,
        capture: capture,
        upload_32: upload,
        staging: staging,
        admission: admission,
        table_bytes: bytes,
        mean_hit_us: copy_us / 200
      }
    after
      :telemetry.detach(__MODULE__)
    end
  end

  def loads(
        _,
        _,
        %{query: "SELECT manifest, endpoints FROM notification_policy_snapshots" <> _},
        samples
      ),
      do: :counters.add(samples, 1, 1)

  def loads(_, _, _, _), do: :ok

  defp compare(samples, fun, order, count \\ 25) do
    Map.new(order, fn mode ->
      cache = Mondek.NotificationPolicyCache
      :ok = Supervisor.terminate_child(Mondek.Supervisor, cache)
      {:ok, _} = Supervisor.restart_child(Mondek.Supervisor, cache)
      if mode == :warm, do: cache.warm!(2)
      :counters.put(samples, 1, 0)

      times =
        for _ <- 1..count do
          {:error, us} =
            Repo.transaction(fn ->
              {us, _} = :timer.tc(fun)
              Repo.rollback(us)
            end)

          us
        end

      {mode,
       %{
         median_us: Enum.at(Enum.sort(times), div(count, 2)),
         samples: length(times),
         loads: :counters.get(samples, 1)
       }}
    end)
  end

  defp check_database! do
    config = Keyword.update!(Repo.config(), :database, &(&1 <> "_other"))
    :ok = Repo.__adapter__().storage_up(config)

    try do
      {:ok, pid} = Repo.start_link(Keyword.put(config, :name, nil))
      original = Repo.put_dynamic_repo(pid)

      try do
        Repo.query!(
          "CREATE TABLE notification_policy_snapshots(revision bigint, manifest jsonb, endpoints jsonb)"
        )

        Repo.query!("INSERT INTO notification_policy_snapshots VALUES (2,NULL,'{}')")
        {nil, nil} = NotificationPolicy.compiled!(2)
      after
        Repo.put_dynamic_repo(original)
        Supervisor.stop(pid)
      end

      {%{revision: 2}, _} = NotificationPolicy.compiled!(2)
    after
      :ok = Repo.__adapter__().storage_down(config)
    end
  end

  def policy(ids, mode, targets \\ ["sink"], grants \\ [], group_size \\ 10) do
    prior = NotificationPolicy.snapshot!(1)

    hosts =
      Enum.with_index(ids, fn id, i ->
        %{
          "target_kind" => "host",
          "target_key" => id,
          "host" => "web-#{div(i, group_size)}",
          "environment" => "prod"
        }
      end)

    route = %{
      "id" => "collect",
      "recipient" => "ops",
      "priority" => 2,
      "match" => %{"kind" => "health", "urgency" => "routine"},
      "destinations" => targets
    }

    seconds = if mode == "fence", do: 1, else: 30

    rule =
      if mode in ["off", "page-off"],
        do: route,
        else: Map.put(route, "batch", %{"window_seconds" => seconds})

    manifest =
      prior.manifest
      |> Map.put("batch_hosts", hosts)
      |> Map.update!("mappings", &(grants ++ &1))
      |> Map.update!("routes", fn routes ->
        [
          rule
          | Enum.map(routes, fn
              %{"id" => "primary"} = r -> Map.put(r, "destinations", targets)
              r -> r
            end)
        ]
      end)

    Mondek.NotificationProject.compile!(manifest)

    Repo.query!(
      "INSERT INTO notification_policy_snapshots(revision,manifest,endpoints,actor,live) VALUES(2,$1,$2,'test',true)",
      [manifest, prior.endpoints]
    )

    Repo.query!("UPDATE notification_policy_pointer SET revision=2")
  end

  def ingest(ids) do
    for chunk <- Enum.chunk_every(ids, 32) do
      reports = Enum.map(chunk, &Fixtures.measurement("WARN", 1, %{"assignment_id" => &1}))

      {:ok, %{"dispositions" => results}} =
        Mondek.Monitoring.ingest(Fixtures.envelope(reports), Fixtures.at())

      true = Enum.all?(results, &(&1["disposition"] == "current"))
    end
  end

  def stage(ids) do
    jobs = from j in Oban.Job, where: j.worker == "Mondek.NotificationStagingWorker"

    Repo.all(jobs)
    |> Task.async_stream(&NotificationStagingWorker.perform/1,
      max_concurrency: 2,
      timeout: 30_000
    )
    |> Enum.each(fn {:ok, :ok} -> :ok end)

    Repo.delete_all(jobs)
    true = Repo.aggregate(Occurrence, :count) == length(ids)
    :ok
  end

  def align(mode, n, prior_events \\ []) do
    Repo.query!("ALTER TABLE notification_bursts ADD COLUMN receipt_at timestamptz")

    Repo.query!(
      "CREATE FUNCTION stamp_receipt() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.receipt_at := clock_timestamp(); RETURN NEW; END $$"
    )

    Repo.query!(
      "CREATE TRIGGER stamp_receipt BEFORE UPDATE OF receipt ON notification_bursts FOR EACH ROW EXECUTE FUNCTION stamp_receipt()"
    )

    Repo.query!(
      "ALTER TABLE notification_window_members ADD COLUMN joined_at timestamptz, ADD COLUMN staged_at timestamptz DEFAULT clock_timestamp()"
    )

    Repo.query!("""
      CREATE FUNCTION stamp_join() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN NEW.joined_at := clock_timestamp(); RETURN NEW; END $$
    """)

    Repo.query!(
      "CREATE TRIGGER stamp_join BEFORE UPDATE OF window_id ON notification_window_members FOR EACH ROW WHEN (OLD.window_id IS NULL AND NEW.window_id IS NOT NULL) EXECUTE FUNCTION stamp_join()"
    )

    seconds = if mode == "fence", do: 1, else: 30

    rows =
      Repo.query!(
        "UPDATE notification_window_members SET first_at=statement_timestamp(),due_at=statement_timestamp(), deadline=statement_timestamp()+$1::int*interval '1 second'",
        [seconds]
      )

    true = rows.num_rows == if(mode in ["off" | @timed], do: 0, else: n)

    if mode in @timed do
      ^n =
        Repo.query!(
          "UPDATE notification_events SET inserted_at=statement_timestamp() WHERE NOT (id=ANY($1))",
          [prior_events]
        ).num_rows
    end
  end

  def metrics do
    [[members, windows, late, join_ms, admission_ms, selection_ms, repair_ms, stage_ms, expired]] =
      Repo.query!("""
        SELECT count(*),count(distinct window_id),count(*) FILTER(WHERE joined_at IS NULL OR joined_at>=deadline),
        max(extract(epoch from joined_at-first_at)*1000)::float8,
        max(extract(epoch from admitted_at-closes_at)*1000)::float8,
        max(extract(epoch from j.attempted_at-j.inserted_at)*1000)::float8,
        max(extract(epoch from b.settled_at-b.receipt_at)*1000)::float8,
        max(extract(epoch from staged_at-first_at)*1000)::float8,count(*) FILTER(WHERE staged_at>=deadline)
        FROM notification_window_members m LEFT JOIN notification_windows w ON m.window_id=w.id
        LEFT JOIN notification_bursts b ON b.id=w.id LEFT JOIN oban_jobs j ON j.id=b.job_id
      """).rows

    %{
      members: members,
      max_staging_ms: stage_ms,
      staged_late: expired,
      windows: windows,
      missed: late,
      max_join_ms: join_ms,
      max_close_to_admit_ms: admission_ms,
      max_closer_selection_ms: selection_ms,
      max_receipt_to_settle_ms: repair_ms
    }
  end

  defp arrival(timeout) do
    receive do
      {"routine", pid, "/sink", id, at} -> {pid, id, at}
    after
      timeout ->
        raise "Missing Routine call #{inspect(metrics())} #{inspect(Repo.query!("SELECT worker,state,count(*) FROM oban_jobs GROUP BY worker,state").rows)}"
    end
  end

  def await_receipts(n, deadline) do
    unless Repo.aggregate(from(a in Attempt, where: a.status == "accepted"), :count) == n do
      if now() > deadline, do: raise("missing receipts")
      Process.sleep(25)
      await_receipts(n, deadline)
    end
  end

  defp verify(calls, ids, mode) do
    docs =
      for {_, id, _} <- calls do
        receive do
          {:payload, ^id, doc} -> {id, doc}
        after
          1000 -> raise "missing payload"
        end
      end

    check_payloads(docs, ids)
    check_receipts(length(ids) + 2)

    if mode == "on" do
      %{missed: 0} = metrics()
      true = Enum.all?(docs, fn {_, doc} -> doc["count"] == 10 end)
    end
  end

  def check_payloads(docs, ids, copies \\ 1, group_size \\ 10, prior \\ []) do
    expected =
      Repo.query!(
        """
        SELECT (CASE WHEN m.frozen THEN m.window_id ELSE o.id END)::text,o.projection->'body'
        FROM occurrences o LEFT JOIN notification_window_members m ON m.occurrence_id=o.id
        WHERE o.projection->'body'->>'urgency'='routine'
        AND NOT (o.id=ANY($1::uuid[]))
        """,
        [prior]
      ).rows

    actual = for {id, doc} <- docs, body <- Map.get(doc, "members", [doc]), do: [id, body]
    true = length(expected) == length(ids) * copies
    true = Enum.sort(expected) == Enum.sort(actual)

    # Reconstruct the intended host from the fixture, independently of the
    # stored partition and the renderer. No window can mix two host groups.
    hosts = ids |> Enum.with_index() |> Map.new(fn {id, i} -> {id, div(i, group_size)} end)

    memberships =
      Repo.query!("""
      SELECT m.window_id,i.assignment_id::text FROM notification_window_members m
      JOIN incidents i ON i.id=m.incident_id WHERE m.frozen
      """).rows

    for {_, group} <- Enum.group_by(memberships, &hd/1) do
      [_] = Enum.uniq_by(group, fn [_, id] -> Map.fetch!(hosts, id) end)
    end
  end

  def check_receipts(n) do
    ^n = Repo.aggregate(Attempt, :count)
    [[0]] = Repo.query!("SELECT count(*) FROM notification_claims").rows
    [[0]] = Repo.query!("SELECT count(*) FROM occurrences WHERE status <> 'delivered'").rows
    [[0]] = Repo.query!("SELECT count(*) FROM correlation_credits WHERE spent<>1").rows

    [[0]] =
      Repo.query!(
        "SELECT count(*) FROM notification_windows WHERE NOT repair_done AND state='sealed'"
      ).rows

    [[0]] =
      Repo.query!(
        "SELECT count(*) FROM notification_window_members m JOIN oban_jobs j ON j.id=m.job_id WHERE m.frozen AND (j.state <> 'completed' OR m.state <> 'ended')"
      ).rows
  end
end
