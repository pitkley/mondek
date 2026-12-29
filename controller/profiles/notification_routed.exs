# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# MIX_ENV=test PGPORT=55433 mix run --no-start profiles/notification_routed.exs 2 10
# Arguments: endpoint slots (2 or 3) and offered reports per second (10 or 40),
# --outage routine|immediate|changing|coverage|healthy|double 10|40 for a 5,000-output loss and dispatch timings,
# --urgent-loss 10|40 during a 5,000-interruption outage with Routine workers,
# --groups [5000|retry] for receiver counts across opening and withdrawal,
# --windows on|off|live HOSTS, --windows fence 2 or --windows plans for Routine windows,
# --windows cache 1000|5000 for transaction-local misses versus warm reads,
# --stage for a 5,000-interruption two-destination staging probe, or
# --held 0|100|400 for a new page alongside acknowledged Immediate messages.
Code.require_file("notification_ingestion.exs", __DIR__)
Code.require_file("notification_windows.exs", __DIR__)
Code.require_file("notification_window_plans.exs", __DIR__)
Code.require_file("notification_matched.exs", __DIR__)
Code.require_file("notification_upgrade_history.exs", __DIR__)
Code.require_file("notification_burst_restart.exs", __DIR__)

defmodule NotificationRoutedProfile do
  @moduledoc """
  A fresh isolated database and real staging, Oban workers, HTTP and receipt
  transactions. A named Oban instance holds the experimental queue limits
  constant independently of the controller's capacity reconciliation loop.

  The first wave of Routine calls stays busy for ten seconds. Measure the
  oldest queued job at the next arrival, then release the remaining calls
  immediately and verify every receipt. The --stage mode disables Routine
  transport. The --outage modes run both producers and track lock times.
  """
  import Ecto.Query

  alias Mondek.{
    Attempt,
    CorrelationCase,
    Fixtures,
    MonitoringLoss,
    NotificationDestinations,
    NotificationPolicy,
    NotificationProjectPreview,
    NotificationQueues,
    NotificationTransactions,
    Occurrence,
    Repo
  }

  @backlog 40
  @gaps 5000
  @withdrawable 60
  @peer "10000000-0000-4000-8000-000000000002"

  def init(owner), do: owner

  def call(conn, owner) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    [id] = Plug.Conn.get_req_header(conn, "x-mondek-occurrence")
    doc = Jason.decode!(body)

    if matched?() do
      send(owner, {:sample, id, conn.request_path, doc, now()})
    else
      if hd(System.argv()) == "--windows" do
        send(owner, {:payload, id, doc})
      end
    end

    if hd(System.argv()) == "--groups" do
      members = Map.get(doc, "members", [doc])

      send(
        owner,
        {:group, conn.request_path, id, doc["count"], doc["path"],
         Enum.map(members, & &1["kind"])}
      )
    end

    if hd(System.argv()) == "--outage" and
         get_in(doc, ["members", Access.at(0), "kind"]) == "interruption" do
      if System.argv() |> Enum.at(1) == "immediate" do
        true = (doc["initial"] == true and doc["count"] == 1) or doc["active_count"] == @gaps
      end

      send(owner, {:opening, conn.request_path, id, doc["count"], now()})
    end

    urgency = doc["urgency"] || get_in(doc, ["members", Access.at(0), "urgency"])
    unless matched?(), do: send(owner, {urgency, self(), conn.request_path, id, now()})

    if not matched?() and urgency == "routine" and
         hd(System.argv()) not in ["--groups", "--urgent-loss", "--outage"] do
      receive do
        :release -> :ok
      after
        20_000 -> raise "Receiver barrier timeout"
      end
    end

    if System.argv() == ["--groups", "retry"] and :ets.insert_new(__MODULE__, {conn.request_path}) do
      if conn.request_path == "/peer" do
        conn |> Plug.Conn.put_resp_header("retry-after", "32") |> Plug.Conn.send_resp(429, "")
      else
        Plug.Conn.send_resp(conn, 503, "")
      end
    else
      Plug.Conn.send_resp(conn, 204, "")
    end
  end

  defp matched?,
    do:
      match?(["--windows", "matched" | _], System.argv()) or
        match?(["--restart", _], System.argv())

  def run do
    :test = Mix.env()
    nil = System.get_env("DATABASE_URL")
    nil = System.get_env("MONDEK_NOTIFICATION_CONFIG_FILE")
    nil = Process.whereis(Repo)
    :manual = Application.fetch_env!(:mondek, Oban)[:testing]
    false = Application.fetch_env!(:mondek, :sweep_enabled)
    Logger.configure(level: :warning)
    for app <- [:ecto_sql, :postgrex, :bandit], do: {:ok, _} = Application.ensure_all_started(app)
    {:ok, sink} = Bandit.start_link(plug: {__MODULE__, self()}, ip: {127, 0, 0, 1}, port: 0)
    {:ok, {_, port}} = ThousandIsland.listener_info(sink)
    database = "mondek_routed_" <> String.replace(Ecto.UUID.generate(), "-", "")
    path = Path.join(System.tmp_dir!(), database <> ".json")

    config =
      Repo.config()
      |> Keyword.delete(:url)
      |> Keyword.merge(database: database, pool: DBConnection.ConnectionPool, pool_size: 12)

    Application.put_env(:mondek, Repo, config)
    :ok = Repo.__adapter__().storage_up(config)

    try do
      configure(path, port)

      history =
        if match?(["--restart", _], System.argv()) and System.get_env("MONDEK_UPGRADE") == "1" do
          NotificationBurstRestart.upgrade!(manifest(nil, nil))
        else
          {:ok, _, _} =
            Ecto.Migrator.with_repo(Repo, fn _ ->
              Ecto.Migrator.run(Repo, :up, all: true, log: false)
              Fixtures.seed_source_checks()
            end)

          nil
        end

      {:ok, _} = Application.ensure_all_started(:mondek)
      {:ok, _} = Fixtures.connect()

      loss =
        if hd(System.argv()) == "--urgent-loss" or
             match?(["--outage", "changing", _], System.argv()),
           do: NotificationIngestion.seed!()

      second =
        if match?(["--outage", "double", _], System.argv()), do: NotificationIngestion.seed!()

      unless history, do: install(loss, second)
      %{limit: 4, reserved: true} = NotificationTransactions.status()

      result =
        case System.argv() do
          ["--restart", phase] when phase in ["sealed", "accepted"] ->
            NotificationBurstRestart.run(phase, database, port, history)

          ["--windows", "matched", workload, batching] ->
            NotificationMatched.run(workload, batching, &workers/2)

          ["--windows", "cache", size] when size in ["1000", "5000"] ->
            NotificationWindowsProfile.cache(String.to_integer(size))

          ["--windows", "plans"] ->
            NotificationWindowPlans.run()

          ["--windows", "live", hosts, "3"] ->
            NotificationWindowsProfile.run("live", String.to_integer(hosts), &workers/2, nil)

          ["--windows", mode, hosts]
          when mode in ["on", "off", "live", "fence", "page-on", "page-off"] ->
            NotificationWindowsProfile.run(mode, String.to_integer(hosts), &workers/2, fn ->
              {probe("10000000-0000-4000-8000-000000000001", "capacity", "/sink"), locked_probe()}
            end)

          ["--held", count] when count in ["0", "100", "400"] ->
            held(String.to_integer(count))

          ["--locks"] ->
            locks()

          ["--groups"] ->
            groups(128)

          ["--groups", "retry"] ->
            :ets.new(__MODULE__, [:named_table, :public])
            groups(128)

          ["--groups", "5000"] ->
            groups(5000)

          ["--urgent-loss", rate] when rate in ["10", "40"] ->
            urgent_loss(loss, String.to_integer(rate))

          ["--outage", kind, rate]
          when kind in ["routine", "immediate", "changing", "coverage", "double", "healthy"] and
                 rate in ["10", "40"] ->
            outage(kind, String.to_integer(rate), loss, second)

          ["--stage"] ->
            stage(1)

          ["--stage", "2"] ->
            stage(2)

          [slots, rate] when slots in ["2", "3"] and rate in ["10", "40"] ->
            backlog(String.to_integer(slots), String.to_integer(rate))
        end

      IO.puts(Jason.encode!(result))
      if match?(%{over_limit: [_ | _]}, result), do: raise("case discovery exceeded 100 ms")
    after
      Application.stop(:mondek)
      File.rm(path)
      :ok = Repo.__adapter__().storage_down(config)
      Supervisor.stop(sink)
    end
  end

  def configure(path, port) do
    ids = ~w(sink peer)

    entries =
      for id <- ids,
          do: %{
            id: id,
            label: id,
            type: "webhook",
            url: "http://127.0.0.1:#{port}/#{id}",
            timeout_ms: 30_000
          }

    File.write!(path, Jason.encode!(%{active: ids, destinations: entries, revision: 1}))
    File.chmod!(path, 0o600)
    file = NotificationDestinations.load!(path)
    Application.put_env(:mondek, :notification_adapter, :webhook)
    Application.put_env(:mondek, :notification_destinations, file)
    Application.put_env(:mondek, :webhook, file.webhook)
  end

  defp manifest(probe, second) do
    runner = Fixtures.control()["installation_id"]

    health = %{
      "kind" => "health",
      "runner_id" => runner,
      "source_id" => "controller-fixture-source"
    }

    loss = %{"kind" => "runner", "runner_id" => runner}

    urgency =
      if match?(["--outage", "immediate", _], System.argv()), do: "immediate", else: "routine"

    route = fn id, priority, match, destinations ->
      %{
        "id" => id,
        "priority" => priority,
        "recipient" => "ops",
        "match" => match,
        "destinations" => destinations
      }
    end

    manifest = %{
      "version" => 1,
      "defaults" => %{"warn" => "routine", "crit" => "immediate", "loss" => urgency},
      "recipients" => [
        %{
          "id" => "ops",
          "destinations" => ~w(sink peer),
          "interrupting" => ~w(sink peer),
          "fallback" => "sink"
        }
      ],
      "operator" => %{"recipient" => "ops", "destination" => "sink"},
      "mappings" => [
        %{"id" => "source", "recipient" => "ops", "match" => health},
        %{"id" => "offline", "recipient" => "ops", "match" => loss}
      ],
      "routes" => [
        route.("primary", 1, %{"kind" => "health", "urgency" => "immediate"}, ["sink"]),
        route.(
          "secondary",
          2,
          Map.merge(health, %{"check_key" => @peer, "urgency" => "immediate"}),
          ["peer"]
        ),
        route.("outage", 1, Map.put(loss, "urgency", urgency), ~w(sink peer))
      ]
    }

    manifest =
      if second do
        {%{"installation_id" => runner}, assignment} = second
        match = %{"kind" => "runner", "runner_id" => runner}
        mapping = %{"id" => "second", "recipient" => "ops", "match" => match}

        health_mapping = %{
          "id" => "second-source",
          "recipient" => "ops",
          "match" => %{"kind" => "health", "runner_id" => runner, "source_id" => assignment}
        }

        route = route.("second-route", 1, Map.put(match, "urgency", urgency), ~w(sink peer))

        manifest
        |> Map.update!("mappings", &[mapping, health_mapping | &1])
        |> Map.update!("routes", &[route | &1])
      else
        manifest
      end

    manifest =
      if probe do
        {%{"installation_id" => runner}, assignment} = probe
        match = %{"kind" => "runner", "runner_id" => runner}
        mapping = %{"id" => "urgent-loss", "recipient" => "ops", "match" => match}

        health_mapping = %{
          "id" => "urgent-source",
          "recipient" => "ops",
          "match" => %{"kind" => "health", "runner_id" => runner, "source_id" => assignment}
        }

        override = %{
          "id" => "page",
          "priority" => 1,
          "runner_id" => runner,
          "loss" => "immediate"
        }

        page = route.("urgent", 1, Map.put(match, "urgency", "immediate"), ["sink"])

        manifest
        |> Map.put("loss_overrides", [override])
        |> Map.update!("mappings", &[mapping, health_mapping | &1])
        |> Map.update!("routes", &[page | &1])
      else
        manifest
      end

    manifest
  end

  defp install(probe, second) do
    manifest = manifest(probe, second)

    {:ok, %{valid: true, review_token: token}} =
      NotificationProjectPreview.review(%{"manifest" => manifest})

    {:ok, 1} = NotificationPolicy.install(manifest, token, 0, "capacity-profile", live: true)
  end

  defp workers(slots, fun) do
    opts =
      NotificationQueues.oban_options(
        repo: Repo,
        name: ProfileWorkers,
        queues: [
          notifications: 4,
          notification_staging: NotificationWindowsProfile.staging_workers(),
          notification_staging_immediate: 1,
          monitoring_staging: 1,
          monitoring_staging_immediate: 1,
          notification_comparisons: 2,
          notification_control: 1
        ],
        plugins: false,
        stage_interval: if(matched?() or hd(System.argv()) == "--stage", do: 1000, else: 100)
      )

    producers =
      NotificationQueues.producers(Application.fetch_env!(:mondek, :notification_destinations))

    queues =
      Enum.reduce(producers, opts[:queues], fn {_, {routine, _}}, acc ->
        if slots == 0,
          do: Keyword.delete(acc, routine),
          else: Keyword.put(acc, routine, slots - 1)
      end)

    # Disabling plugins also disables Oban's leader and scheduled-job staging.
    opts =
      if hd(System.argv()) in [
           "--locks",
           "--windows",
           "--held",
           "--stage",
           "--groups",
           "--urgent-loss",
           "--outage"
         ],
         do: Keyword.merge(opts, plugins: [], peer: {Oban.Peers.Isolated, leader?: true}),
         else: opts

    {:ok, pid} = Oban.start_link(Keyword.put(opts, :queues, queues))

    try do
      fun.()
    after
      Supervisor.stop(pid)
    end
  end

  # Hold the same occurrence first before admission, then during the
  # receiver call. Inspect committed counters from a separate connection.
  defp locks do
    sample("10000000-0000-4000-8000-000000000001", "capacity", "WARN")
    job = Repo.one!(from j in Oban.Job, where: j.worker == "Mondek.NotificationStagingWorker")
    :ok = Mondek.NotificationStagingWorker.perform(job)
    Repo.delete!(job)
    row = Repo.one!(Occurrence)
    job = Repo.one!(from j in Oban.Job, where: j.worker == "Mondek.RoutedNotificationWorker")
    first = hold(row.id)

    workers(2, fn ->
      wait(fn -> snoozed(job, 2) end)
      0 = Repo.aggregate(Attempt, :count)
      0 = (Repo.get(Mondek.CorrelationCredit, row.id) || %{spent: 0}).spent
      send(first.pid, :release)
      {:ok, :ok} = Task.await(first)
      {pid, id, _} = arrival("routine", "/sink")
      true = id == row.id
      second = hold(id)
      send(pid, :release)
      wait(fn -> snoozed(job, 4) and Repo.reload!(job).args["receipt"] != nil end)
      1 = Repo.aggregate(Attempt, :count)
      1 = Repo.get!(Mondek.CorrelationCredit, id).spent
      send(second.pid, :release)
      {:ok, :ok} = Task.await(second)
      wait(fn -> Repo.reload!(job).state == "completed" end)
      "delivered" = Repo.reload!(row).status
      1 = Repo.aggregate(Attempt, :count)
      1 = Repo.get!(Mondek.CorrelationCredit, id).spent
      %{snoozes: Repo.reload!(job).meta["snoozed"], attempts: Repo.reload!(job).attempt, spent: 1}
    end)
  end

  defp snoozed(job, count) do
    j = Repo.reload!(job)

    j.state == "scheduled" and j.attempt == 0 and (j.meta["snoozed"] || 0) >= count
  end

  defp hold(id) do
    parent = self()

    task =
      Task.async(fn ->
        Repo.transaction(fn ->
          Repo.one!(from o in Occurrence, where: o.id == ^id, lock: "FOR UPDATE")
          send(parent, :locked)

          receive do
            :release -> :ok
          after
            10000 -> raise "lock probe timed out"
          end
        end)
      end)

    receive do
      :locked -> task
    after
      2000 -> raise "owner lock unavailable"
    end
  end

  defp seed_backlog(size, health) do
    assignments =
      for _ <- 1..size//1 do
        {:ok, a} =
          Fixtures.create_source_fixture("python", "Queued alert", %{
            "path" => "/",
            "warn_percent" => 80,
            "crit_percent" => 90
          })

        a["id"]
      end

    prepared = Map.merge(Fixtures.control()["prepared"], Map.new(assignments, &{&1, 1}))
    {:ok, _} = Fixtures.connect(%{"prepared" => prepared})
    for id <- assignments, do: sample(id, "capacity", health)
    # Build the entire waiting population before releasing any transport.
    for job <- Repo.all(from j in Oban.Job, where: j.worker == "Mondek.NotificationStagingWorker") do
      :ok = Mondek.NotificationStagingWorker.perform(job)
    end

    Repo.delete_all(from j in Oban.Job, where: j.worker == "Mondek.NotificationStagingWorker")
    ^size = Repo.aggregate(Occurrence, :count)
  end

  defp held(count) do
    seed_backlog(count, "CRIT")

    for row <- Repo.all(Occurrence) do
      {:ok, _} =
        Fixtures.reviewed_acknowledgement_fixture(
          row.incident_id,
          3600,
          "Held alert",
          DateTime.utc_now()
        )
    end

    # Measure the initial admission pass separately from steady-state
    # latency. Keep Oban's stager running beyond two old snooze intervals.
    workers(2, fn ->
      started = now()

      parked = fn ->
        Repo.query!("""
        SELECT count(*), coalesce(sum(coalesce((j.meta->>'snoozed')::int,0)),0)::bigint
        FROM occurrences o JOIN oban_jobs j ON j.id=o.held_job_id
        WHERE j.state='scheduled' AND j.worker='Mondek.RoutedNotificationWorker'
          AND o.next_due_at > now() AND j.scheduled_at > now() + interval '1 minute'
        """).rows
      end

      wait(fn -> match?([[^count, _]], parked.()) end, 60_000)
      parked_ms = (now() - started) / 1000
      before = parked.()
      Process.sleep(2200)
      ^before = parked.()
      0 = Repo.aggregate(Attempt, :count)
      urgent = probe("10000000-0000-4000-8000-000000000001", "capacity", "/sink")
      ^before = parked.()
      1 = Repo.aggregate(Attempt, :count)
      %{held: count, initial_pass_ms: parked_ms, urgent: urgent}
    end)
  end

  defp backlog(slots, rate) do
    seed_backlog(@backlog, "WARN")
    started = now()
    probes = for _ <- 1..div(rate, 10), do: NotificationIngestion.start()

    workers(slots, fn ->
      wave = for _ <- 1..(slots - 1), do: arrival("routine", "/sink")
      urgent = probe("10000000-0000-4000-8000-000000000001", "capacity", "/sink")
      blocked = locked_probe()

      for {pid, _, entered} <- wave do
        Process.sleep(max(0, ceil((entered + 10_000_000 - now()) / 1000)))
        send(pid, :release)
      end

      second = arrival("routine", "/sink")

      oldest =
        Repo.query!(
          "SELECT extract(epoch FROM clock_timestamp()-min(inserted_at))::float8 FROM oban_jobs WHERE worker='Mondek.RoutedNotificationWorker' AND state='available'"
        ).rows

      [[age]] = oldest
      span = (elem(second, 2) - elem(hd(wave), 2)) / 1_000_000
      send(elem(second, 0), :release)
      for _ <- 1..(@backlog - slots), do: send(elem(arrival("routine", "/sink"), 0), :release)

      wait(fn ->
        Repo.aggregate(from(a in Attempt, where: a.status == "accepted"), :count) == @backlog + 2
      end)

      %{
        slots: slots,
        offered: rate,
        ingestion: stats(probes, started),
        urgent: urgent,
        case_lock: blocked,
        oldest_waiting_seconds: age,
        first_wave_per_second: (slots - 1) / span,
        queued: @backlog
      }
    end)
  end

  # Use the legacy transaction API for four long-lived contenders. Three
  # hold permits at a real case lock, leaving the fourth queued until release.
  defp locked_probe do
    c = Repo.insert!(%CorrelationCase{title: "Unrelated lock", inserted_at: Fixtures.at()})
    parent = self()

    lock = fn ->
      Repo.one!(from c0 in CorrelationCase, where: c0.id == ^c.id, lock: "FOR UPDATE")
    end

    holder =
      Task.async(fn ->
        Repo.transaction(fn ->
          lock.()
          send(parent, :locked)

          receive do
            :release -> :ok
          after
            8000 -> raise "Probe did not complete under lock"
          end
        end)
      end)

    receive do
      :locked -> :ok
    end

    tasks = for _ <- 1..4, do: Task.async(fn -> NotificationTransactions.transaction(lock) end)

    try do
      wait(fn -> NotificationTransactions.status().routine == 3 end)
      result = probe(@peer, "readiness", "/peer")
      %{routine: 3} = NotificationTransactions.status()
      result
    after
      send(holder.pid, :release)
      Task.await(holder)
      Enum.each(tasks, &Task.await/1)
    end
  end

  defp add_outputs(sample, prefix, count) do
    Repo.query!(
      """
      WITH sample AS (SELECT * FROM result_streams WHERE result_key=$3 LIMIT 1)
      INSERT INTO result_streams(id,assignment_id,result_key,label,target,environment)
      SELECT gen_random_uuid(),assignment_id,'extra-' || $2::text || '-' || n,label,target,environment
      FROM sample CROSS JOIN generate_series(1, $1::integer) n
      """,
      [count, prefix, sample]
    )
  end

  defp reconcile_runner(at, assignment) do
    {:ok, _} =
      Repo.transaction(fn ->
        Mondek.NotificationActivation.lock!()
        Mondek.Maintenance.lock!(:shared)
        MonitoringLoss.reconcile_runner!(Fixtures.control()["installation_id"], at, assignment)
      end)
  end

  defp seed_outage(events, gaps) do
    for wave <- 1..events do
      add_outputs("backlog", Integer.to_string(wave), if(wave == 1, do: gaps - 1, else: gaps))
      # Restrict the outage to the backlog assignment. The urgent report
      # should never restore one of the interruptions partway through staging.
      start = DateTime.add(Fixtures.at(), (wave - 1) * 100_000)

      for at <- [start, DateTime.add(start, 86_400)] do
        reconcile_runner(at, "10000000-0000-4000-8000-000000000003")
      end
    end
  end

  # Run the production loss pass on its normal completion-relative cadence.
  # Keep the other Sweeper housekeeping out of the isolated benchmark.
  defp start_sweeps do
    Task.async(fn ->
      event = [:mondek, :monitoring_loss, :coverage]
      :ok = :telemetry.attach({__MODULE__, self()}, event, &__MODULE__.coverage_time/4, self())

      try do
        sweeps([])
      after
        :telemetry.detach({__MODULE__, self()})
      end
    end)
  end

  def coverage_time(_, %{duration: duration}, _, pid) when pid == self(),
    do: send(pid, {:coverage, System.convert_time_unit(duration, :native, :microsecond) / 1000})

  def coverage_time(_, _, _, _), do: :ok

  defp sweeps(samples) do
    receive do
      :stop -> samples
    after
      1000 ->
        {us, {:ok, _}} = :timer.tc(fn -> MonitoringLoss.reconcile() end)

        receive do
          {:coverage, ms} -> sweeps([{us / 1000, ms} | samples])
        after
          0 -> raise "missing coverage timing"
        end
    end
  end

  defp stop_sweeps(task) do
    send(task.pid, :stop)
    [_ | _] = rows = Task.await(task, 60_000)
    {all, coverage} = Enum.unzip(rows)
    median = fn times -> Enum.at(Enum.sort(times), div(length(times), 2)) end

    %{
      passes: length(rows),
      median_ms: median.(all),
      coverage_median_ms: median.(coverage),
      coverage_max_ms: Enum.max(coverage)
    }
  end

  defp declarations(excluded) do
    revision = String.duplicate("a", 64)

    inventory =
      Repo.insert!(%Mondek.SourceInventory{
        runner_id: Fixtures.control()["installation_id"],
        source_id: "controller-fixture-source",
        revision: 1,
        source_revision: revision,
        payload: %{},
        received_at: Fixtures.at(),
        coverage_version: 1,
        coverage_revision: 1,
        coverage_received_at: Fixtures.at(),
        coverage_source_revision: revision,
        coverage_code_revision: revision,
        coverage_runtime_revision: revision,
        coverage_context: %{},
        coverage_confirmed: true
      })

    %Postgrex.Result{num_rows: @gaps} =
      Repo.query!(
        """
          INSERT INTO coverage_declarations(source_inventory_id, runner_id, source_id, source_key,
            result_key, scope_id, target_kind, target_key, target_label, check_label, result_label,
            selected, scope_resolved, definition_revision, assignment_id, exclusion_reason)
          SELECT $1, a.runner_id, a.source_id, a.source_key, s.result_key, replace(s.id::text, '-', '') || repeat('0',32),
            s.target->>'kind', s.target->>'key', s.target->>'label', a.label, s.label,
            NOT omitted, true, a.definition_revision, CASE WHEN NOT omitted THEN a.id END,
            CASE WHEN omitted THEN 'excluded' END
          FROM result_streams s JOIN assignments a ON a.id=s.assignment_id
          CROSS JOIN LATERAL (SELECT ($2::boolean AND s.result_key='capacity') AS omitted) e
          WHERE a.runner_id=$3
        """,
        [inventory.id, excluded, Ecto.UUID.dump!(inventory.runner_id)]
      )
  end

  defp outage("healthy", rate, _, _) do
    add_outputs("backlog", "healthy", @gaps - 3)
    declarations(false)
    Repo.query!("UPDATE runners SET last_seen_at=now()")
    Repo.query!("UPDATE assignments SET freshness_seconds=120, authorized_generation=1")

    Repo.query!(
      """
        UPDATE result_streams SET current=jsonb_build_object('generation',1,'session_id',r.session_id,
          'knowledge','fresh','health','OK','source_at',$1::text,'confirmed_observation_id',gen_random_uuid())
        FROM runners r
      """,
      [Mondek.Monitoring.iso(Mondek.Monitoring.now())]
    )

    started = now()
    probes = for _ <- 1..div(rate, 10), do: NotificationIngestion.start()
    sweeper = start_sweeps()
    Process.sleep(15_000)
    ingestion = stats(probes, started)
    sweep = stop_sweeps(sweeper)
    false = Repo.exists?(Mondek.MonitoringGap)
    false = Repo.exists?(Mondek.MonitoringIncident)
    %{kind: "healthy", offered: rate, ingestion: ingestion, sweep: sweep}
  end

  defp outage(kind, rate, probe, second) do
    add_outputs("readiness", "withdraw", @withdrawable)
    # The fixture already includes three outputs across its assignments.
    add_outputs("backlog", "stable", @gaps - @withdrawable - 3)
    declarations(kind == "coverage")

    if second do
      {runner, _} = second
      add_outputs("probe", "second", @gaps - 1)

      Repo.update_all(from(r in Mondek.Runner, where: r.id == ^runner["installation_id"]),
        set: [last_seen_at: Fixtures.at()]
      )
    end

    reconcile_runner(Fixtures.at(), nil)
    due = Mondek.Monitoring.now()

    :ok =
      :telemetry.attach_many(
        __MODULE__,
        [
          [:mondek, :monitoring_dispatch, :transaction],
          [:mondek, :monitoring_dispatch, :admission]
        ],
        &__MODULE__.dispatch_time/4,
        self()
      )

    try do
      workers(2, fn ->
        if second do
          {:ok, _} = MonitoringLoss.reconcile(due)
        else
          reconcile_runner(due, nil)
        end

        eligible = now()
        expected_events = if second, do: 2, else: 1

        wait(fn ->
          {:ok, _} = Mondek.NotificationComparison.tick()

          [[expected_events]] ==
            Repo.query!(
              "SELECT count(DISTINCT args->>'event_id') FROM oban_jobs WHERE worker='Mondek.NotificationComparison'"
            ).rows
        end)

        started = now()
        sweeper = start_sweeps()
        probes = for _ <- 1..div(rate, 10), do: NotificationIngestion.start()
        changes = if kind in ["changing", "coverage"], do: Task.async(fn -> withdraw(due, 0) end)
        count = if kind in ["immediate", "double"], do: 4, else: 2
        urgent = if probe, do: during_admission(probe)

        calls =
          for _ <- 1..count do
            receive do
              {:opening, path, id, total, at} ->
                %{path: path, id: id, total: total, after_ms: (at - eligible) / 1000}
            after
              180_000 -> raise "Missing outage opening"
            end
          end

        withdrawals =
          if changes do
            send(changes.pid, :stop)
            Task.await(changes, 30_000)
          else
            0
          end

        [[version]] =
          Repo.query!(
            "SELECT max(staging_version) FROM notification_decision_work WHERE kind='monitoring'"
          ).rows

        if changes, do: true = withdrawals > 0 and version > 2
        expected = Map.new(calls, &{Ecto.UUID.dump!(&1.id), &1.total})

        wait(
          fn ->
            Repo.query!(
              """
              SELECT m.envelope_id,count(DISTINCT a.occurrence_id)
              FROM notification_envelope_members m JOIN attempts a ON a.id=m.attempt_id
              WHERE m.envelope_id=ANY($1::uuid[]) AND a.status='accepted' GROUP BY 1
              """,
              [Map.keys(expected)]
            ).rows
            |> Map.new(fn [id, n] -> {id, n} end) == expected
          end,
          60_000
        )

        elapsed = (now() - eligible) / 1000
        ingestion = stats(probes, started)
        sweep = stop_sweeps(sweeper)

        # No opening may appear in more than one accepted envelope.
        # Include every attempted opening, even outside the expected calls.
        true = map_size(expected) == count
        total = Enum.sum(Map.values(expected))

        true =
          Repo.query!("""
            SELECT count(*), count(DISTINCT a.occurrence_id)
            FROM attempts a JOIN occurrences o ON a.occurrence_id=o.id
            WHERE o.monitoring_incident_id IS NOT NULL AND o.projection->>'purpose'='failure'
          """).rows == [[total, total]]

        for path <- ["/peer", "/sink"] do
          totals = for %{path: ^path, total: total} <- calls, do: total

          case kind do
            "immediate" ->
              [first, rest] = totals
              true = first in 1..16 and first + rest == @gaps

            "double" ->
              [@gaps, @gaps] = totals

            _ ->
              [total] = totals
              true = total in (@gaps - withdrawals)..@gaps
          end
        end

        timings = drain_timings(%{})
        %{admission: [_ | _], receipt: [_ | _]} = timings

        %{
          kind: kind,
          offered: rate,
          ingestion: ingestion,
          sweep: sweep,
          urgent_health: urgent,
          withdrawals: withdrawals,
          version: version,
          calls: Enum.map(calls, &Map.delete(&1, :id)),
          receipts_ms: elapsed,
          transactions_ms: timings
        }
      end)
    after
      :telemetry.detach(__MODULE__)
    end
  end

  defp withdraw(_, @withdrawable), do: raise("No complete opening during 60 withdrawals")

  defp withdraw(due, n) do
    receive do
      :stop -> n
    after
      2000 ->
        at = DateTime.add(due, 2 * (n + 1))
        key = "extra-withdraw-#{n + 1}"

        {1, _} =
          Repo.update_all(from(s in Mondek.ResultStream, where: s.result_key == ^key),
            set: [retired_at: at]
          )

        reconcile_runner(at, @peer)
        {:ok, _} = Mondek.NotificationComparison.tick()
        withdraw(due, n + 1)
    end
  end

  # Start an independent runner's real health report after the worker
  # has the loss lock and the large group, before debiting its credits.
  defp during_admission(probe) do
    receive do
      {:admitting, n} when n > 4000 -> :ok
    after
      180_000 -> raise "No large admission"
    end

    started = now()
    NotificationIngestion.urgent!(probe)
    eligible = now()
    {_, id, called} = arrival("immediate", "/sink")
    wait(fn -> Repo.get!(Occurrence, id).status == "delivered" end)

    %{
      ingest_ms: (eligible - started) / 1000,
      after_commit_ms: (called - eligible) / 1000,
      end_to_end_ms: (called - started) / 1000
    }
  end

  def dispatch_time(_, %{members: n}, _, owner), do: send(owner, {:admitting, n})

  def dispatch_time(_, %{duration: duration}, %{phase: phase}, owner) do
    send(
      owner,
      {:timing, phase, System.convert_time_unit(duration, :native, :microsecond) / 1000}
    )
  end

  defp drain_timings(acc) do
    receive do
      {:timing, phase, ms} -> drain_timings(Map.update(acc, phase, [ms], &(&1 ++ [ms])))
    after
      0 -> acc
    end
  end

  defp groups(count) do
    seed_outage(1, count)
    {:ok, 1} = Mondek.NotificationComparison.tick()

    workers(2, fn ->
      opening = group_wave(count, 2 * count, "interruption")
      at = DateTime.add(Fixtures.at(), 86401)
      Repo.update_all(Mondek.ResultStream, set: [retired_at: at])
      {:ok, _} = MonitoringLoss.reconcile(DateTime.add(at, 1))
      {:ok, _} = Mondek.NotificationComparison.tick()
      closing = group_wave(count, 4 * count, "withdrawal")
      %{interruptions: count, opening: opening, closing: closing}
    end)
  end

  defp group_wave(count, expected, kind) do
    wait(
      fn ->
        Repo.aggregate(from(o in Occurrence, where: o.status == "delivered"), :count) == expected
      end,
      300_000
    )

    retry = System.argv() == ["--groups", "retry"]
    waves = if retry and kind == "interruption", do: 2, else: 1
    true = Repo.aggregate(Attempt, :count) == expected + if(retry, do: count * 2, else: 0)
    ^expected = Repo.aggregate(from(a in Attempt, where: a.status == "accepted"), :count)
    calls = drain([])

    true = length(calls) == MapSet.size(MapSet.new(calls, &elem(&1, 1)))

    for path <- ["/peer", "/sink"], into: %{} do
      sizes =
        for {^path, _, ^count, "/notifications", kinds} <- calls do
          true = Enum.all?(kinds, &(&1 == kind))
          length(kinds)
        end

      true = sizes == List.duplicate(20, waves)
      true = length(calls) == waves * 2
      {path, %{calls: length(sizes), authorized: count, excerpt: hd(sizes)}}
    end
  end

  defp drain(acc) do
    receive do
      {:group, path, id, total, link, kinds} -> drain([{path, id, total, link, kinds} | acc])
    after
      0 -> acc
    end
  end

  # Hold back a single loss on a second real runner until at least one
  # Routine page has committed. Time from the end of the loss transaction.
  defp urgent_loss({runner, assignment}, rate) do
    baseline = DateTime.utc_now()

    reconcile = fn at ->
      {:ok, _} =
        Repo.transaction(fn ->
          Mondek.NotificationActivation.lock!()
          Mondek.Maintenance.lock!(:shared)
          MonitoringLoss.reconcile_runner!(runner["installation_id"], at, assignment)
        end)
    end

    reconcile.(baseline)
    seed_outage(1, @gaps)
    {:ok, 1} = Mondek.NotificationComparison.tick()

    workers(2, fn ->
      wait(
        fn ->
          Repo.exists?(Occurrence) and
            Repo.exists?(
              from j in Oban.Job,
                where: j.worker == "Mondek.NotificationComparison" and j.state == "completed"
            )
        end,
        60_000
      )

      start = now()
      probes = for _ <- 1..div(rate, 10), do: NotificationIngestion.start()
      before = Repo.aggregate(Occurrence, :count)
      true = before in 1..(2 * @gaps - 1)
      started = now()
      reconcile.(DateTime.add(baseline, 86_400))
      eligible = now()
      {_, id, called} = arrival("immediate", "/sink")

      wait(fn ->
        Repo.query!(
          """
            SELECT FROM notification_envelope_members m JOIN attempts a ON a.id=m.attempt_id
            WHERE m.envelope_id=$1 AND a.status='accepted'
          """,
          [Ecto.UUID.dump!(id)]
        ).num_rows == 1
      end)

      receipt = now()
      true = Repo.aggregate(Occurrence, :count) < 2 * @gaps
      true = Repo.exists?(from j in Oban.Job, where: j.queue == "monitoring_staging_immediate")

      wait(
        fn ->
          Repo.aggregate(from(o in Occurrence, where: o.status == "delivered"), :count) ==
            2 * @gaps + 1
        end,
        300_000
      )

      %{
        interruptions: @gaps,
        messages_before: before,
        ingestion: stats(probes, start),
        offered: rate,
        ingest_ms: (eligible - started) / 1000,
        first_call_ms: (called - eligible) / 1000,
        receipt_ms: (receipt - eligible) / 1000,
        elapsed_ms: (now() - start) / 1000
      }
    end)
  end

  defp staging_count do
    [[count]] =
      Repo.query!(
        "SELECT count(*) FROM notification_decision_work WHERE kind='monitoring' AND staging_job IS NOT NULL"
      ).rows

    count
  end

  defp stage(events) do
    seed_outage(events, @gaps)
    total = events * @gaps
    [[^total]] = Repo.query!("SELECT count(*) FROM monitoring_interruptions").rows

    {:ok, ^events} = Mondek.NotificationComparison.tick()

    workers(0, fn ->
      started = now()

      wait(
        fn ->
          Repo.exists?(Occurrence) and
            Repo.aggregate(
              from(j in Oban.Job,
                where: j.worker == "Mondek.NotificationComparison" and j.state == "completed"
              ),
              :count
            ) == events
        end,
        60_000
      )

      ^events = staging_count()
      urgent = probe(@peer, "readiness", "/peer")

      {deny_us, {:ok, "pending"}} =
        :timer.tc(fn ->
          Mondek.NotificationRestrictions.deny(
            Ecto.UUID.generate(),
            "ops",
            "runner:" <> Ecto.UUID.generate(),
            "profile"
          )
        end)

      ^events = staging_count()

      wait(
        fn ->
          Process.sleep(100)
          staging_count() == 0
        end,
        300_000
      )

      count =
        Repo.aggregate(from(o in Occurrence, where: not is_nil(o.monitoring_incident_id)), :count)

      expected = 2 * total
      ^expected = count

      elapsed = now() - started

      [[event]] =
        Repo.query!(
          "SELECT event_id::text FROM notification_decision_work WHERE kind='monitoring' ORDER BY event_id LIMIT 1"
        ).rows

      ids =
        Repo.all(from o in Occurrence, where: not is_nil(o.monitoring_incident_id), select: o.id)
        |> MapSet.new()

      parent = self()

      replay =
        Task.async(fn ->
          :ok =
            :telemetry.attach(
              __MODULE__,
              [:mondek, :repo, :query],
              &__MODULE__.guard/4,
              {self(), parent}
            )

          try do
            Mondek.NotificationQualification.stage(event)
          after
            :telemetry.detach(__MODULE__)
          end
        end)

      receive do
        :guard -> :ok
      after
        5000 -> raise "Replay never acquired the recipient guard"
      end

      {revoke_us, {:ok, "pending"}} =
        :timer.tc(fn ->
          Mondek.NotificationRestrictions.deny(Ecto.UUID.generate(), "ops", "*", "profile")
        end)

      nil = Task.yield(replay, 0)
      {:ok, reused} = Task.await(replay, 120_000)
      true = Enum.all?(reused, &(&1.id in ids))

      ^expected =
        Repo.aggregate(from(o in Occurrence, where: not is_nil(o.monitoring_incident_id)), :count)

      {:ok, :blocked} = Mondek.NotificationQualification.admit_routed(Enum.at(ids, 0))

      %{
        deny_ms: deny_us / 1000,
        revoke_ms: revoke_us / 1000,
        replay_ms: (now() - started - elapsed) / 1000,
        reused: length(reused),
        interruptions: total,
        messages: count,
        elapsed_ms: elapsed / 1000,
        urgent: urgent
      }
    end)
  end

  def guard(_, _, %{query: sql}, {pid, parent}) when self() == pid do
    if String.contains?(sql, "notification_recipient_guards") and
         String.contains?(sql, "FOR SHARE") and !Process.put(:triggered, true),
       do: send(parent, :guard)
  end

  def guard(_, _, _, _), do: :ok

  defp sample(id, key, health) do
    report =
      Fixtures.measurement(health, 1, %{"assignment_id" => id})
      |> put_in(["results", Access.at(0), "key"], key)

    "current" = Fixtures.disposition(Fixtures.ingest(report))
  end

  # Measure from the end of ingestion (committed eligibility) and also from
  # its start. Receipt time includes up to one polling interval plus SQL.
  defp probe(assignment, key, path) do
    started = now()
    sample(assignment, key, "CRIT")
    eligible = now()
    {_, id, called} = arrival("immediate", path)
    wait(fn -> Repo.get!(Occurrence, id).status == "delivered" end)
    receipt = now()

    [[stage, deliver]] =
      Repo.query!(
        """
        SELECT extract(epoch FROM (s.attempted_at-s.inserted_at))::float8*1000,
          extract(epoch FROM (j.attempted_at-j.inserted_at))::float8*1000
        FROM occurrences o
        JOIN LATERAL (
          SELECT attempted_at,inserted_at FROM oban_jobs
          WHERE args->>'event_id'=o.projection->>'event' AND worker='Mondek.NotificationStagingWorker'
          ORDER BY attempted_at,id LIMIT 1
        ) s ON true
        JOIN oban_jobs j ON j.args->>'occurrence_id'=o.id::text
        WHERE o.id=$1 AND j.worker='Mondek.RoutedNotificationWorker'
        """,
        [Ecto.UUID.dump!(id)]
      ).rows

    %{
      ingest_ms: (eligible - started) / 1000,
      first_call_ms: (called - eligible) / 1000,
      end_to_end_ms: (called - started) / 1000,
      receipt_ms: (receipt - eligible) / 1000,
      staging_lag_ms: stage,
      dispatch_lag_ms: deliver
    }
  end

  defp stats(probes, started) do
    rows = Enum.flat_map(probes, &NotificationIngestion.stop(&1).samples)
    true = Enum.all?(rows, &is_nil(&1.error))

    p95 = fn key ->
      rows
      |> Enum.map(&Map.fetch!(&1, key))
      |> Enum.sort()
      |> Enum.at(ceil(length(rows) * 0.95) - 1)
    end

    %{
      samples: length(rows),
      achieved_per_second: length(rows) * 1_000_000 / (now() - started),
      ingestion_p95_ms: p95.(:latency_ms),
      loss_lock_p95_ms: p95.(:loss_lock_ms),
      loss_lock_max_ms: Enum.max(Enum.map(rows, & &1.loss_lock_ms)),
      checkout_p95_ms: p95.(:checkout_ms)
    }
  end

  defp arrival(kind, path) do
    receive do
      {^kind, pid, ^path, id, at} -> {pid, id, at}
    after
      5000 -> raise "Missing #{kind} delivery at #{path}"
    end
  end

  defp wait(fun, timeout \\ 5000) do
    deadline = now() + timeout * 1000
    until_true(fun, deadline)
  end

  defp until_true(fun, deadline) do
    unless fun.() do
      if now() > deadline, do: raise("Deadline exceeded")
      Process.sleep(10)
      until_true(fun, deadline)
    end
  end

  defp now, do: System.monotonic_time(:microsecond)
end

case System.argv() do
  ["--restart-child", phase, database, port] ->
    NotificationBurstRestart.child(
      phase,
      database,
      String.to_integer(port),
      &NotificationRoutedProfile.configure/2
    )

  _ ->
    NotificationRoutedProfile.run()
end
