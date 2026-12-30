# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationCollectionTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    NotificationCollection,
    NotificationCollectionChecks,
    NotificationComparisonFixture,
    NotificationFanout,
    NotificationPolicy,
    NotificationQualification,
    NotificationScheduler,
    NotificationStagingWorker,
    ResultStream
  }

  @endpoint MondekWeb.Endpoint

  defp assert_history(id, expected, absent) do
    import Phoenix.ConnTest, only: [get: 2]
    import Phoenix.LiveViewTest

    for suffix <- ["", "/full"] do
      {:ok, view, _} = live(Phoenix.ConnTest.build_conn(), "/notifications/#{id}#{suffix}")
      selector = "[data-notification-body] [data-batch-history]"
      for text <- expected, do: assert(has_element?(view, selector, text))
      for text <- absent, do: refute(has_element?(view, selector, text))
    end
  end

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} = context do
    Repo.query!("TRUNCATE notification_collection_changes CASCADE")

    if context[:loopback] do
      sink =
        cond do
          context[:stall] -> {:stall, self(), context[:stall]}
          context[:retry_after] -> {:delay, self(), context[:retry_after]}
          context[:transient] -> {self(), start_supervised!({Agent, fn -> 0 end})}
          true -> self()
        end

      pid = start_supervised!({Bandit, plug: {__MODULE__, sink}, port: 0, ip: {127, 0, 0, 1}})
      {:ok, {_, port}} = ThousandIsland.listener_info(pid)
      NotificationFanout.configure(dir, "http://127.0.0.1:#{port}")
    else
      NotificationFanout.configure(dir)
    end

    if context[:stall] do
      file = Application.fetch_env!(:mondek, :notification_destinations)
      file = put_in(file.webhook.destinations["a"].timeout_ms, 30_000)
      Application.put_env(:mondek, :notification_destinations, file)
      Application.put_env(:mondek, :webhook, file.webhook)
    end

    if context[:smtp_reject] do
      {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(socket)
      parent = self()

      spawn_link(fn ->
        {:ok, client} = :gen_tcp.accept(socket, 10000)
        :ok = :gen_tcp.send(client, "554 Delivery refused\r\n")
        :gen_tcp.close(client)
        send(parent, :rejected)
      end)

      to = "ops@example.invalid"

      options = [
        destination_id: "a",
        to: to,
        from: "sender@example.invalid",
        host: "127.0.0.1",
        port: port,
        timeout_ms: 2000,
        transport: :plain
      ]

      file = Application.fetch_env!(:mondek, :notification_destinations)
      file = put_in(file.destinations["a"], %{type: :smtp, to: to, label: "Mail"})
      Application.put_env(:mondek, :notification_destinations, %{file | smtp: %{to => options}})
    end

    if context[:reboot] do
      for n <- 1..Map.get(context, :services, 12) do
        {:ok, _} =
          create_source_fixture("service", "Service #{n}", %{
            "path" => "/",
            "warn_percent" => 80,
            "crit_percent" => 90
          })
      end
    end

    prepared = Map.new(Repo.all(Assignment), &{&1.id, 1})
    {:ok, _} = Monitoring.control(control(%{"prepared" => prepared}), Monitoring.now())
    NotificationComparisonFixture.install!()
    Repo.update_all(ResultStream, set: [environment: "prod"])

    hosts =
      for s <- Repo.all(ResultStream),
          do: %{
            "host" => "web",
            "environment" => "prod",
            "target_kind" => "host",
            "target_key" => s.target["key"]
          }

    prior = NotificationPolicy.snapshot!(1)

    prior =
      update_in(
        prior.manifest["mappings"],
        &Enum.filter(&1, fn m -> m["match"]["kind"] == "health" end)
      )

    prior =
      if context[:burst_profile] && System.get_env("MONDEK_BURST_RUNNERS") != "single" do
        # Match the independent installations used by notification_burst.exs.
        grants =
          for id <-
                Repo.all(from a in Assignment, where: like(a.label, "Service %"), select: a.id) do
            runner = %{
              "installation_id" => id,
              "session_id" => control()["session_id"],
              "prepared" => %{id => 1}
            }

            {:ok, _} =
              Monitoring.control(control(Map.put(runner, "prepared", %{})), Monitoring.now())

            Repo.update_all(from(a in Assignment, where: a.id == ^id), set: [runner_id: id])
            {:ok, _} = Monitoring.control(control(runner), Monitoring.now())

            %{
              "id" => "service-" <> id,
              "recipient" => "ops",
              "match" => %{
                "runner_id" => id,
                "source_id" => "controller-fixture-source",
                "kind" => "health"
              }
            }
          end

        put_in(prior.manifest["mappings"], grants)
      else
        prior
      end

    route = %{
      "id" => "collect",
      "recipient" => "ops",
      "priority" => 2,
      "match" => %{"kind" => "health", "urgency" => "routine"},
      "batch" => %{},
      "destinations" => ["a"]
    }

    routes =
      if context[:rule_change] do
        critical =
          route
          |> Map.put("id", "critical")
          |> Map.put("priority", 3)
          |> put_in(["match", "severity"], "CRIT")

        [critical, route] |> Enum.map(&Map.put(&1, "batch", %{"window_seconds" => 300}))
      else
        [route]
      end

    manifest =
      prior.manifest
      |> Map.merge(%{
        "defaults" => %{"crit" => "routine", "warn" => "routine"},
        "batch_hosts" => hosts,
        "routes" => routes
      })

    if context[:reviewed] do
      manifest =
        Map.put(manifest, "mappings", NotificationPolicy.snapshot!(1).manifest["mappings"])

      assert {:ok, 2} = apply_reviewed(manifest)
    else
      # Isolate worker tests from inventory and activation checks.
      Repo.query!(
        "INSERT INTO notification_policy_snapshots(revision,manifest,endpoints,actor,live) VALUES(2,$1,$2,'test',true)",
        [manifest, prior.endpoints]
      )

      Repo.query!("UPDATE notification_policy_pointer SET revision=2")
    end

    :ok
  end

  defp apply_reviewed(manifest) do
    assert {:ok, %{valid: true} = review} =
             Mondek.NotificationProjectPreview.review(%{"manifest" => manifest})

    NotificationPolicy.install(manifest, review.review_token, review.revision, "operator",
      live: true
    )
  end

  for elapsed <- [false, true] do
    @tag reboot: true, loopback: true, reviewed: true
    test "chosen Routine keeps the first eligibility window, elapsed #{elapsed}" do
      at = DateTime.add(NotificationScheduler.now(), if(unquote(elapsed), do: -600, else: -1))
      assert disposition(capture_report(measurement("CRIT"), at)) == "current"
      [[event]] = Repo.query!("SELECT event_id::text FROM notification_decision_work").rows
      group = %{Mondek.ChoiceFixture.group() | "routes" => ["collect"]}
      assert {:ok, _} = NotificationStagingWorker.stage_choices(event, [group], 0, 1)
      [[id]] = Repo.query!("SELECT id FROM notification_selections").rows

      assert {:ok, :ok} =
               Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, nil) end)

      assert {:ok, rows} = NotificationQualification.stage(event)
      row = Enum.find(rows, &(&1.destination == "webhook:a"))
      assert row.projection["choice_id"] == id
      members = Repo.query!("SELECT first_at FROM notification_window_members").rows

      if unquote(elapsed) do
        assert members == []
      else
        assert [[first]] = members
        assert abs(DateTime.diff(first, at, :millisecond)) < 10
      end
    end
  end

  defp remove_batching do
    direct =
      NotificationPolicy.snapshot!(2).manifest
      |> Map.delete("batch_hosts")
      |> update_in(["routes", Access.all()], &Map.delete(&1, "batch"))

    apply_reviewed(direct)
  end

  @tag reboot: true, loopback: true, reviewed: true
  test "removal before staging preserves delivery without opening a new window" do
    assert disposition(capture_report(measurement("CRIT", 1), NotificationScheduler.now())) ==
             "current"

    assert {:ok, 3} = remove_batching()

    for job <-
          Repo.all(from j in Oban.Job, where: j.worker == ^inspect(NotificationStagingWorker)),
        do: :ok = NotificationStagingWorker.perform(job)

    assert [] = Repo.query!("SELECT FROM notification_window_members").rows

    [[id]] =
      Repo.query!(
        "SELECT j.id FROM oban_jobs j JOIN occurrences o ON j.args->>'occurrence_id'=o.id::text WHERE o.projection->>'revision'='2' AND o.projection->>'destination'='a'"
      ).rows

    assert :ok = Mondek.RoutedNotificationWorker.perform(Repo.get!(Oban.Job, id))
    assert_receive {:received, _, _}
  end

  @tag reboot: true, loopback: true, reviewed: true
  test "reviewed removal still enforces a fresh denial before dispatch" do
    {job, _} = sealed()
    assert {:ok, 3} = remove_batching()

    assert {:ok, "pending"} =
             Mondek.NotificationRestrictions.deny(Ecto.UUID.generate(), "ops", "*", "operator")

    assert {:ok, :changed} = admit_setup(job)

    assert [[12]] =
             Repo.query!("SELECT count(*) FROM notification_window_members WHERE state='blocked'").rows

    refute Repo.exists?(Attempt)
    refute_receive {:received, _, _}
  end

  @tag reboot: true, loopback: true, reviewed: true
  test "reviewed removal drains a waiting window and new failures bypass collection" do
    {key, deadline, ids} = reboot()
    assert {:ok, 12} = collect(key)
    assert {:ok, removal} = NotificationPolicy.review_removal()

    assert {:error, :outstanding_endpoint} =
             NotificationPolicy.remove(removal.review_token, 2, "operator", live: true)

    assert {:ok, 3} = remove_batching()
    stage()
    assert [[12]] = Repo.query!("SELECT count(*) FROM notification_window_members").rows

    [[job]] =
      Repo.query!(
        "SELECT j.id FROM oban_jobs j JOIN occurrences o ON j.args->>'occurrence_id'=o.id::text WHERE o.projection->>'revision'='3' AND o.projection->>'destination'='a' AND NOT (o.projection ? 'batch')"
      ).rows

    assert :ok = Mondek.RoutedNotificationWorker.perform(Repo.get!(Oban.Job, job))
    assert_receive {:received, _, direct_body}
    refute Jason.decode!(direct_body)["members"]
    assert {:ok, _} = collect(key, fn -> deadline end)
    assert :ok = perform_setup(closer())
    assert_receive {:received, _, body}
    assert %{"count" => 12} = Jason.decode!(body)
    recover_service(hd(ids))
    run_staging()
    assert [[12]] = Repo.query!("SELECT count(*) FROM notification_window_members").rows

    [[closure]] =
      Repo.query!(
        "SELECT j.id FROM oban_jobs j JOIN occurrences o ON j.args->>'occurrence_id'=o.id::text WHERE o.kind='resolved' AND o.projection->>'destination'='a'"
      ).rows

    assert :ok = Mondek.RoutedNotificationWorker.perform(Repo.get!(Oban.Job, closure))
    assert_receive {:received, _, recovery}
    refute Jason.decode!(recovery)["members"]
    assert [] = Repo.query!("SELECT FROM notification_claims").rows
  end

  defp stage(health \\ "CRIT", sequence \\ 1) do
    assert disposition(capture_report(measurement(health, sequence), NotificationScheduler.now())) ==
             "current"

    run_staging()
  end

  defp capture_report(report, time) do
    capture_reports([timestamp_report(report, time)], time)
  end

  defp capture_reports([first | _] = rows, time) do
    Monitoring.ingest(envelope(rows, %{"installation_id" => first["installation_id"]}), time)
  end

  defp timestamp_report(report, time) do
    report
    |> Map.put("started_at", DateTime.to_iso8601(DateTime.add(time, -50, :millisecond)))
    |> Map.put("evaluated_at", DateTime.to_iso8601(time))
    |> put_in(["results", Access.at(0), "source_at"], DateTime.to_iso8601(time))
  end

  defp run_staging do
    for job <-
          Repo.all(from j in Oban.Job, where: j.worker == ^inspect(NotificationStagingWorker)),
        do: :ok = NotificationStagingWorker.perform(job)

    [row | _] =
      Repo.query!(
        "SELECT partition_key, occurrence_id::text, first_at, deadline FROM notification_window_members ORDER BY attention_revision DESC"
      ).rows

    row
  end

  for gate <- [:none, :ack, :maintenance] do
    test "delayed staging counts time since release of #{gate}" do
      capture = DateTime.add(NotificationScheduler.now(), -120)
      assert disposition(capture_report(measurement("CRIT"), capture)) == "current"
      incident = Repo.one!(Incident)

      expected =
        case unquote(gate) do
          :none ->
            capture

          :ack ->
            {:ok, _} = reviewed_acknowledgement_fixture(incident.id, 60, "checking", capture)
            DateTime.add(capture, 60)

          :maintenance ->
            {:ok, _} =
              reviewed_maintenance_fixture(incident.assignment_id, 60, "checking", capture)

            Repo.one!(Mondek.MaintenanceWindow).ends_at
        end

      [key, _, ^expected, deadline] = run_staging()
      assert deadline == DateTime.add(expected, 30)
      assert {:ok, 1} = collect(key)
      assert [["direct"]] = Repo.query!("SELECT state FROM notification_window_members").rows
    end
  end

  defp predict(id) do
    prepared =
      NotificationCollectionChecks.prepare([id])
      |> NotificationCollectionChecks.prepare_failures()

    assert {_, _} = prepared.failures[id]
    prepared
  end

  defp parity(id, prepared \\ nil) do
    {:ok, direct} = NotificationQualification.collection_check(id)
    prepared = prepared || NotificationCollectionChecks.prepare([id])

    {:ok, [loaded]} =
      retry_setup(fn ->
        Repo.transaction(fn ->
          {^prepared, locks, deadline} = NotificationCollectionChecks.lock_subset!(prepared)
          NotificationCollectionChecks.evaluate!(prepared, locks, deadline)
        end)
      end)

    assert Map.drop(loaded, [:at]) == Map.drop(direct, [:at])
    direct.result
  end

  test "a blocked occurrence rolls back the acquisition and stays due" do
    [key, id, _, _] = stage()

    Repo.transaction(fn ->
      Repo.one!(from o in Occurrence, where: o.id == ^id, lock: "FOR UPDATE")
      result = Task.async(fn -> NotificationCollection.collect(key) end) |> Task.await()
      assert result in [{:error, :budget}, {:error, :notification_lock_timeout}]

      assert [["candidate", true]] =
               Repo.query!("SELECT state,due_at IS NOT NULL FROM notification_window_members").rows

      assert [] = Repo.query!("SELECT id FROM notification_windows").rows
    end)

    assert {:ok, 1} = collect(key)
    assert [["waiting"]] = Repo.query!("SELECT state FROM notification_window_members").rows
  end

  test "paused delivery holds both paths" do
    [_, id, _, _] = stage()
    set_notification_adapter(:off)
    assert :held = parity(id)
  end

  for edit <- [:grant, :endpoint, :batch] do
    test "both loaders honor pinned ownership after changing #{edit}" do
      [_, id, _, _] = stage()
      %{manifest: m, endpoints: e} = NotificationPolicy.snapshot!(2)

      {manifest, endpoints} =
        case unquote(edit) do
          :grant ->
            {Map.update!(m, "mappings", &Enum.reject(&1, fn r -> r["id"] == "primary" end)), e}

          :endpoint ->
            {m, Map.put(e, "a", e["b"])}

          :batch ->
            {update_in(m, ["routes", Access.all()], &Map.delete(&1, "batch")), e}
        end

      Repo.query!(
        "INSERT INTO notification_policy_snapshots(revision,manifest,endpoints,actor,live) VALUES(3,$1,$2,'test',true)",
        [manifest, endpoints]
      )

      Repo.query!("UPDATE notification_policy_pointer SET revision=3")

      if unquote(edit) == :batch do
        assert {:ok, _} = parity(id)
      else
        assert :blocked = parity(id)
      end
    end
  end

  test "denial takes precedence over an acknowledgement" do
    [_, id, _, _] = stage()

    {:ok, _} =
      reviewed_acknowledgement_fixture(
        Repo.one!(Incident).id,
        3600,
        "checking",
        NotificationScheduler.now()
      )

    {:ok, _} = Mondek.NotificationRestrictions.deny(Ecto.UUID.generate(), "ops", "*", "operator")
    assert :blocked = parity(id)
  end

  test "a retired output ends both paths" do
    [_, id, _, _] = stage()
    stream = Repo.one!(Incident).stream_id

    Repo.update_all(from(s in ResultStream, where: s.id == ^stream),
      set: [retired_at: NotificationScheduler.now()]
    )

    assert :ended = parity(id)
  end

  @tag :reboot
  test "a case acknowledgement holds a collected member" do
    reboot()

    episodes =
      Repo.all(Incident) |> Enum.take(2) |> Enum.map(&%{"type" => "individual", "id" => &1.id})

    proposal = %{
      "action" => "create",
      "request_id" => Ecto.UUID.generate(),
      "title" => "Related",
      "reason" => "Reboot",
      "episodes" => episodes
    }

    now = NotificationScheduler.now()
    {:ok, review} = Mondek.Correlations.preview(proposal, now)
    {:ok, r} = Mondek.Correlations.apply(review["review_token"], now)

    {:ok, preview} =
      Mondek.CaseControls.preview(
        r["case_id"],
        %{
          "action" => "acknowledge",
          "note" => "Investigating",
          "request_id" => Ecto.UUID.generate()
        },
        now
      )

    {:ok, _} = Mondek.CaseControls.apply(preview["review_token"], now)
    incident_id = hd(episodes)["id"]

    id =
      Repo.one!(
        from o in Occurrence,
          where: o.incident_id == ^incident_id and not is_nil(o.collection_revision),
          select: o.id
      )

    assert :held = parity(id)
  end

  test "an attempted legacy delivery ends the named failure" do
    [_, id, _, _] = stage()

    # Simulate the outstanding pre-cutover message on the same endpoint.
    named = Repo.get!(Occurrence, id)
    legacy_id = Ecto.UUID.generate()

    legacy =
      Repo.insert!(%Occurrence{
        id: legacy_id,
        incident_id: named.incident_id,
        destination: named.destination,
        kind: named.kind,
        attention_revision: named.attention_revision,
        payload: Map.put(named.payload, "occurrence_id", legacy_id),
        inserted_at: named.inserted_at
      })

    Repo.insert!(%Attempt{
      occurrence_id: legacy.id,
      status: "started",
      started_at: named.inserted_at
    })

    assert :ended = parity(id)
  end

  def init(owner), do: owner

  def call(conn, owner) do
    {:ok, bytes, conn} = Plug.Conn.read_body(conn)
    [id] = Plug.Conn.get_req_header(conn, "x-mondek-occurrence")

    conn =
      case owner do
        {:delay, _, seconds} -> Plug.Conn.put_resp_header(conn, "retry-after", seconds)
        _ -> conn
      end

    if match?({:stall, _, _}, owner) do
      {:stall, pid, delay} = owner
      send(pid, {:waiting, id})
      Process.sleep(delay)
    end

    {owner, status} =
      case owner do
        {:stall, pid, _} ->
          {pid, 204}

        {:delay, pid, _} ->
          {pid, 503}

        {pid, counter} ->
          {pid,
           Agent.get_and_update(counter, fn n -> {if(n == 0, do: 503, else: 204), n + 1} end)}

        pid ->
          {pid, 204}
      end

    send(owner, {:received, id, bytes})
    Plug.Conn.send_resp(conn, status, "")
  end

  @tag reboot: true, loopback: true
  test "repair and receiver reorder preserve the parked children and fence the old closer" do
    {job, _} = sealed()
    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "executing"])
    NotificationFanout.select(["b", "a"])
    Mondek.NotificationQueues.reassign()
    moved = Repo.get!(Oban.Job, job.id)
    assert moved.state == "executing"
    assert moved.queue != job.queue
    assert moved.queue == Atom.to_string(Mondek.NotificationQueues.queue(job.args))

    assert [[12]] =
             Repo.query!(
               "SELECT count(*) FROM notification_window_members m JOIN oban_jobs j ON j.id=m.job_id WHERE j.queue=$1 AND j.state='scheduled'",
               [moved.queue]
             ).rows

    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "discarded"])
    NotificationCollection.tick()
    replacement = closer()
    assert replacement.id != job.id
    assert replacement.queue == moved.queue
    assert {:ok, :stale} = Mondek.NotificationBurst.admit(job)
    assert :ok = perform_setup(replacement)
    assert_receive {:received, _, _}
  end

  @tag :reboot
  test "a held message does not inherit the later seal of its peers" do
    {key, deadline, _} = reboot()
    assert {:ok, 12} = collect(key)
    incident = hd(Repo.all(Incident))

    {:ok, _} =
      reviewed_acknowledgement_fixture(incident.id, 3600, "hold", NotificationScheduler.now())

    assert {:ok, _} = collect(key)

    [[id]] =
      Repo.query!(
        "SELECT occurrence_id::text FROM notification_window_members WHERE state='held'"
      ).rows

    assert {:ok, _} = collect(key, fn -> deadline end)

    assert [[1]] =
             Repo.query!("SELECT count(*) FROM notification_windows WHERE state='sealed'").rows

    assert_history(id, ["First joined", "Delivery held"], ["Window sealed", "Summary admitted"])
  end

  @tag :reboot
  test "one newly held child invalidates prepared bytes without spending" do
    {job, _} = sealed()
    incident = Repo.all(Incident) |> hd()

    {:ok, _} =
      reviewed_acknowledgement_fixture(incident.id, 3600, "hold", NotificationScheduler.now())

    assert {:ok, :changed} = admit_setup(job)
    refute Repo.exists?(Attempt)
    NotificationCollection.tick()
    assert {:ok, {:send, encoded}} = admit_setup(closer())
    assert %{"count" => 11} = Jason.decode!(encoded.payload["webhook_delivery"]["body"])

    assert [["held"]] =
             Repo.query!("SELECT state FROM notification_window_members WHERE incident_id=$1", [
               Ecto.UUID.dump!(incident.id)
             ]).rows
  end

  if System.get_env("MONDEK_BURST_PROFILE") == "1" do
    defmodule SlowJob do
      use Oban.Worker, queue: :notifications
      @impl true
      def perform(_job) do
        Process.sleep(10000)
        :ok
      end
    end

    @tag reboot: true, loopback: true, transient: true, queue_profile: true, timeout: 90000
    test "a one-slot receiver can queue a sealed window behind four ten-second jobs" do
      for _ <- 1..4, do: Oban.insert!(SlowJob.new(%{}, priority: 0))
      {job, _} = sealed()
      start = System.monotonic_time(:millisecond)

      start_supervised!(
        {Oban,
         name: Mondek.BurstQueueProfile, repo: Repo, queues: [notifications: 1], plugins: []}
      )

      assert_receive {:received, id, body}, 55000
      assert id == job.args["burst_id"]
      assert System.monotonic_time(:millisecond) - start >= 40000
      assert %{"count" => 12} = Jason.decode!(body)
      assert_receive {:received, ^id, ^body}, 3000
      refute_receive {:received, _, _}, 500
      assert [[12]] = Repo.query!("SELECT count(*) FROM attempts WHERE status='accepted'").rows
    end

    alias Mondek.BurstProfile

    for run <- 1..String.to_integer(System.get_env("MONDEK_BURST_RUNS", "1")),
        size <-
          String.split(System.get_env("MONDEK_BURST_SIZES", "100"), ",")
          |> Enum.map(&String.to_integer/1),
        position <- [0, -1, :none] do
      @tag reboot: true, loopback: true, services: size, burst_profile: true, timeout: 120_000
      test "profile #{size} members with busy owner #{position} run #{run}" do
        size = unquote(size)
        assert size in [25, 50, 100]
        {key, deadline, ids} = reboot(size)
        assert {:ok, ^size} = NotificationCollection.collect(key)
        if size < 100, do: NotificationCollection.collect(key, fn -> deadline end)

        {owner, free} =
          case unquote(position) do
            :none -> {nil, ids}
            pos -> List.pop_at(ids, pos)
          end

        Mondek.BurstProfile.watch_reports()
        parent = self()
        job = closer()

        Repo.transaction(
          fn ->
            if owner,
              do: Repo.one!(from a in Assignment, where: a.id == ^owner, lock: "FOR UPDATE")

            layout =
              if System.get_env("MONDEK_BURST_RUNNERS") == "single",
                do: :single,
                else: :independent

            pending =
              for n <- 0..98 do
                service_report(
                  Enum.at(free, rem(n, length(free))),
                  2 + div(n, length(free)),
                  size
                )
              end

            observers = BurstProfile.observe()
            start = System.monotonic_time(:millisecond)
            origin = DateTime.utc_now()

            reports =
              Task.async(fn ->
                pending
                |> Enum.with_index(fn row, n ->
                  {start + n * 25,
                   timestamp_report(row, DateTime.add(origin, n * 25, :millisecond))}
                end)
                |> BurstProfile.drive(layout, fn rows ->
                  assert {:ok, %{"dispositions" => results}} =
                           capture_reports(rows, DateTime.utc_now())

                  assert length(results) == length(rows)
                  assert Enum.all?(results, &(&1["disposition"] == "current"))
                end)
              end)

            {elapsed, samples} =
              if System.get_env("MONDEK_BURST_BASELINE") == "1" do
                refute Repo.exists?(Attempt)
                {0, []}
              else
                samples =
                  Task.async(fn ->
                    BurstProfile.start(parent, start)

                    for _ <- 1..20, reduce: job do
                      :done ->
                        :done

                      current ->
                        case Mondek.NotificationBurstWorker.perform(current) do
                          :ok ->
                            if Repo.query!("SELECT FROM notification_bursts").num_rows > 0,
                              do: :done,
                              else: closer()

                          {:snooze, _} ->
                            closer()
                        end
                    end

                    Mondek.BurstProfile.finish()
                  end)
                  |> Task.await(5000)

                assert_receive {:received, _, body}, 100
                elapsed = System.monotonic_time(:millisecond) - start
                assert Jason.decode!(body)["count"] == length(free)
                {elapsed, samples}
              end

            trace = Task.await(reports, 5000)
            observations = BurstProfile.stop(observers, start)
            trace = Enum.map(trace, &Map.update!(&1, :due, fn t -> t - start end))
            assert Enum.sum_by(trace, & &1.count) == 99

            IO.puts(
              "Burst reports " <>
                Jason.encode!(%{
                  size: size,
                  layout: layout,
                  run: unquote(run),
                  dispatch: elapsed != 0,
                  owner: unquote(position),
                  members: length(free),
                  delivery_ms: elapsed,
                  timings: samples,
                  reports: trace,
                  observations: observations
                })
            )

            IO.puts(
              "#{layout} #{size}, owner #{unquote(position)}, run #{unquote(run)}, p95 #{BurstProfile.p95(Enum.map(trace, & &1.latency_ms))} ms, delivery #{elapsed} ms"
            )

            assert elapsed <= 5000
          end,
          timeout: 15000
        )
      end
    end
  end

  # Follow only explicit contention and snooze results in fixture setup.
  # Budget assertions and performance profiles exercise the original call directly.
  defp collect(key, clock \\ &NotificationScheduler.now/0) do
    retry_setup(fn -> NotificationCollection.collect(key, clock) end)
  end

  defp admit_setup(job, backoff \\ 0, limit \\ 262_144, stop \\ :infinity, n \\ 10) do
    case Mondek.NotificationBurst.admit(job, backoff, limit, stop) do
      {:ok, :contended} when n > 0 ->
        Process.sleep(50)
        admit_setup(job, backoff, limit, stop, n - 1)

      result ->
        result
    end
  end

  defp perform_setup(job, n \\ 10) do
    case Mondek.NotificationBurstWorker.perform(job) do
      {:snooze, 1} when n > 0 ->
        Process.sleep(50)
        perform_setup(Repo.get!(Oban.Job, job.id), n - 1)

      result ->
        result
    end
  end

  # Failure tests expect a snooze after admission. Distinguish it from a
  # pre-admission snooze without hiding a failed receipt or a second call.
  defp start_worker(job, n \\ 5) do
    case Mondek.NotificationBurstWorker.perform(job) do
      {:snooze, 1} = result when n > 0 ->
        if Repo.query!("SELECT FROM notification_bursts WHERE id=$1", [
             Ecto.UUID.dump!(job.args["burst_id"])
           ]).num_rows == 0 do
          Process.sleep(50)
          start_worker(job, n - 1)
        else
          result
        end

      result ->
        result
    end
  end

  defp retry_setup(fun, n \\ 10) do
    case fun.() do
      {:error, reason} when reason in [:budget, :notification_lock_timeout] and n > 0 ->
        Process.sleep(50)
        retry_setup(fun, n - 1)

      result ->
        result
    end
  end

  @tag reboot: true, loopback: true
  test "retention protects frozen receipts and cascades settled attempt links" do
    {job, _} = sealed()
    assert {:ok, {:send, _}} = admit_setup(job)
    key = Ecto.UUID.dump!(job.args["burst_id"])
    Repo.query!("UPDATE incidents SET status='closed',closed_at=statement_timestamp()")
    Repo.query!("UPDATE occurrences SET status='superseded'")
    Repo.query!("UPDATE oban_jobs SET state='completed',completed_at=statement_timestamp()")
    future = DateTime.add(NotificationScheduler.now(), 365, :day)
    assert {:ok, _} = Mondek.RetentionSweeper.sweep(future, 50)
    assert Repo.aggregate(Incident, :count) == 12
    assert Repo.aggregate(Attempt, :count) == 12
    Mondek.NotificationBurstWorker.record(key, job.id, "accepted")
    assert {:ok, :done} = retry_setup(fn -> Mondek.NotificationBurst.settle(key) end)
    assert [[true]] = Repo.query!("SELECT repair_done FROM notification_windows").rows
    assert {:ok, _} = Mondek.RetentionSweeper.sweep(future, 5)
    assert [[7]] = Repo.query!("SELECT count(*) FROM notification_burst_links").rows
    assert [[1]] = Repo.query!("SELECT count(*) FROM notification_bursts").rows
    assert {:ok, _} = Mondek.RetentionSweeper.sweep(future, 50)
    refute Repo.exists?(Incident)
    assert [] == Repo.query!("SELECT FROM notification_burst_links").rows
    assert [] == Repo.query!("SELECT FROM notification_bursts").rows
    assert [] == Repo.query!("SELECT FROM notification_windows").rows

    assert {:ok, %{deleted: %{notification_windows: 0}}} =
             Mondek.RetentionSweeper.sweep(future, 50)
  end

  @tag reboot: true, loopback: true
  test "separate brief acquisition misses cannot charge receiver queue delay" do
    {job, [a, b | _]} = sealed()
    # The previous generation exhausted nearly all its allowance.
    Repo.query!(
      "UPDATE notification_windows SET contention_generation=generation-1, contention_us=4999999"
    )

    for owner <- [a, b] do
      Repo.transaction(fn ->
        Repo.one!(from a in Assignment, where: a.id == ^owner, lock: "FOR UPDATE")

        assert {:ok, :contended} =
                 Task.async(fn -> Mondek.NotificationBurst.admit(job) end) |> Task.await()
      end)

      if owner == a, do: Process.sleep(5100)
    end

    assert :ok = perform_setup(job)
    assert_receive {:received, _, bytes}
    assert %{"count" => 12} = Jason.decode!(bytes)
  end

  test "literal statements reuse the connection plan and bind fresh parameters" do
    require Mondek.Repo

    Repo.checkout(fn ->
      for n <- [1, 2] do
        assert [[^n]] = Repo.cached_query!("SELECT $1::integer AS admission_probe", [n]).rows
      end

      assert [[3]] = Repo.cached_query!("SELECT $1::integer + 1 AS admission_probe", [2]).rows

      assert [[2, uses]] =
               Repo.query!("""
               SELECT count(*),sum(custom_plans+generic_plans)::bigint FROM pg_prepared_statements
               WHERE statement LIKE 'SELECT $1::integer% AS admission_probe'
               """).rows

      assert uses >= 3
    end)
  end

  @tag :reboot
  test "the freeze lock budget uses bounded statements and reuses named plans" do
    {job, _} = sealed()
    handler = make_ref()

    :ok =
      :telemetry.attach_many(
        handler,
        [[:mondek, :burst, :locking], [:mondek, :repo, :query]],
        &__MODULE__.observe_sql/4,
        self()
      )

    try do
      Repo.checkout(fn ->
        assert {:ok, {:send, _}} = admit_setup(job)
        assert {:complete, queries} = Process.get(:freeze_sql)
        assert length(queries) == 22

        plans =
          Repo.query!("SELECT statement,custom_plans+generic_plans FROM pg_prepared_statements").rows
          |> Map.new(fn [sql, uses] -> {sql, uses} end)

        # The shared/exclusive guard suffix is deliberately dynamic.
        assert Enum.count(queries, &(not Map.has_key?(plans, &1))) <= 1

        assert Enum.any?(plans, fn {sql, uses} ->
                 String.starts_with?(sql, "SELECT set_config('statement_timeout'") and uses >= 10
               end)
      end)
    after
      :telemetry.detach(handler)
    end
  end

  def observe_sql([:mondek, :burst, :locking], _, %{phase: :freeze}, pid) when pid == self(),
    do: Process.put(:freeze_sql, [])

  def observe_sql([:mondek, :repo, :query], _, %{query: query}, pid) when pid == self() do
    if is_list(Process.get(:freeze_sql)) do
      if String.starts_with?(query, "SELECT clock_timestamp(), set_config") do
        Process.put(:freeze_sql, {:complete, Process.get(:freeze_sql)})
      else
        Process.put(:freeze_sql, [query | Process.get(:freeze_sql)])
      end
    end
  end

  def observe_sql(_, _, _, _), do: :ok

  @tag :reboot
  test "budget failure and successful re-admission count separately for the same window" do
    {job, _} = sealed()
    key = Ecto.UUID.dump!(job.args["burst_id"])

    handler = make_ref()

    :ok =
      :telemetry.attach_many(
        handler,
        [[:mondek, :burst, :locking], [:mondek, :burst, :admission]],
        &__MODULE__.observe_admission/4,
        self()
      )

    try do
      prior = Map.get(Mondek.NotificationTransactions.status().admission, :budget, 0)
      assert {:ok, :contended} = Mondek.NotificationBurst.admit(job)
      assert Mondek.NotificationTransactions.status().admission.budget == prior + 1
      assert_received {:admission, :budget, ^key}

      for hits <- [2, 3, 3] do
        Process.delete(:delayed_first_lock)
        assert {:ok, :contended} = Mondek.NotificationBurst.admit(job)
        assert_received {:admission, :budget, ^key}

        assert [[^hits]] =
                 Repo.query!(
                   "SELECT cardinality(admission_timeouts) FROM notification_windows WHERE id=$1",
                   [key]
                 ).rows
      end

      refute Repo.exists?(Attempt)
      assert {:ok, {:send, _}} = admit_setup(job)
      assert_received {:admission, :frozen, ^key}
      refute_received {:admission, :frozen, _}
    after
      :telemetry.detach(handler)
    end
  end

  def observe_admission([:mondek, :burst, :locking], _, %{phase: :freeze}, pid)
      when pid == self() do
    unless Process.put(:delayed_first_lock, true), do: Process.sleep(55)
  end

  def observe_admission([:mondek, :burst, :admission], %{count: 1}, meta, pid)
      when pid == self() do
    send(pid, {:admission, meta.outcome, meta.window})
  end

  def observe_admission(_, _, _, _), do: :ok

  @tag :reboot
  test "five seconds of cumulative acquisition retries degrades a sealed generation" do
    {job, [owner | _]} = sealed()

    Repo.query!(
      "UPDATE notification_windows SET contention_generation=generation,contention_us=4999999"
    )

    Repo.transaction(fn ->
      Repo.one!(from a in Assignment, where: a.id == ^owner, lock: "FOR UPDATE")

      assert {:ok, :changed} =
               Task.async(fn -> Mondek.NotificationBurst.admit(job) end) |> Task.await()
    end)

    assert [[12]] =
             Repo.query!(
               "SELECT count(*) FROM notification_window_members WHERE release_pending AND release_reason='contention' AND window_id IS NULL AND detached_sealed_at IS NOT NULL AND detached_seal_reason='deadline'"
             ).rows

    [[id, incident, key]] =
      Repo.query!(
        "SELECT occurrence_id::text,incident_id::text,partition_key FROM notification_window_members LIMIT 1"
      ).rows

    {:ok, _} =
      reviewed_acknowledgement_fixture(incident, 3600, "hold", NotificationScheduler.now())

    assert {:ok, _} = collect(key)

    assert_history(id, ["Window sealed", "Released after contention · Delivery held"], [
      "Summary admitted"
    ])

    refute Repo.exists?(Attempt)
  end

  @tag reboot: true, loopback: true, transient: true
  test "a headerless 503 retries exactly once with the same bytes and message identity" do
    {job, _} = sealed()
    assert :ok = perform_setup(job)
    assert_receive {:received, id, body}
    assert_receive {:received, ^id, ^body}
    refute_receive {:received, _, _}
    assert [[12]] = Repo.query!("SELECT count(*) FROM correlation_credits WHERE spent=2").rows
    assert Repo.aggregate(Attempt, :count) == 24
    assert [] == Repo.query!("SELECT FROM notification_claims").rows
  end

  @tag reboot: true, loopback: true, terminal: true
  test "measured recoveries are collected separately after the opening" do
    {job, ids} = sealed()
    assert :ok = perform_setup(job)
    assert_receive {:received, _, _}
    for id <- ids, do: recover_service(id)
    run_staging()

    [[key, deadline, 12]] =
      Repo.query!(
        "SELECT partition_key,min(deadline),count(*) FROM notification_window_members WHERE definition->>'purpose'='closure' GROUP BY partition_key"
      ).rows

    assert {:ok, 12} = collect(key)
    assert {:ok, _} = collect(key, fn -> DateTime.from_naive!(deadline, "Etc/UTC") end)

    [[id]] =
      Repo.query!(
        "SELECT closer_job FROM notification_windows WHERE definition->>'purpose'='closure'"
      ).rows

    assert :ok = perform_setup(Repo.get!(Oban.Job, id))
    assert_receive {:received, _, body}
    assert %{"direction" => "measured_recovery", "count" => 12} = Jason.decode!(body)

    [[notice]] =
      Repo.query!(
        "SELECT occurrence_id::text FROM notification_window_members WHERE definition->>'purpose'='closure' LIMIT 1"
      ).rows

    assert %{"collection" => %{closed: %DateTime{}, closure: reason}} =
             Mondek.Inspection.preview_notification(notice, NotificationScheduler.now())

    assert is_binary(reason)

    assert_history(notice, ["Incident closed", MondekWeb.EvidencePresentation.humanize(reason)], [
      "Duplicate risk"
    ])
  end

  defp recover_service(id) do
    report = put_in(service_report(id, 2, 12), ["results", Access.at(0), "health"], "OK")
    assert disposition(capture_report(report, NotificationScheduler.now())) == "current"
  end

  @tag reboot: true, loopback: true, terminal: true
  test "an ambiguous opening fences even a direct closure until settlement" do
    {job, [owner | _]} = sealed()
    assert {:ok, {:send, encoded}} = admit_setup(job)
    recover_service(owner)
    run_staging()
    closure = Repo.one!(from o in Occurrence, where: o.kind == "resolved")
    assert {:ok, :busy} = NotificationQualification.admit(closure.id)
    Mondek.NotificationBurstWorker.record(Ecto.UUID.dump!(encoded.id), job.id, "accepted")
    assert :ok = perform_setup(job)
    assert {:ok, {%Occurrence{}, %Attempt{}, _}} = NotificationQualification.admit(closure.id)
  end

  @tag reboot: true, loopback: true, terminal: true
  test "late acceptance cancels unstarted fallback and preserves an admitted direct attempt" do
    {job, _} = sealed()
    assert {:ok, {:send, encoded}} = admit_setup(job)

    Repo.query!(
      "UPDATE notification_bursts SET admitted_at=statement_timestamp()-interval '61 seconds'"
    )

    assert :ok = perform_setup(job)
    [first, second | _] = Repo.all(from o in Occurrence, where: o.status == "retrying")

    assert {:ok, {%Occurrence{}, %Attempt{} = direct, _}} =
             NotificationQualification.admit(first.id)

    for _ <- 1..2,
        do: Mondek.NotificationBurstWorker.record(Ecto.UUID.dump!(encoded.id), job.id, "accepted")

    assert :ok = perform_setup(job)

    assert [[true, "accepted", 13]] =
             Repo.query!(
               "SELECT possible_duplicate,receipt,(SELECT count(*) FROM attempts) FROM notification_bursts"
             ).rows

    assert %{"collection" => %{duplicate: true, reason: "burst_fallback", receipt: "accepted"}} =
             Mondek.Inspection.preview_notification(first.id, NotificationScheduler.now())

    assert_history(
      first.id,
      ["Duplicate risk", "Acceptance arrived after fallback", "Returned to individual delivery"],
      ["Individual retry backoff until"]
    )

    # A window sealed before history recording can settle after migration.
    Repo.query!("UPDATE notification_windows SET sealed_at=NULL,seal_reason=NULL")
    assert_history(second.id, ["Summary admitted", "Duplicate risk"], ["Window sealed"])

    assert {:ok, :delivered} = NotificationQualification.admit(second.id)
    assert [[1]] = Repo.query!("SELECT count(*) FROM notification_claims").rows
    assert {:ok, :ok} = NotificationQualification.finish(direct.id, :failed)
    assert Repo.reload!(first).status == "delivered"
    assert [[12]] = Repo.query!("SELECT count(*) FROM attempts WHERE status='accepted'").rows
  end

  test "burst fast retries require an allowlisted status without receiver delay" do
    for status <- [502, 503, 504],
        do: assert(:transient == Mondek.WebhookNotification.burst_result(status, []))

    for status <- [400, 401, 413, 429, 500],
        do: assert({:failed, 30} == Mondek.WebhookNotification.burst_result(status, []))

    for status <- [429, 502, 503, 504],
        {header, wait} <- [{"bad", 30}, {"1", 30}, {"30", 30}, {"120", 120}, {"999", 900}] do
      assert {:failed, ^wait} =
               Mondek.WebhookNotification.burst_result(status, [{"Retry-After", header}])
    end
  end

  @tag reboot: true, loopback: true, retry_after: "999", fallback: true
  test "a delayed 503 survives restart and schedules each child after the abandonment fence" do
    {job, _} = sealed()
    assert {:snooze, 1} = start_worker(job)
    assert_receive {:received, _, _}

    Repo.query!(
      "UPDATE notification_bursts SET admitted_at=statement_timestamp()-interval '61 seconds'"
    )

    assert :ok = perform_setup(Repo.get!(Oban.Job, job.id))

    assert [[12]] =
             Repo.query!(
               "SELECT count(*) FROM notification_window_members m JOIN oban_jobs j ON j.id=m.job_id JOIN notification_bursts b ON b.id=m.window_id WHERE j.state='scheduled' AND j.scheduled_at=b.fallback_at AND extract(epoch FROM j.scheduled_at-$1::timestamp) BETWEEN 895 AND 901",
               [DateTime.utc_now() |> DateTime.to_naive()]
             ).rows

    id = Repo.one!(from o in Occurrence, where: o.status == "retrying", limit: 1, select: o.id)
    assert {:ok, {:wait, seconds}} = NotificationQualification.admit(id)
    assert_history(id, ["Individual retry backoff until"], ["Duplicate risk"])
    assert seconds in 895..901
    refute_receive {:received, _, _}
    assert Repo.aggregate(Attempt, :count) == 12
  end

  @tag reboot: true, loopback: true, transient: true, fallback: true
  test "the weakest member reserves its last credit for direct delivery" do
    {job, _} = sealed()

    Repo.query!(
      ~s|UPDATE correlation_credits SET "limit"=2 WHERE occurrence_id IN (SELECT occurrence_id FROM notification_window_members LIMIT 1)|
    )

    assert {:snooze, 1} = start_worker(job)
    assert_receive {:received, _, _}
    refute_receive {:received, _, _}
    assert Repo.aggregate(Attempt, :count) == 12
    assert [[12]] = Repo.query!("SELECT count(*) FROM correlation_credits WHERE spent=1").rows
  end

  @tag reboot: true, loopback: true, terminal: true
  test "terminal policy requires agreement in either order and preserves withdrawal" do
    {job, _} = sealed()
    assert :ok = perform_setup(job)

    [a, b | _] =
      Repo.all(from o in Occurrence, where: o.status == "delivered" and not is_nil(o.projection))

    p = Map.merge(a.projection, %{"purpose" => "closure", "incident" => a.incident_id})
    inherit = fn versions -> Mondek.NotificationBurstOrigins.inherit(p, versions) end
    assert inherit.([a, b])["batch"]
    assert inherit.([a, b])["boundary"] == "closure"

    for reason <- ~w(configuration_changed source_removed publisher_replaced) do
      Repo.update_all(from(i in Incident, where: i.id == ^a.incident_id),
        set: [closure_reason: reason]
      )

      assert inherit.([a, b])["boundary"] == "withdrawal"
    end

    for other <- [
          put_in(b.projection["protected"], true),
          put_in(b.projection["batch"]["host"], "different"),
          put_in(b.projection["revision"], 100),
          %{b | obligation_id: Ecto.UUID.generate()}
        ],
        versions <- [[a, other], [other, a]] do
      refute inherit.(versions)["batch"]
      assert inherit.(versions)["burst_origins"]
    end
  end

  @tag reboot: true, loopback: true, fallback: true
  test "a stopped worker and an expired retry deadline spend no additional credit" do
    {job, _} = sealed()
    stop = System.monotonic_time(:millisecond)
    assert {:error, :timeout} = admit_setup(job, 0, 262_144, stop)
    refute Repo.exists?(Attempt)
    assert {:ok, {:send, encoded}} = admit_setup(job)

    Repo.query!(
      "UPDATE notification_bursts SET receipt='failed',retry_at=statement_timestamp(),admitted_at=statement_timestamp()-interval '30 seconds'"
    )

    refute {:ok, :send} ==
             Mondek.NotificationBurst.retry(
               Ecto.UUID.dump!(encoded.id),
               job,
               encoded,
               stop + 50000
             )

    assert Repo.aggregate(Attempt, :count) == 12
  end

  for change <- [:deny, :end_one] do
    @tag reboot: true, loopback: true, fallback: true
    test "immutable retry cannot shrink or spend after #{change}" do
      {job, [owner | _]} = sealed()
      assert {:ok, {:send, encoded}} = admit_setup(job)

      Repo.query!(
        "UPDATE notification_bursts SET receipt='failed',retry_at=statement_timestamp()"
      )

      case unquote(change) do
        :deny ->
          assert {:ok, "pending"} =
                   Mondek.NotificationRestrictions.deny(
                     Ecto.UUID.generate(),
                     "ops",
                     "*",
                     "operator"
                   )

        :end_one ->
          recover_service(owner)
      end

      assert {:error, :changed} =
               retry_setup(fn ->
                 Mondek.NotificationBurst.retry(
                   Ecto.UUID.dump!(encoded.id),
                   job,
                   encoded,
                   System.monotonic_time(:millisecond) + 50000
                 )
               end)

      assert Repo.aggregate(Attempt, :count) == 12
      refute_receive {:received, _, _}
    end
  end

  @tag reboot: true, loopback: true, review5: true
  test "UTC rescue distinguishes the original execution from its replacement" do
    {job, _} = sealed()
    assert [["UTC"]] == Repo.query!("SHOW timezone").rows
    assert {:ok, {:send, _}} = admit_setup(job)

    Repo.query!(
      "UPDATE notification_bursts SET admitted_at=statement_timestamp()-interval '61 seconds'"
    )

    Repo.query!("UPDATE oban_jobs SET state='executing',attempted_at=$2 WHERE id=$1", [
      job.id,
      DateTime.utc_now() |> DateTime.add(-65) |> DateTime.to_naive()
    ])

    assert {:snooze, 1} = start_worker(job)

    Repo.query!("UPDATE oban_jobs SET attempted_at=$2 WHERE id=$1", [
      job.id,
      DateTime.utc_now() |> DateTime.to_naive()
    ])

    assert :ok = perform_setup(job)

    assert [[12]] =
             Repo.query!(
               "SELECT count(*) FROM notification_window_members m JOIN oban_jobs j ON j.id=m.job_id WHERE j.state='available' AND abs(extract(epoch FROM j.scheduled_at-$1::timestamp))<5",
               [DateTime.utc_now() |> DateTime.to_naive()]
             ).rows
  end

  @tag reboot: true, loopback: true, review5: true
  test "a late acceptance survives a busy last owner and repair without another call" do
    {job, owners} = sealed()
    assert {:ok, {:send, encoded}} = admit_setup(job)

    Repo.query!(
      "UPDATE notification_bursts SET admitted_at=statement_timestamp()-interval '61 seconds'"
    )

    assert :ok = perform_setup(job)
    key = Ecto.UUID.dump!(encoded.id)
    last = Enum.max(owners)
    first = Enum.min(owners)

    Repo.transaction(fn ->
      Repo.one!(from a in Assignment, where: a.id == ^last, lock: "FOR UPDATE")

      assert {:snooze, 1} =
               Task.async(fn ->
                 Mondek.NotificationBurstWorker.record(key, job.id, "accepted")
               end)
               |> Task.await(1000)

      assert [[false, "accepted"]] =
               Repo.query!(
                 "SELECT repair_done,receipt FROM notification_windows JOIN notification_bursts USING(id)"
               ).rows

      assert %Assignment{} =
               Repo.one!(from a in Assignment, where: a.id == ^first, lock: "FOR UPDATE NOWAIT")

      id =
        Repo.one!(
          from o in Occurrence,
            join: i in Incident,
            on: o.incident_id == i.id,
            where: i.assignment_id == ^first and o.status == "retrying",
            select: o.id
        )

      assert {:ok, :busy} = NotificationQualification.admit(id)
    end)

    Repo.query!("UPDATE oban_jobs SET state='completed' WHERE id=$1", [job.id])
    Mondek.NotificationBurstWorker.repair()
    repaired = closer()
    assert repaired.id != job.id
    assert :ok = perform_setup(repaired)
    assert [[12]] = Repo.query!("SELECT count(*) FROM attempts WHERE status='accepted'").rows
    refute_receive {:received, _, _}
  end

  for lock <- [:brief, :past_deadline] do
    @tag reboot: true, loopback: true, transient: true, review5: true
    test "retry acquisition handles a #{lock} owner lock" do
      {job, [owner | _]} = sealed()
      task = Task.async(fn -> start_worker(job) end)
      assert_receive {:received, id, body}, 5000

      if unquote(lock) == :past_deadline,
        do:
          Repo.query!(
            "UPDATE notification_bursts SET admitted_at=statement_timestamp()-interval '28 seconds'"
          )

      Repo.transaction(fn ->
        Repo.one!(from a in Assignment, where: a.id == ^owner, lock: "FOR UPDATE")

        Process.sleep(1450)
        refute_receive {:received, _, _}, 0
        if unquote(lock) == :past_deadline, do: assert({:snooze, 1} = Task.await(task, 3000))
      end)

      if unquote(lock) == :brief do
        assert Task.await(task) in [:ok, {:snooze, 1}]
        assert :ok = perform_setup(job)
        assert_receive {:received, ^id, ^body}
        assert [[12]] = Repo.query!("SELECT count(*) FROM correlation_credits WHERE spent=2").rows
      else
        Repo.query!(
          "UPDATE notification_bursts SET admitted_at=statement_timestamp()-interval '61 seconds'"
        )

        assert :ok = perform_setup(job)
        assert [[12]] = Repo.query!("SELECT count(*) FROM correlation_credits WHERE spent=1").rows

        assert [[12]] =
                 Repo.query!(
                   "SELECT count(*) FROM notification_window_members WHERE state='direct'"
                 ).rows
      end

      refute_receive {:received, _, _}
    end
  end

  @tag reboot: true, smtp_reject: true, review5: true
  test "SMTP refusal returns the whole burst to direct fallback without a second debit" do
    {job, _} = sealed()
    assert {:snooze, 1} = start_worker(job)
    assert_receive :rejected

    assert [["failed", nil]] =
             Repo.query!("SELECT receipt,retry_at FROM notification_bursts").rows

    Repo.query!(
      "UPDATE notification_bursts SET admitted_at=statement_timestamp()-interval '61 seconds'"
    )

    assert :ok = perform_setup(job)

    assert [[12]] =
             Repo.query!(
               "SELECT count(*) FROM notification_window_members m JOIN correlation_credits c USING(occurrence_id) WHERE m.state='direct' AND c.spent=1"
             ).rows
  end

  if System.get_env("MONDEK_BURST_FAULTS") == "1" do
    @tag reboot: true, loopback: true, stall: 32000, burst_fault: true, timeout: 65000
    test "a full transport timeout consumes the aggregate retry deadline" do
      {job, _} = sealed()
      start = System.monotonic_time(:millisecond)
      assert {:snooze, 1} = start_worker(job)
      assert System.monotonic_time(:millisecond) - start >= 29900
      assert_receive {:waiting, _}
      refute_receive {:waiting, _}

      assert [["failed", nil]] =
               Repo.query!("SELECT receipt,retry_id FROM notification_bursts").rows

      assert Repo.aggregate(Attempt, :count) == 12
    end

    @tag reboot: true, loopback: true, stall: 32000, burst_fault: true
    test "a second worker cannot close before a killed opening clears its abandonment fence" do
      {job, [owner | _]} = sealed()
      task = Task.async(fn -> start_worker(job) end)
      assert_receive {:waiting, _}, 5000
      recover_service(owner)
      run_staging()
      closure = Repo.one!(from o in Occurrence, where: o.kind == "resolved")

      child =
        Repo.one!(
          from j in Oban.Job, where: fragment("?->>'occurrence_id'=?", j.args, ^closure.id)
        )

      assert {:snooze, 1} = Mondek.RoutedNotificationWorker.perform(child)
      Task.shutdown(task, :brutal_kill)
      assert {:snooze, 1} = start_worker(job)
      assert {:snooze, 1} = Mondek.RoutedNotificationWorker.perform(child)
      refute_receive {:waiting, _}

      Repo.query!(
        "UPDATE notification_bursts SET admitted_at=statement_timestamp()-interval '61 seconds'"
      )

      assert :ok = perform_setup(job)
      assert {:ok, {%Occurrence{}, %Attempt{}, _}} = NotificationQualification.admit(closure.id)
    end
  end

  @tag reboot: true, loopback: true, manual_fallback: true
  test "reviewed retry renews only one exhausted fallback and a late acceptance prevents resending" do
    {job, _} = sealed()
    Repo.query!(~s|UPDATE correlation_credits SET "limit"=2|)
    assert {:ok, {:send, encoded}} = admit_setup(job)

    Repo.query!(
      "UPDATE notification_bursts SET admitted_at=statement_timestamp()-interval '61 seconds'"
    )

    assert :ok = perform_setup(job)
    row = Repo.one!(from o in Occurrence, where: o.status == "retrying", limit: 1)
    assert {:ok, {_, direct, _}} = NotificationQualification.admit(row.id)
    assert {:ok, :ok} = NotificationQualification.finish(direct.id, :failed)
    assert {:ok, :exhausted} = NotificationQualification.admit(row.id)
    assert {:ok, review} = Mondek.ExhaustedNotifications.review(row.id, "retry", "operator")

    assert {:ok, %{status: "pending"}} =
             Mondek.ExhaustedNotifications.resolve(
               row.id,
               "retry",
               review.review_token,
               "operator"
             )

    Mondek.NotificationBurstWorker.record(Ecto.UUID.dump!(encoded.id), job.id, "accepted")
    assert :ok = perform_setup(job)
    assert {:ok, :delivered} = NotificationQualification.admit(row.id)
    assert Repo.reload!(row).status == "delivered"

    assert [[1, 1, 11], [2, 0, 1]] =
             Repo.query!(
               "SELECT c.epoch,c.spent,count(*) FROM correlation_credits c JOIN notification_window_members USING(occurrence_id) GROUP BY c.epoch,c.spent ORDER BY c.epoch"
             ).rows

    assert Repo.aggregate(Attempt, :count) == 13
  end

  @tag reboot: true, loopback: true, manual_fallback: true
  test "flap entry following direct fallback bypasses collection and suppresses repeated criticals" do
    {job, [owner | _]} = sealed()
    assert {:ok, {:send, _}} = admit_setup(job)

    Repo.query!(
      "UPDATE notification_bursts SET admitted_at=statement_timestamp()-interval '61 seconds'"
    )

    assert :ok = perform_setup(job)

    id =
      Repo.one!(
        from o in Occurrence,
          join: i in Incident,
          on: o.incident_id == i.id,
          where: i.assignment_id == ^owner and o.status == "retrying",
          select: o.id
      )

    assert {:ok, {_, direct, _}} = NotificationQualification.admit(id)
    assert {:ok, :ok} = NotificationQualification.finish(direct.id, :accepted)

    sample = fn {health, seq} ->
      report = put_in(service_report(owner, seq, 12), ["results", Access.at(0), "health"], health)
      assert disposition(capture_report(report, NotificationScheduler.now())) == "current"
      run_staging()
    end

    Enum.each(Enum.with_index(~w(OK CRIT OK CRIT), 2), sample)

    starts =
      from o in Occurrence,
        where:
          o.destination == "webhook:a" and o.status in ["pending", "delivered"] and
            fragment("? #>> '{manifest,flap_event}'='started'", o.projection)

    flap = Repo.one!(starts)
    assert is_nil(flap.collection_revision)
    assert {:ok, {_, attempt, _}} = NotificationQualification.admit(flap.id)
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :accepted)
    Enum.each(Enum.with_index(~w(OK CRIT), 6), sample)
    assert [flap.id] == Repo.all(from o in starts, select: o.id)

    refute Repo.exists?(
             from o in Occurrence,
               where:
                 o.incident_id == ^flap.incident_id and o.destination == ^flap.destination and
                   o.status == "pending" and
                   not is_nil(o.projection)
           )
  end

  defp closer do
    [[id]] = Repo.query!("SELECT closer_job FROM notification_windows WHERE state='sealed'").rows
    Repo.get!(Oban.Job, id)
  end

  defp sealed do
    {key, deadline, ids} = reboot()
    assert {:ok, 12} = collect(key)
    assert {:ok, _} = collect(key, fn -> deadline end)
    {closer(), ids}
  end

  @tag reboot: true, loopback: true
  test "a delayed closer has one owner, one body and one debit per child" do
    {job, _} = sealed()
    assert job.queue == "notifications"
    assert job.args["burst_id"]
    results = for _ <- 1..2, do: Task.async(fn -> Mondek.NotificationBurstWorker.perform(job) end)
    replies = Task.await_many(results)
    assert Enum.all?(replies, &(&1 in [:ok, {:snooze, 1}]))
    # Competing acquisition can also block receipt settlement. Replay the
    # requested wake as Oban would, checking that it never repeats the call.
    if {:snooze, 1} in replies, do: assert(:ok = perform_setup(job))
    assert_receive {:received, id, body}, 2000
    assert id == job.args["burst_id"]
    assert %{"count" => 12, "id" => ^id, "members" => items} = Jason.decode!(body)
    assert length(items) == 12

    assert [[^body, "accepted", true]] =
             Repo.query!("SELECT body,receipt,settled_at IS NOT NULL FROM notification_bursts").rows

    assert [[12, 12]] =
             Repo.query!(
               "SELECT count(*),sum(c.spent) FROM correlation_credits c JOIN notification_window_members m USING(occurrence_id) JOIN occurrences o ON o.id=m.occurrence_id WHERE o.status='delivered'"
             ).rows

    assert :ok = perform_setup(job)
    refute_receive {:received, _, _}
  end

  @tag :reboot
  test "an accepted receipt survives lock contention and worker restart" do
    {job, [owner | _]} = sealed()

    before =
      Repo.query!(
        "SELECT o.id,o.collection_revision FROM occurrences o JOIN notification_window_members m ON m.occurrence_id=o.id ORDER BY o.id"
      ).rows

    assert {:ok, {:send, _}} = admit_setup(job)
    assert length(before) == 12

    assert Enum.map(before, fn [id, rev] -> [id, rev + 1, false] end) ==
             Repo.query!(
               "SELECT id,collection_revision,collection_dirty FROM occurrences WHERE status='delivering' ORDER BY id"
             ).rows

    assert [[12]] =
             Repo.query!("SELECT count(*) FROM notification_claims WHERE kind='burst'").rows

    [[id]] = Repo.query!("SELECT id FROM notification_bursts").rows
    Mondek.NotificationBurstWorker.record(id, job.id, "accepted")

    Repo.transaction(fn ->
      Repo.one!(from a in Assignment, where: a.id == ^owner, lock: "FOR UPDATE")

      assert {:error, :busy} =
               Task.async(fn -> Mondek.NotificationBurst.settle(id) end) |> Task.await()
    end)

    assert :ok = perform_setup(job)
    assert [] = Repo.query!("SELECT * FROM notification_claims").rows
    assert Repo.aggregate(Attempt, :count) == 12
  end

  @tag :reboot
  test "three confirmed misses fence the busy owner and freeze the rest" do
    {job, [owner | _]} = sealed()

    Repo.transaction(fn ->
      Repo.one!(from a in Assignment, where: a.id == ^owner, lock: "FOR UPDATE")

      for {expected, count} <- Enum.with_index([:contended, :contended, :changed], 1) do
        assert {:ok, ^expected} =
                 retry_setup(fn ->
                   result =
                     Task.async(fn -> Mondek.NotificationBurst.admit(job) end) |> Task.await()

                   [[confirmed]] =
                     Repo.query!("SELECT max(busy_count) FROM notification_window_members").rows

                   # A global acquisition timeout identifies no particular owner.
                   if result == {:ok, :contended} and confirmed == count - 1,
                     do: {:error, :budget},
                     else: result
                 end)

        assert [[^count]] =
                 Repo.query!("SELECT max(busy_count) FROM notification_window_members").rows
      end

      assert {:ok, :stale} = Mondek.NotificationBurst.admit(job)
      next = closer()

      assert {:ok, {:send, _}} =
               Task.async(fn -> admit_setup(next) end) |> Task.await()

      assert [[11]] =
               Repo.query!("SELECT count(*) FROM notification_claims WHERE kind='burst'").rows

      assert [[0]] =
               Repo.query!(
                 "SELECT spent FROM correlation_credits JOIN notification_window_members USING(occurrence_id) WHERE release_pending"
               ).rows
    end)

    [[key]] = Repo.query!("SELECT partition_key FROM notification_windows").rows
    assert {:ok, 1} = collect(key)

    assert [[1]] =
             Repo.query!("SELECT count(*) FROM notification_window_members WHERE state='direct'").rows
  end

  @tag :reboot
  test "a blocked case page cannot starve due, dirty or closing work or rerun on each wake" do
    reboot()
    enable_case(Repo.all(Incident) |> Enum.take(3) |> Enum.map(& &1.id))
    Repo.query!("UPDATE notification_window_members SET partition_key='due'")

    Repo.query!(
      "UPDATE notification_window_members SET partition_key='dirty',due_at=now()+interval '1 hour' WHERE occurrence_id=(SELECT occurrence_id FROM notification_window_members LIMIT 1)"
    )

    Repo.query!(
      "UPDATE occurrences SET collection_dirty=true WHERE id IN (SELECT occurrence_id FROM notification_window_members WHERE partition_key='dirty')"
    )

    Repo.query!(
      "INSERT INTO notification_windows(id,partition_key,definition,closes_at,state) VALUES(gen_random_uuid(),'closing','{}',now(),'open')"
    )

    :ok =
      :telemetry.attach(__MODULE__, [:mondek, :repo, :query], &__MODULE__.probe_query/4, self())

    try do
      Repo.transaction(fn ->
        Repo.query!("LOCK TABLE correlation_memberships IN ACCESS EXCLUSIVE MODE")
        pid = start_supervised!(NotificationScheduler)
        assert_receive :page_timeout, 3000
        assert_receive {:group_timeout, worker}, 3000
        ref = Process.monitor(worker)
        assert_receive {:DOWN, ^ref, :process, ^worker, _}, 3000
        for _ <- 1..8, do: send(pid, {:notification, :mondek_due, %{}})
        assert %{probe: %{delay: 2000}, running: nil} = :sys.get_state(pid)
        refute_received :page_timeout

        assert [["closing"], ["dirty"], ["due"]] =
                 Task.async(fn ->
                   Repo.query!(
                     "SELECT args->>'partition' FROM oban_jobs WHERE worker='Mondek.NotificationCollection' AND args ? 'partition' ORDER BY 1"
                   ).rows
                 end)
                 |> Task.await()

        stop_supervised!(NotificationScheduler)
      end)
    after
      :telemetry.detach(__MODULE__)
    end
  end

  def probe_query(
        _,
        _,
        %{query: sql, result: {:error, %Postgrex.Error{postgres: %{code: :query_canceled}}}},
        owner
      ) do
    if sql == Mondek.NotificationCaseProbe.page_sql(), do: send(owner, :page_timeout)
    if sql == Mondek.NotificationCaseProbe.groups_sql(), do: send(owner, {:group_timeout, self()})
  end

  def probe_query(_, _, _, _), do: :ok

  @tag :reboot
  test "an empty wrap does not reset a single case's timeout backoff" do
    reboot()
    enable_case(Repo.all(Incident) |> Enum.map(& &1.id))
    probe = Mondek.NotificationCaseProbe

    Repo.transaction(fn ->
      Repo.query!("LOCK TABLE occurrences IN ACCESS EXCLUSIVE MODE")
      next = fn cursor -> Task.async(fn -> probe.tick(cursor) end) |> Task.await() end

      Enum.reduce([2000, 4000, 8000, 8000], struct(probe), fn delay, state ->
        timed_out = next.(state)
        assert timed_out.after_case
        assert %{delay: ^delay, after_case: nil} = wrapped = next.(timed_out)
        wrapped
      end)
    end)
  end

  @tag :reboot
  test "the indexed fallback reaches later cases across repeated active page cancellations" do
    reboot()
    {left, right} = Repo.all(Incident) |> Enum.map(& &1.id) |> Enum.split(6)
    enable_case(left)
    enable_case(right)
    [[first], [second]] = Repo.query!("SELECT id FROM correlation_cases ORDER BY id").rows
    probe = Mondek.NotificationCaseProbe
    observe_page(:timeout)

    # Release the lock between page cancellation and the independent seek.
    Enum.reduce([first, second], struct(probe), fn expected, cursor ->
      {:ok, task} =
        Repo.transaction(fn ->
          Repo.query!("LOCK TABLE correlation_memberships IN ACCESS EXCLUSIVE MODE")
          task = Task.async(fn -> probe.tick(%{cursor | limit: 1}) end)
          assert_receive {:blocked, worker}, 3000
          assert task.pid == worker
          task
        end)

      send(task.pid, :resume)
      assert %{after_case: ^expected} = Task.await(task)
    end)

    assert [[2]] =
             Repo.query!(
               "SELECT count(*) FROM oban_jobs WHERE worker='Mondek.NotificationCaseProbe'"
             ).rows
  end

  test "restarting the scheduler does not overlap an outstanding probe" do
    observe_page(:success)
    start_supervised!(NotificationScheduler)
    assert_receive {:blocked, worker}, 3000

    try do
      stop_supervised!(NotificationScheduler)
      replacement = start_supervised!(NotificationScheduler)
      assert %{running: nil} = :sys.get_state(replacement)
      assert [^worker] = Task.Supervisor.children(Mondek.NotificationProbeTasks)
    after
      ref = Process.monitor(worker)
      send(worker, :resume)
      assert_receive {:DOWN, ^ref, :process, ^worker, _}, 3000
    end

    assert_receive {:blocked, replacement_worker}, 3000
    refute replacement_worker == worker
    send(replacement_worker, :resume)
  end

  @tag timeout: 20_000
  test "a crashed probe leaves the scheduler responsive and is retried" do
    observe_page(:success)
    scheduler = start_supervised!(NotificationScheduler)
    assert_receive {:blocked, worker}, 3000
    Process.exit(worker, :kill)
    send(scheduler, {:notification, :mondek_due, %{}})
    assert %{listening: true} = :sys.get_state(scheduler)
    assert_receive {:blocked, retry}, 10_000
    refute retry == worker
    send(retry, :resume)
  end

  defp observe_page(outcome) do
    id = make_ref()

    :ok =
      :telemetry.attach(id, [:mondek, :repo, :query], &__MODULE__.block_page/4, {self(), outcome})

    on_exit(fn -> :telemetry.detach(id) end)
  end

  def block_page(_, _, %{query: sql, result: result}, {owner, outcome}) do
    cancelled = match?({:error, %Postgrex.Error{postgres: %{code: :query_canceled}}}, result)

    if sql == Mondek.NotificationCaseProbe.page_sql() and cancelled == (outcome == :timeout) do
      send(owner, {:blocked, self()})

      receive do
        :resume -> :ok
      after
        5000 -> :ok
      end
    end
  end

  @tag :reboot
  test "group timeouts isolate slow cases, skip a stuck singleton and cap backoff" do
    reboot()
    {left, right} = Repo.all(Incident) |> Enum.map(& &1.id) |> Enum.split(6)
    enable_case(left)
    enable_case(right)
    [[first], [second]] = Repo.query!("SELECT id FROM correlation_cases ORDER BY id").rows
    probe = Mondek.NotificationCaseProbe

    {:ok, cursor} =
      Repo.transaction(fn ->
        Repo.query!("LOCK TABLE occurrences IN ACCESS EXCLUSIVE MODE")
        next = fn cursor -> Task.async(fn -> probe.tick(cursor) end) |> Task.await() end
        assert %{limit: 1, delay: 1000} = smaller = next.(struct(probe))
        assert %{after_case: ^first, delay: 2000} = skip = next.(smaller)
        assert %{after_case: ^second, delay: 4000} = next.(skip)
        assert %{delay: 8000} = next.(%{smaller | delay: 8000})
        skip
      end)

    assert %{delay: 1000} = probe.tick(cursor)

    assert [[^second]] =
             Repo.query!(
               "SELECT cm.case_id FROM oban_jobs j JOIN occurrences o ON o.id=(j.args->>'occurrence_id')::uuid JOIN correlation_memberships cm ON cm.incident_id=o.incident_id WHERE j.worker='Mondek.NotificationCaseProbe'"
             ).rows
  end

  @tag reboot: true, loopback: true
  test "an enabled exact case takes parked members before freeze" do
    {job, _} = sealed()

    enable_case(Repo.all(Incident) |> Enum.take(3) |> Enum.map(& &1.id))
    Mondek.NotificationCaseProbe.tick()
    probe = Repo.one!(from j in Oban.Job, where: j.worker == "Mondek.NotificationCaseProbe")
    assert :ok = Mondek.NotificationCaseProbe.perform(probe)
    assert_receive {:received, _, bytes}, 1000
    assert %{"kind" => "exact_case", "count" => 3} = Jason.decode!(bytes)
    assert {:ok, :stale} = Mondek.NotificationBurst.admit(job)
    NotificationCollection.tick()
    assert :ok = perform_setup(closer())
    assert_receive {:received, _, rest}, 1000
    assert %{"count" => 9} = Jason.decode!(rest)
    assert Repo.aggregate(Attempt, :count) == 12
  end

  @tag :reboot
  test "a stale case shortlist skips a frozen peer before checking credits" do
    {key, _, _} = reboot()

    [[a, one], [b, two], [c, three]] =
      Repo.query!(
        "SELECT occurrence_id::text,incident_id::text FROM notification_window_members ORDER BY occurrence_id LIMIT 3"
      ).rows

    Repo.query!(
      "UPDATE notification_window_members SET due_at=statement_timestamp()+interval '60 seconds' WHERE occurrence_id=ANY($1)",
      [Enum.map([a, b], &Ecto.UUID.dump!/1)]
    )

    assert {:ok, 10} = collect(key)

    [[deadline]] =
      Repo.query!("SELECT closes_at FROM notification_windows WHERE state='open'").rows

    assert {:ok, _} = collect(key, fn -> deadline end)
    enable_case([one, two, three])
    assert {:ok, {:send, _}} = admit_setup(closer())
    assert {:ok, :busy} = NotificationQualification.admit(c)
    attempt = Repo.get_by!(Attempt, occurrence_id: c)

    assert {:error, :burst_receipt_required} =
             NotificationQualification.finish(attempt.id, :accepted)

    assert {:ok, %{id: group}} = NotificationQualification.admit_routed_group([a, b, c])
    assert {:ok, :ok} = NotificationQualification.finish_group(group, :accepted)
    assert Repo.aggregate(Attempt, :count) == 12

    assert [[10]] =
             Repo.query!("SELECT count(*) FROM notification_claims WHERE kind='burst'").rows
  end

  @tag reboot: true, loopback: true
  test "an older singleton cannot hide two compatible case peers" do
    [first, second, third] =
      Repo.all(from a in Assignment, where: like(a.label, "Service %"), select: a.id, limit: 3)

    assert disposition(capture_report(service_report(first, 1, 3), NotificationScheduler.now())) ==
             "current"

    run_staging()

    Repo.query!(
      "INSERT INTO notification_policy_snapshots(revision,manifest,endpoints,actor,live) SELECT 3,manifest,endpoints,'test',true FROM notification_policy_snapshots WHERE revision=2"
    )

    Repo.query!("UPDATE notification_policy_pointer SET revision=3")

    for id <- [second, third] do
      assert disposition(capture_report(service_report(id, 1, 3), NotificationScheduler.now())) ==
               "current"
    end

    run_staging()
    enable_case(Repo.all(Incident) |> Enum.map(& &1.id))
    Mondek.NotificationCaseProbe.tick()
    probe = Repo.one!(from j in Oban.Job, where: j.worker == "Mondek.NotificationCaseProbe")
    assert :ok = Mondek.NotificationCaseProbe.perform(probe)
    assert_receive {:received, _, body}
    assert %{"count" => 2, "kind" => "exact_case"} = Jason.decode!(body)
  end

  @tag reboot: true, loopback: true
  test "abandoned admission hands each child to direct delivery only once" do
    {job, _} = sealed()
    assert {:ok, {:send, _}} = admit_setup(job)
    assert {:snooze, 1} = start_worker(job)

    Repo.query!(
      "UPDATE notification_bursts SET admitted_at=statement_timestamp()-interval '61 seconds'"
    )

    assert :ok = perform_setup(job)

    for [id] <- Repo.query!("SELECT job_id FROM notification_window_members").rows do
      child = Repo.get!(Oban.Job, id)
      assert :ok = Mondek.RoutedNotificationWorker.perform(child)
      assert :ok = Mondek.RoutedNotificationWorker.perform(child)
      assert_receive {:received, _, _}
    end

    refute_receive {:received, _, _}
    assert [[12]] = Repo.query!("SELECT count(*) FROM correlation_credits WHERE spent=2").rows
    assert [] = Repo.query!("SELECT FROM notification_claims").rows
  end

  @tag reboot: true, loopback: true
  test "only an oversized singleton records a warning and the original job still delivers" do
    {job, _} = sealed()
    assert {:ok, :changed} = admit_setup(job, 0, 1)

    [[id, job_id]] =
      Repo.query!(
        "SELECT occurrence_id::text,job_id FROM notification_window_members WHERE oversized AND state='direct'"
      ).rows

    assert Repo.aggregate(Attempt, :count) == 0
    direct = Repo.get!(Oban.Job, job_id)
    assert direct.state == "available"
    assert :ok = Mondek.RoutedNotificationWorker.perform(direct)
    assert_receive {:received, ^id, _}

    assert [[true, 1, "delivered"]] =
             Repo.query!(
               "SELECT m.oversized,c.spent,o.status FROM notification_window_members m JOIN correlation_credits c USING(occurrence_id) JOIN occurrences o ON o.id=m.occurrence_id WHERE m.job_id=$1",
               [job_id]
             ).rows

    assert [[true, "oversized"]] =
             Repo.query!(
               "SELECT released_at IS NOT NULL, release_reason FROM notification_window_members WHERE oversized"
             ).rows

    Repo.query!(
      "UPDATE oban_jobs SET attempted_at=scheduled_at + interval '125 milliseconds' WHERE id=$1",
      [closer().id]
    )

    assert :ok = perform_setup(closer())
    assert_receive {:received, _, body}
    assert %{"count" => 11} = Jason.decode!(body)

    import Phoenix.ConnTest, only: [get: 2]
    import Phoenix.LiveViewTest

    [[peer, incident]] =
      Repo.query!(
        "SELECT occurrence_id::text,incident_id::text FROM notification_window_members WHERE frozen LIMIT 1"
      ).rows

    for {suffix, surface} <- [{"", "#overview-panel"}, {"/full", "#notification-page"}] do
      {:ok, view, _} = live(Phoenix.ConnTest.build_conn(), "/notifications/#{peer}#{suffix}")
      scope = surface <> " [data-notification-body]"

      assert has_element?(
               view,
               scope <> " .notification-attempt-table td",
               "Accepted · Routine summary"
             )

      assert has_element?(view, scope <> " [data-delivery-event] li", "Routine summary")
      refute has_element?(view, scope <> " [data-batch-size-warning]")
      history = scope <> " [data-batch-history]"

      for text <- [
            "First eligible",
            "First joined",
            "Window sealed",
            "125 ms after scheduled time",
            "Summary accepted"
          ] do
        assert has_element?(view, history, text)
      end

      {:ok, individual, _} = live(Phoenix.ConnTest.build_conn(), "/notifications/#{id}#{suffix}")
      assert has_element?(individual, history, "Individual delivery · size limit exceeded")
      refute has_element?(individual, history, "Summary admitted")
      refute has_element?(individual, history, "Summary accepted")

      refute has_element?(view, scope, "SMTP relay")

      {:ok, owner, _} =
        live(Phoenix.ConnTest.build_conn(), "/incidents/health/#{incident}#{suffix}")

      owner_scope = if suffix == "", do: "#overview-panel", else: "#incident-page"
      assert has_element?(owner, owner_scope <> " td", "Accepted · Routine summary")
    end

    assert [[1]] =
             Repo.query!("SELECT count(*) FROM notification_window_members WHERE oversized").rows
  end

  @tag reboot: true, loopback: true
  test "a size split that fits only one member is not an original singleton" do
    {job, _} = sealed()
    assert {:ok, :changed} = admit_setup(job, 0, 800)

    assert [["size_split", false]] =
             Repo.query!(
               "SELECT release_reason,oversized FROM notification_window_members WHERE state='direct'"
             ).rows
  end

  @tag reboot: true, loopback: true
  test "byte splitting preserves the ordered set across two admissions" do
    {job, _} = sealed()
    assert {:ok, {:send, encoded}} = admit_setup(job, 0, 4000)
    assert {:ok, _} = Mondek.NotificationDelivery.deliver_named(encoded)
    Mondek.NotificationBurstWorker.record(Ecto.UUID.dump!(encoded.id), job.id, "accepted")
    assert :ok = perform_setup(job)

    [[next]] =
      Repo.query!("SELECT closer_job FROM notification_windows WHERE NOT repair_done").rows

    assert :ok = perform_setup(Repo.get!(Oban.Job, next))

    members =
      for count <- [8, 4] do
        assert_receive {:received, _, body}
        assert byte_size(body) <= 4000
        assert %{"count" => ^count, "members" => items} = Jason.decode!(body)
        Enum.map(items, & &1["fact_id"])
      end

    assert [] == Repo.query!("SELECT FROM notification_window_members WHERE oversized").rows

    assert [[12, 1]] =
             Repo.query!("""
             SELECT count(*), count(DISTINCT w.id) FILTER (WHERE w.seal_reason='split')
             FROM notification_window_members m JOIN notification_windows w ON m.window_id=w.id
             WHERE m.first_joined_at <= w.sealed_at AND m.release_reason='burst_accepted'
             """).rows

    assert List.flatten(members) ==
             Enum.map(
               Repo.query!(
                 "SELECT o.projection->>'fact' FROM notification_window_members m JOIN occurrences o ON o.id=m.occurrence_id ORDER BY m.first_at,m.obligation_id"
               ).rows,
               &hd/1
             )

    assert Repo.aggregate(Attempt, :count) == 12
  end

  @tag reboot: true, loopback: true
  test "racing a case probe with freeze conserves all twelve credits" do
    {job, _} = sealed()
    enable_case(Repo.all(Incident) |> Enum.take(3) |> Enum.map(& &1.id))
    Mondek.NotificationCaseProbe.tick()
    probe = Repo.one!(from j in Oban.Job, where: j.worker == "Mondek.NotificationCaseProbe")

    Task.await_many([
      Task.async(fn -> Mondek.NotificationCaseProbe.perform(probe) end),
      Task.async(fn -> Mondek.NotificationBurstWorker.perform(job) end)
    ])

    NotificationCollection.tick()
    assert :ok = perform_setup(closer())
    assert [[12]] = Repo.query!("SELECT count(*) FROM correlation_credits WHERE spent=1").rows
    assert Repo.aggregate(Attempt, :count) == 12
    assert [] = Repo.query!("SELECT FROM notification_claims").rows
  end

  defp enable_case(ids) do
    episodes = Enum.map(ids, &%{"type" => "individual", "id" => &1})
    now = NotificationScheduler.now()

    {:ok, review} =
      Mondek.Correlations.preview(
        %{
          "action" => "create",
          "request_id" => Ecto.UUID.generate(),
          "title" => "Related",
          "reason" => "Reboot",
          "episodes" => episodes
        },
        now
      )

    {:ok, r} = Mondek.Correlations.apply(review["review_token"], now)

    {:ok, preview} =
      Mondek.CaseControls.preview(
        r["case_id"],
        %{"action" => "enable", "note" => "Related", "request_id" => Ecto.UUID.generate()},
        now
      )

    {:ok, _} = Mondek.CaseControls.apply(preview["review_token"], now)
  end

  defp service_report(id, seq, count) do
    runner =
      if count in [100, 50, 25] and System.get_env("MONDEK_BURST_RUNNERS") != "single",
        do: id,
        else: control()["installation_id"]

    measurement("CRIT", seq, %{"assignment_id" => id, "installation_id" => runner})
  end

  defp reboot(count \\ 12) do
    ids = Repo.all(from a in Assignment, where: like(a.label, "Service %"), select: a.id)
    assert length(ids) == count

    for id <- ids do
      assert disposition(
               capture_report(
                 service_report(id, 1, count),
                 NotificationScheduler.now()
               )
             ) == "current"
    end

    for job <-
          Repo.all(from j in Oban.Job, where: j.worker == ^inspect(NotificationStagingWorker)),
        do: :ok = NotificationStagingWorker.perform(job)

    [[key, ^count, deadline]] =
      Repo.query!(
        "SELECT partition_key,count(*),min(deadline) FROM notification_window_members GROUP BY partition_key"
      ).rows

    {key, deadline, Enum.sort(ids)}
  end

  for position <- [0, -1], joined <- [true, false] do
    @tag :reboot
    test "busy owner #{position} cannot stall peers (joined=#{joined})" do
      {key, deadline, ids} = reboot()
      if unquote(joined), do: assert({:ok, 12} = collect(key))
      busy = Enum.at(ids, unquote(position))

      Repo.transaction(fn ->
        Repo.one!(from a in Assignment, where: a.id == ^busy, lock: "FOR UPDATE")

        unless unquote(joined) do
          assert {:ok, 11} =
                   Task.async(fn -> collect(key) end) |> Task.await()
        end

        assert {:ok, 11} =
                 Task.async(fn ->
                   collect(key, fn -> DateTime.add(deadline, 60) end)
                 end)
                 |> Task.await()

        assert [["sealed"]] = Repo.query!("SELECT state FROM notification_windows").rows

        assert [[11]] =
                 Repo.query!(
                   "SELECT count(*) FROM notification_window_members m JOIN incidents i ON i.id=m.incident_id WHERE i.assignment_id<>$1 AND m.state='waiting'",
                   [busy]
                 ).rows
      end)

      assert {:ok, 1} = collect(key, fn -> DateTime.add(deadline, 61) end)

      unless unquote(joined),
        do:
          assert(
            [[1]] =
              Repo.query!("SELECT count(*) FROM notification_window_members WHERE state='direct'").rows
          )
    end
  end

  @tag :reboot
  test "twelve staged services remain one sealed group across a late wake" do
    {key, deadline, _} = reboot()
    assert {:ok, 12} = collect(key)
    assert {:ok, 12} = collect(key, fn -> DateTime.add(deadline, 90) end)

    assert [["sealed", 12]] =
             Repo.query!(
               "SELECT w.state,count(*) FROM notification_windows w JOIN notification_window_members m ON m.window_id=w.id WHERE m.state='waiting' GROUP BY w.id"
             ).rows

    # Reconciliation after a missed signal must not fan out the other eleven.
    [held | _] = Repo.all(from i in Incident, order_by: i.id)

    {:ok, _} =
      reviewed_acknowledgement_fixture(
        held.id,
        3600,
        "investigating",
        NotificationScheduler.now()
      )

    members =
      Repo.all(from o in Occurrence, where: not is_nil(o.collection_revision), select: o.id)

    prepared = NotificationCollectionChecks.prepare(members)

    {:ok, loaded} =
      retry_setup(fn ->
        Repo.transaction(fn ->
          {^prepared, locks, deadline} = NotificationCollectionChecks.lock_subset!(prepared)
          NotificationCollectionChecks.evaluate!(prepared, locks, deadline)
        end)
      end)

    assert length(loaded) == 12
    assert Enum.count(loaded, &(&1.result == :held)) == 1

    for checked <- loaded do
      {:ok, direct} = NotificationQualification.collection_check(checked.row.id)
      assert Map.drop(checked, [:at]) == Map.drop(direct, [:at])
    end

    assert {:ok, 12} = collect(key, fn -> DateTime.add(deadline, 200) end)

    assert [[11, 1]] =
             Repo.query!(
               "SELECT count(*) FILTER(WHERE state='waiting'),count(*) FILTER(WHERE state='held') FROM notification_window_members"
             ).rows

    refute Repo.exists?(Attempt)
  end

  test "competing collectors leave one membership, one parked job and no debit" do
    [key, _, _, _] = stage()
    job = %Oban.Job{args: %{"partition" => key}}
    results = for _ <- 1..4, do: Task.async(fn -> NotificationCollection.perform(job) end)
    assert [:ok, :ok, :ok, :ok] = Task.await_many(results)

    assert [[1, 1, 1]] =
             Repo.query!(
               "SELECT count(*),count(DISTINCT window_id),count(DISTINCT job_id) FROM notification_window_members WHERE state='waiting'"
             ).rows

    assert [[1]] =
             Repo.query!("SELECT count(*) FROM notification_windows WHERE state='open'").rows

    refute Repo.exists?(Attempt)
  end

  test "a reopened incident shares its predecessor's assignment permit" do
    [_, original, _, _] = stage()

    assert disposition(capture_report(measurement("OK", 2), NotificationScheduler.now())) ==
             "current"

    run_staging()

    assert disposition(capture_report(measurement("CRIT", 3), NotificationScheduler.now())) ==
             "current"

    run_staging()

    [[later]] =
      Repo.query!(
        """
          SELECT m.occurrence_id::text FROM notification_window_members m
          JOIN notification_window_members original ON original.occurrence_id=$1
          WHERE m.incident_id<>original.incident_id AND m.endpoint=original.endpoint AND m.recipient=original.recipient
        """,
        [Ecto.UUID.dump!(original)]
      ).rows

    owners = NotificationCollectionChecks.prepare([original]).owners
    assert MapSet.size(owners) == 1
    assert NotificationCollectionChecks.prepare([later]).owners == owners
  end

  test "a genuine end cancels the unsent failure and owes no recovery" do
    [key, id, _, deadline] = stage()
    assert {:ok, 1} = collect(key)

    assert disposition(capture_report(measurement("OK", 2), NotificationScheduler.now())) ==
             "current"

    for job <-
          Repo.all(from j in Oban.Job, where: j.worker == ^inspect(NotificationStagingWorker)),
        do: :ok = NotificationStagingWorker.perform(job)

    assert :ended = parity(id)
    assert {:ok, 1} = collect(key, fn -> DateTime.add(deadline, 1) end)
    assert [["ended"]] = Repo.query!("SELECT state FROM notification_window_members").rows

    assert [] =
             Repo.query!("SELECT id FROM occurrences WHERE projection->>'purpose'='closure'").rows

    refute Repo.exists?(Attempt)
  end

  test "one remaining credit is reserved for ordinary delivery" do
    [key, id, _, _] = stage()

    Repo.query!("UPDATE correlation_credits SET \"limit\"=1 WHERE occurrence_id=$1", [
      Ecto.UUID.dump!(id)
    ])

    assert {:ok, 1} = collect(key)
    assert [["direct"]] = Repo.query!("SELECT state FROM notification_window_members").rows
    refute Repo.exists?(Attempt)
  end

  test "collection parks one real job and seals without spending or waking direct" do
    [key, id, first, deadline] = stage()
    assert DateTime.diff(deadline, first) == 30
    assert {:ok, _} = parity(id)
    assert {:ok, :busy} = NotificationQualification.admit_routed(id)
    assert {:ok, 1} = collect(key)

    assert [["waiting", "scheduled"]] =
             Repo.query!(
               "SELECT m.state,j.state FROM notification_window_members m JOIN oban_jobs j ON j.id=m.job_id"
             ).rows

    current = Repo.get!(Occurrence, id)
    [item] = Monitoring.inspect_occurrences([current], NotificationScheduler.now())
    assert item["gates"] == ["routine_batch_open"]
    refute Map.has_key?(item, "collection_revision")
    assert {:ok, _} = collect(key, fn -> deadline end)
    assert [["sealed"]] = Repo.query!("SELECT state FROM notification_windows").rows
    assert {:ok, _} = collect(key, fn -> DateTime.add(deadline, 200) end)
    assert [["waiting"]] = Repo.query!("SELECT state FROM notification_window_members").rows
    refute Repo.exists?(Attempt)
  end

  test "denial is rediscovered without a notification and cannot spend credit" do
    [key, id, _, _] = stage()
    assert {:ok, 1} = collect(key)

    prepared = predict(id)

    assert {:ok, "pending"} =
             Mondek.NotificationRestrictions.deny(Ecto.UUID.generate(), "ops", "*", "operator")

    assert :blocked = parity(id, prepared)
    NotificationCollection.tick()
    NotificationCollection.tick()

    [change] =
      Repo.all(
        from j in Oban.Job,
          where:
            j.worker == ^inspect(NotificationCollection) and
              fragment("jsonb_exists(?, 'expand')", j.args)
      )

    :ok = NotificationCollection.perform(change)
    NotificationCollection.tick()
    NotificationCollection.tick()

    [job] =
      Repo.all(
        from j in Oban.Job,
          where:
            j.worker == ^inspect(NotificationCollection) and
              fragment("jsonb_exists(?, 'partition')", j.args)
      )

    assert :ok = NotificationCollection.perform(job)
    assert [["blocked"]] = Repo.query!("SELECT state FROM notification_window_members").rows
    refute Repo.exists?(Attempt)
  end

  test "maintenance transfers the parked job and clears membership" do
    [key, id, _, _] = stage()
    assert {:ok, 1} = collect(key)
    prepared = predict(id)
    {:ok, _} = reviewed_maintenance_fixture(Repo.one!(Incident).assignment_id, 3600, "upgrade")
    NotificationCollection.tick()
    :ok = NotificationCollection.perform(%Oban.Job{args: %{"expand" => true}})
    assert :held = parity(id, prepared)
    assert {:ok, 1} = collect(key)

    assert [["held", ["maintenance"]]] =
             Repo.query!(
               "SELECT m.state,o.hold_reasons FROM notification_window_members m JOIN occurrences o ON m.occurrence_id=o.id"
             ).rows
  end

  test "an update inherits its predecessor's window even after it empties" do
    [key, id, first, deadline] = stage("WARN")
    assert {:ok, 1} = collect(key)
    [_, replacement, ^first, ^deadline] = stage("CRIT", 2)
    refute replacement == id
    assert :ended = parity(id)
    assert {:ok, _} = parity(replacement)
    assert {:ok, _} = collect(key, fn -> DateTime.add(deadline, -1) end)
    assert {:ok, _} = collect(key, fn -> DateTime.add(deadline, 31) end)

    assert [["ended"], ["waiting"]] =
             Repo.query!(
               "SELECT state FROM notification_window_members ORDER BY attention_revision"
             ).rows

    assert [[^deadline]] =
             Repo.query!("SELECT closes_at FROM notification_windows WHERE state='sealed'").rows
  end

  @tag :rule_change
  test "changing rules ten seconds before close cannot start a second allowance" do
    [old, _, _, _] = stage("WARN")
    assert {:ok, 1} = collect(old)
    # Advance only the durable interval. No sleeps or rewrites of incident evidence.
    deadline = DateTime.add(NotificationScheduler.now(), 10)
    first = DateTime.add(deadline, -300)

    Repo.query!("UPDATE notification_window_members SET first_at=$1,deadline=$2,due_at=$1", [
      first,
      deadline
    ])

    Repo.query!("UPDATE notification_windows SET closes_at=$1", [deadline])
    [new, _, ^first, ^deadline] = stage("CRIT", 2)
    refute new == old
    assert {:ok, 1} = collect(old)
    assert [["empty"]] = Repo.query!("SELECT state FROM notification_windows").rows
    assert {:ok, 1} = collect(new, fn -> deadline end)

    assert [["ended"], ["direct"]] =
             Repo.query!(
               "SELECT state FROM notification_window_members ORDER BY attention_revision"
             ).rows
  end

  test "expired work leaves collection without an attempt" do
    [key, id, _, _] = stage()

    Repo.update_all(from(o in Occurrence, where: o.id == ^id),
      set: [transport_expires_at: DateTime.add(NotificationScheduler.now(), -1)]
    )

    assert :expired = parity(id)
    assert {:ok, 1} = collect(key)
    assert [["ended"]] = Repo.query!("SELECT state FROM notification_window_members").rows
    refute Repo.exists?(Attempt)
  end

  test "an overdue never joined candidate goes directly at equality" do
    [key, _, _, deadline] = stage()
    assert {:ok, 1} = collect(key, fn -> deadline end)

    assert [["direct", "available"]] =
             Repo.query!(
               "SELECT m.state,j.state FROM notification_window_members m JOIN oban_jobs j ON j.id=m.job_id"
             ).rows

    assert [] = Repo.query!("SELECT state FROM notification_windows").rows
  end

  test "acknowledgement dirties waiting work and hands its job to timed holds" do
    [key, id, _, _] = stage()
    assert {:ok, 1} = collect(key)
    now = NotificationScheduler.now()
    {:ok, _} = reviewed_acknowledgement_fixture(Repo.one!(Incident).id, 3600, "hold", now)
    assert :held = parity(id)
    assert {:ok, 1} = collect(key)

    assert [["held", true]] =
             Repo.query!(
               "SELECT m.state,o.held_job_id=m.job_id FROM notification_window_members m JOIN occurrences o ON o.id=m.occurrence_id"
             ).rows

    assert [["empty"]] = Repo.query!("SELECT state FROM notification_windows").rows
    assert {:ok, {2, _}} = NotificationScheduler.wake(DateTime.add(now, 3601))
    refute Repo.exists?(Attempt)
  end
end
