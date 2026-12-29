# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.RoutedNotificationWorkerTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    NotificationFanout,
    NotificationComparisonFixture,
    NotificationPolicy,
    NotificationProjectPreview,
    NotificationStagingWorker,
    NotificationRestrictions,
    NotificationTransactions,
    RoutedNotificationWorker
  }

  @moduletag :tmp_dir

  def init(owner), do: owner

  def call(conn, {owner, responses}) do
    {:ok, bytes, conn} = Plug.Conn.read_body(conn)
    [id] = Plug.Conn.get_req_header(conn, "x-mondek-occurrence")
    attempt = Repo.get_by(Attempt, occurrence_id: id, status: "started") || %{id: nil}

    send(
      owner,
      {:request, id, conn.request_path, Jason.decode!(bytes), attempt.id,
       NotificationTransactions.status()}
    )

    code =
      Agent.get_and_update(responses, fn
        [code | rest] -> {code, rest}
        [] -> {if(conn.request_path == "/b", do: 503, else: 204), []}
      end)

    code =
      if code == :pause do
        send(owner, {:waiting_for_acceptance, self()})

        receive do
          :accept -> 204
        after
          3000 -> raise "test receiver timed out"
        end
      else
        code
      end

    conn = if code == 429, do: Plug.Conn.put_resp_header(conn, "retry-after", "65"), else: conn
    Plug.Conn.send_resp(conn, code, "")
  end

  setup %{tmp_dir: dir} do
    responses = start_supervised!({Agent, fn -> [] end})

    pid =
      start_supervised!(
        {Bandit, plug: {__MODULE__, {self(), responses}}, port: 0, ip: {127, 0, 0, 1}}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    NotificationFanout.configure(dir, "http://127.0.0.1:#{port}")
    connect()
    NotificationComparisonFixture.install!()

    on_exit(fn ->
      NotificationTransactions.reserve(false)
    end)

    manifest = NotificationPolicy.snapshot!(1).manifest
    {:ok, preview} = NotificationProjectPreview.review(%{"manifest" => manifest})
    %{manifest: manifest, token: preview.review_token, responses: responses}
  end

  defp activate(ctx) do
    assert {:ok, 2} =
             NotificationPolicy.install(ctx.manifest, ctx.token, 1, "operator", live: true)

    assert NotificationPolicy.live?()
  end

  defp jobs(worker) do
    Repo.all(from j in Oban.Job, where: j.worker == ^inspect(worker), order_by: j.id)
  end

  defp stage do
    job = List.last(jobs(NotificationStagingWorker))
    assert :ok = NotificationStagingWorker.perform(job)
    assert :ok = NotificationStagingWorker.perform(job)
    jobs(RoutedNotificationWorker)
  end

  test "operator summary coalesces changes and discloses only count and path", ctx do
    activate(ctx)
    file = Application.fetch_env!(:mondek, :notification_destinations)

    Application.put_env(:mondek, :notification_destinations, %{
      file
      | destinations: Map.delete(file.destinations, "b")
    })

    alias Mondek.NotificationRoutingHealth
    Repo.query!("UPDATE notification_routing_health SET state='{}'")
    on_exit(fn -> Repo.query!("UPDATE notification_routing_health SET state='{}'") end)
    assert :ok = NotificationRoutingHealth.perform(nil)
    assert %{count: count, status: "pending"} = NotificationRoutingHealth.status()
    assert count > 0
    refute_receive {:request, _, _, _, _, _}
    Repo.query!("UPDATE notification_routing_health SET state=jsonb_set(state,'{due}','0')")
    assert :ok = NotificationRoutingHealth.perform(nil)
    assert_receive {:request, _, "/a", body, nil, _}
    assert body == %{"count" => count, "kind" => "routing_issues", "path" => "/notifications"}
    assert :ok = NotificationRoutingHealth.perform(nil)
    assert NotificationRoutingHealth.status().status == "accepted"
    refute_receive {:request, _, _, _, _, _}
    Application.put_env(:mondek, :notification_destinations, file)
    assert :ok = NotificationRoutingHealth.perform(nil)
    assert NotificationRoutingHealth.status().status == "clear"
  end

  test "urgent exceptions reset only after fifteen clear minutes" do
    alias Mondek.NotificationRoutingHealth, as: H
    current = %{"last_sent" => 100, "sent" => %{"a" => true}, "seen" => ["a"]}
    assert H.reconcile(current, %{"a" => true, "b" => false}, 110)["due"] == 3700
    assert H.reconcile(current, %{"b" => true}, 110)["due"] == 140
    cleared = H.reconcile(current, %{}, 120)
    assert H.reconcile(cleared, %{"a" => true}, 1019)["due"] == nil
    assert H.reconcile(cleared, %{"a" => true}, 1020)["due"] == 1050
    assert H.reconcile(H.reconcile(current, %{"b" => true}, 110), %{}, 125)["due"] == nil
  end

  test "validate file checks operator and recipient identities even for inactive destinations",
       ctx do
    activate(ctx)
    file = Application.fetch_env!(:mondek, :notification_destinations)
    assert {:ok, _} = Mondek.NotificationActivation.preview(file)

    for id <- ["a", "b"] do
      candidate = %{
        file
        | revision: file.revision + 1,
          destinations: Map.delete(file.destinations, id),
          active_ids: ["c"]
      }

      assert {:error, reason} = Mondek.NotificationActivation.preview(candidate)
      assert reason =~ "reviewed route"
    end
  end

  test "a missed fact can be released independently to each reviewed endpoint", ctx do
    manifest =
      ctx.manifest
      |> update_in(
        ["recipients", Access.at(1)],
        &Map.merge(&1, %{"destinations" => ["b", "c"], "interrupting" => ["b", "c"]})
      )
      |> put_in(["routes", Access.at(1), "destinations"], ["b", "c"])

    {:ok, %{valid: true} = review} = NotificationProjectPreview.review(%{"manifest" => manifest})
    activate(%{ctx | manifest: manifest, token: review.review_token})
    file = Application.fetch_env!(:mondek, :notification_destinations)
    ingest(measurement("CRIT"))

    Application.put_env(:mondek, :notification_destinations, %{
      file
      | destinations: Map.drop(file.destinations, ["b", "c"])
    })

    assert [_] = stage()
    Application.put_env(:mondek, :notification_destinations, file)
    alias Mondek.NotificationQualification, as: Q

    for dest <- ["b", "c"] do
      assert [miss] = Mondek.NotificationMisses.list(1)

      item = %{
        "id" => miss.event,
        "fact" => miss.fact,
        "recipient" => miss.recipient,
        "destination" => dest
      }

      assert {:ok, %{status: "eligible", review_token: token}} = Q.release(item, "operator")

      assert {:ok, %{status: "reserved"}} =
               Q.release(Map.put(item, "review_token", token), "operator")

      assert {:error, :not_pending} = Q.release(item, "operator")
    end

    assert [] = Mondek.NotificationMisses.list(1)
    assert [_, _, _] = jobs(RoutedNotificationWorker)
  end

  test "an unqueued miss needs explicit release after the destination returns", ctx do
    activate(ctx)
    file = Application.fetch_env!(:mondek, :notification_destinations)
    ingest(measurement("CRIT"))

    Application.put_env(:mondek, :notification_destinations, %{
      file
      | destinations: Map.delete(file.destinations, "b")
    })

    assert [_] = stage()
    Application.put_env(:mondek, :notification_destinations, file)
    assert [_] = stage()
    assert [miss] = Mondek.NotificationMisses.list(1)
    assert miss.immediate

    item = %{
      "id" => miss.event,
      "fact" => miss.fact,
      "recipient" => miss.recipient,
      "destination" => "b"
    }

    alias Mondek.NotificationQualification, as: Q
    assert {:ok, %{status: "eligible", review_token: token}} = Q.release(item, "operator")
    i = Repo.one!(Incident)

    for mode <- ["until_incident_ends", "end"] do
      current = Repo.reload!(i)

      assert {:ok, _} =
               Monitoring.acknowledge(
                 i.id,
                 %{
                   "mode" => mode,
                   "revision" => current.acknowledgement_revision,
                   "attention_revision" => current.attention_revision
                 },
                 "Investigating",
                 at()
               )
    end

    assert {:ok, %{status: "stale"}} = Q.release(Map.put(item, "review_token", token), "operator")
    assert [_] = jobs(RoutedNotificationWorker)
    assert {:ok, %{review_token: fresh}} = Q.release(item, "operator")
    selected = Map.put(item, "review_token", fresh)
    assert {:ok, %{status: "reserved", id: id}} = Q.release(selected, "operator")
    assert {:error, :not_pending} = Q.release(selected, "operator")
    assert [_, job] = jobs(RoutedNotificationWorker)
    assert job.args["occurrence_id"] == id
    assert {:snooze, _} = RoutedNotificationWorker.perform(job)
    assert_receive {:request, ^id, "/b", _, _, _}
  end

  test "a comparison revision alone never selects the new worker" do
    refute NotificationPolicy.live?()

    ingest(measurement("CRIT"))
    assert length(jobs(Mondek.NotificationWorker)) == 2
    assert jobs(NotificationStagingWorker) == []
    assert jobs(RoutedNotificationWorker) == []
  end

  test "a live revision selects only routed deliveries and closes each attempted endpoint once",
       ctx do
    activate(ctx)
    assert disposition(ingest(measurement("CRIT"))) == "current"
    assert jobs(Mondek.NotificationWorker) == []
    assert [a, b] = stage()
    assert a.queue =~ "notification_immediate"
    assert b.queue =~ "notification_immediate"
    id = a.args["occurrence_id"]
    assert :ok = RoutedNotificationWorker.perform(a)

    assert_receive {:request, ^id, "/a", %{"health" => "CRIT", "count" => 1} = body, attempt,
                    %{routine: 0}}

    assert Repo.get!(Attempt, attempt).status == "accepted"
    assert Repo.get!(Occurrence, id).projection["body"] == body
    assert :ok = RoutedNotificationWorker.perform(a)
    refute_receive {:request, ^id, _, _, _, _}
    assert {:snooze, _} = RoutedNotificationWorker.perform(b)
    assert_receive {:request, _, "/b", _, failed, _}
    assert Repo.get!(Attempt, failed).status == "failed_or_ambiguous"
    ingest(measurement("OK", 2))
    assert [_, _, close_a, close_b] = stage()
    assert close_a.queue =~ "notification_immediate"
    assert close_b.queue =~ "notification_immediate"

    for job <- [close_a, close_b] do
      RoutedNotificationWorker.perform(job)
      assert_receive {:request, _, _, %{"kind" => "resolved"}, _, _}
    end

    assert Repo.aggregate(Attempt, :count) == 4
    assert jobs(Mondek.NotificationWorker) == []
  end

  test "an unsent opening is reviewed against live evidence and never broadcasts on adoption",
       ctx do
    ingest(measurement("CRIT"))
    [a, b] = Repo.all(from o in Occurrence, order_by: o.destination)
    {:ok, review} = NotificationProjectPreview.review(%{"manifest" => ctx.manifest})

    assert [%{open: 1, unsettled: 1}, %{open: 1, unsettled: 1}] =
             review.legacy_work.by_destination

    activate(%{ctx | token: review.review_token})
    alias Mondek.NotificationQualification, as: Q
    assert Enum.any?(Q.issues(), &(&1.id == a.id))
    item = %{"id" => a.id, "fact" => "legacy", "recipient" => "ops", "destination" => "a"}
    assert {:ok, %{status: "eligible", review_token: token}} = Q.release(item, "operator")
    assert jobs(NotificationStagingWorker) == []
    assert jobs(RoutedNotificationWorker) == []

    assert {:ok, %{status: "reserved", id: id}} =
             Q.release(Map.put(item, "review_token", token), "operator")

    assert [job] = stage()
    assert job.args["occurrence_id"] == id
    assert Repo.reload!(a).status == "superseded"
    assert Repo.reload!(b).status == "pending"
    assert :ok = RoutedNotificationWorker.perform(job)
    assert_receive {:request, ^id, "/a", %{"health" => "CRIT"}, _, _}
    ingest(measurement("OK", 2))
    assert [_, close] = stage()
    assert :ok = RoutedNotificationWorker.perform(close)
    assert_receive {:request, _, "/a", %{"kind" => "resolved"}, _, _}
  end

  test "sibling legacy items reuse the same decision across unchanged readings", ctx do
    ingest(measurement("CRIT"))
    [a, b] = Repo.all(from o in Occurrence, order_by: o.destination)
    activate(ctx)
    alias Mondek.NotificationQualification, as: Q
    item = %{"id" => b.id, "fact" => "legacy", "recipient" => "ops", "destination" => "a"}
    assert {:ok, %{review_token: token}} = Q.release(item, "operator")

    assert {:ok, %{status: "reserved"}} =
             Q.release(Map.put(item, "review_token", token), "operator")

    assert Repo.reload!(a).status == "superseded"
    assert Repo.reload!(b).status == "pending"
    ingest(measurement("CRIT", 2))
    assert {:error, :not_pending} = Q.release(item, "operator")
    second = %{item | "recipient" => "support", "destination" => "b"}
    assert {:ok, %{review_token: token}} = Q.release(second, "operator")

    assert {:ok, %{status: "reserved"}} =
             Q.release(Map.put(second, "review_token", token), "operator")

    assert Repo.reload!(b).status == "superseded"
    assert [_, _] = jobs(RoutedNotificationWorker)
  end

  test "accepted installation openings and their blocked closures stay visible", ctx do
    ingest(measurement("CRIT"))
    [job | _] = jobs(Mondek.NotificationWorker)
    assert :ok = Mondek.NotificationWorker.perform(job)
    assert_receive {:request, id, _, _, _, _}
    activate(ctx)
    assert Enum.any?(Mondek.NotificationQualification.issues(), &(&1.id == id))
    ingest(measurement("OK", 2))
    close = Repo.one!(from o in Occurrence, where: o.kind == "resolved")
    assert Enum.any?(Mondek.NotificationQualification.issues(), &(&1.id == close.id))
  end

  test "one routed outage call and one recovery call account for every interruption", ctx do
    activate(ctx)
    assert {:ok, _} = Mondek.MonitoringLoss.reconcile(at())
    assert {:ok, _} = Mondek.MonitoringLoss.reconcile(DateTime.add(at(), 86400))
    jobs = stage()
    assert length(jobs) == 1
    for job <- jobs, do: assert(:ok == RoutedNotificationWorker.perform(job))

    assert_receive {:request, _, "/a",
                    %{"kind" => "interruptions", "count" => 3, "members" => members}, _, _}

    assert Enum.all?(members, &(&1["kind"] == "interruption"))
    refute_receive {:request, _, _, _, _, _}
    Repo.update_all(Mondek.ResultStream, set: [retired_at: DateTime.add(at(), 86401)])
    assert {:ok, _} = Mondek.MonitoringLoss.reconcile(DateTime.add(at(), 86402))
    for job <- jobs(NotificationStagingWorker), do: NotificationStagingWorker.perform(job)
    Mondek.NotificationComparisonFixture.compare!()
    for job <- jobs(NotificationStagingWorker), do: NotificationStagingWorker.perform(job)
    closures = jobs(RoutedNotificationWorker) -- jobs
    assert length(closures) == 1
    for job <- closures, do: assert(:ok == RoutedNotificationWorker.perform(job))

    assert_receive {:request, _, "/a",
                    %{"kind" => "interruptions", "count" => 3, "members" => closed}, _, _}

    assert Enum.all?(closed, &(&1["kind"] == "withdrawal"))
    refute_receive {:request, _, _, _, _, _}
    assert 6 == Repo.aggregate(from(a in Attempt, where: a.status == "accepted"), :count)
  end

  test "exact cases group per receiver and failed peers honor the same retry floor", ctx do
    activate(ctx)

    for {key, n} <- [{"capacity", 1}, {"readiness", 2}] do
      r =
        measurement("WARN", 1, %{"assignment_id" => "10000000-0000-4000-8000-00000000000#{n}"})
        |> put_in(["results", Access.at(0), "key"], key)

      ingest(r)
      stage()
    end

    proposal = %{
      "action" => "create",
      "request_id" => Ecto.UUID.generate(),
      "title" => "Private title",
      "reason" => "Related",
      "episodes" => Enum.map(Repo.all(Incident), &%{"type" => "individual", "id" => &1.id})
    }

    {:ok, preview} = Mondek.Correlations.preview(proposal, at())
    {:ok, result} = Mondek.Correlations.apply(preview["review_token"], at())

    {:ok, control} =
      Mondek.CaseControls.preview(
        result["case_id"],
        %{"action" => "enable", "note" => "Reviewed", "request_id" => Ecto.UUID.generate()},
        at()
      )

    {:ok, _} = Mondek.CaseControls.apply(control["review_token"], at())
    [a, b, a2, b2] = jobs(RoutedNotificationWorker)
    assert :ok = RoutedNotificationWorker.perform(a)
    assert_receive {:request, _, "/a", %{"kind" => "exact_case", "count" => 2} = body, _, _}
    refute Jason.encode!(body) =~ "Private title"
    assert :ok = RoutedNotificationWorker.perform(a2)
    assert {:snooze, 30} = RoutedNotificationWorker.perform(b)
    assert_receive {:request, _, "/b", %{"kind" => "exact_case", "count" => 2}, _, _}
    assert {:snooze, wait} = RoutedNotificationWorker.perform(b2)
    assert wait in 1..30
    refute_receive {:request, _, _, _, _, _}
    assert 4 == Repo.aggregate(Attempt, :count)
    make_due()
    assert {:snooze, 60} = RoutedNotificationWorker.perform(b2)
    assert_receive {:request, _, "/b", %{"kind" => "exact_case", "count" => 2}, _, _}
    assert {:snooze, seconds} = RoutedNotificationWorker.perform(b)
    assert seconds in 59..60
    refute_receive {:request, _, _, _, _, _}
    assert 6 == Repo.aggregate(Attempt, :count)

    make_due()

    assert {:ok, envelope} =
             Mondek.NotificationQualification.admit_routed_group([
               b.args["occurrence_id"],
               b2.args["occurrence_id"]
             ])

    Mondek.NotificationEnvelope.bind!(envelope.id, b.id)
    receipt = %{"group" => envelope.id, "class" => "routine", "accepted" => true}
    leader = Repo.update!(Ecto.Changeset.change(b, args: Map.put(b.args, "receipt", receipt)))
    o = Repo.get!(Occurrence, b2.args["occurrence_id"])

    assert :ok = Mondek.Upgrade.GroupReceipts.check!()

    assert Mondek.NotificationEnvelope.wait(
             o,
             DateTime.add(Mondek.NotificationScheduler.now(), 3600)
           ) == 1

    assert {:snooze, 1} = RoutedNotificationWorker.perform(b2)
    assert :ok = RoutedNotificationWorker.perform(leader)
    assert :ok = RoutedNotificationWorker.perform(b2)
    refute_receive {:request, _, _, _, _, _}
  end

  defp make_due do
    Repo.query!(
      "UPDATE notification_envelope_members SET retry_at=clock_timestamp()-interval '1 second' WHERE retry_at IS NOT NULL"
    )
  end

  defp outage_job(ctx) do
    activate(ctx)
    assert {:ok, _} = Mondek.MonitoringLoss.reconcile(at())
    assert {:ok, _} = Mondek.MonitoringLoss.reconcile(DateTime.add(at(), 86400))
    [leader] = stage()
    leader
  end

  defp sibling_outage(ctx) do
    runner = control()["installation_id"]

    extra = %{
      "id" => "runner-support",
      "recipient" => "support",
      "match" => %{"kind" => "runner", "runner_id" => runner}
    }

    override = %{
      "id" => "page",
      "priority" => 1,
      "runner_id" => runner,
      "recipient" => "ops",
      "loss" => "immediate"
    }

    route = %{
      "id" => "urgent-ops",
      "priority" => 1,
      "recipient" => "ops",
      "match" => %{"kind" => "runner", "urgency" => "immediate"},
      "destinations" => ["a"]
    }

    manifest =
      ctx.manifest
      |> Map.put("loss_overrides", [override])
      |> Map.update!("mappings", &[extra | &1])
      |> Map.update!("routes", &[route | &1])

    {:ok, %{valid: true} = preview} = NotificationProjectPreview.review(%{"manifest" => manifest})
    activate(%{ctx | manifest: manifest, token: preview.review_token})
    assert {:ok, _} = Mondek.MonitoringLoss.reconcile(at())
    assert {:ok, _} = Mondek.MonitoringLoss.reconcile(DateTime.add(at(), 86400))
    {[page], [routine]} = Enum.split_with(stage(), &(&1.queue =~ "immediate"))
    assert page.args["monitoring_event"] == routine.args["monitoring_event"]
    ref = make_ref()

    :ok =
      :telemetry.attach_many(
        ref,
        [[:mondek, :monitoring_dispatch, :admission], [:mondek, :notification, :immediate_retry]],
        &__MODULE__.observe_loss/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(ref) end)
    {page, routine}
  end

  def observe_loss(event, _, _, owner) do
    if List.last(event) == :immediate_retry or Process.delete(:hold_loss) == true do
      send(owner, {List.last(event), self(), Repo.in_transaction?()})

      receive do
        :resume -> :ok
      after
        3000 -> :timeout
      end
    end
  end

  test "an Immediate outage retries once after sibling admission releases the runner", ctx do
    {page, routine} = sibling_outage(ctx)

    first =
      Task.async(fn ->
        Process.put(:hold_loss, true)
        RoutedNotificationWorker.perform(routine)
      end)

    assert_receive {:admission, _, true}, 2000
    second = Task.async(fn -> RoutedNotificationWorker.perform(page) end)
    assert_receive {:immediate_retry, pid, false}, 2000
    assert Repo.aggregate(Attempt, :count) == 0
    send(first.pid, :resume)
    assert Task.await(first) == {:snooze, 30}
    send(pid, :resume)
    assert Task.await(second) == :ok

    for path <- ["/b", "/a"] do
      assert_received {:request, _, ^path, %{"count" => 3}, _, _}
    end

    assert 6 == Repo.aggregate(Attempt, :count)
    assert [1, 1, 1, 1, 1, 1] == Repo.all(from c in Mondek.CorrelationCredit, select: c.spent)
    refute_received {:request, _, _, _, _, _}
  end

  test "an Immediate outage rechecks scoped acknowledgements after a lock timeout", ctx do
    {page, _routine} = sibling_outage(ctx)
    loss = Repo.one!(Mondek.MonitoringIncident)
    gap = Repo.get!(Occurrence, page.args["occurrence_id"]).projection["fact"]

    {:ok, worker} =
      Repo.transaction(fn ->
        Mondek.MonitoringLoss.lock_routed!(loss.id)
        worker = Task.async(fn -> RoutedNotificationWorker.perform(page) end)
        assert_receive {:immediate_retry, _, false}, 2000
        worker
      end)

    opts = %{
      "revision" => 0,
      "attention_revision" => loss.attention_revision,
      "scope" => "selected",
      "gap_ids" => [gap],
      "mode" => "until_incident_ends"
    }

    assert {:ok, _} =
             Mondek.MonitoringLoss.acknowledge(
               loss.id,
               opts,
               "Investigating",
               DateTime.add(at(), 86401)
             )

    send(worker.pid, :resume)
    assert Task.await(worker) == :ok
    assert_received {:request, _, "/a", %{"count" => 2, "members" => members}, _, _}
    refute Enum.any?(members, &(&1["fact_id"] == gap))
    assert 2 == Repo.aggregate(Attempt, :count)
    assert Repo.get!(Mondek.CorrelationCredit, page.args["occurrence_id"]).spent == 0
    refute_received {:request, _, _, _, _, _}
  end

  test "persistent runner locks bound Immediate retry and leave Routine admissions and receipts alone",
       ctx do
    {page, routine} = sibling_outage(ctx)
    loss = Repo.one!(Mondek.MonitoringIncident)

    Repo.transaction(fn ->
      Mondek.MonitoringLoss.lock_routed!(loss.id)

      assert Task.async(fn -> RoutedNotificationWorker.perform(routine) end) |> Task.await() ==
               {:snooze, 1}

      refute_received {:immediate_retry, _, _}
      worker = Task.async(fn -> RoutedNotificationWorker.perform(page) end)
      assert_receive {:immediate_retry, pid, false}, 2000
      send(pid, :resume)
      assert Task.await(worker) == {:snooze, 1}
      refute_received {:immediate_retry, _, _}
    end)

    refute Repo.exists?(Attempt)
    Agent.update(ctx.responses, fn _ -> [:pause] end)
    delivery = Task.async(fn -> RoutedNotificationWorker.perform(page) end)
    assert_receive {:request, _, "/a", %{"count" => 3}, _, _}, 2000
    assert_receive {:waiting_for_acceptance, receiver}, 2000

    Repo.transaction(fn ->
      Mondek.MonitoringLoss.lock_routed!(loss.id)
      send(receiver, :accept)
      assert Task.await(delivery) == {:snooze, 1}
      refute_received {:immediate_retry, _, _}
    end)

    saved = Repo.reload!(page)

    assert %{"accepted" => true, "monitoring" => _, "class" => "immediate"} =
             saved.args["receipt"]

    Repo.transaction(fn ->
      Mondek.MonitoringLoss.lock_routed!(loss.id)

      assert Task.async(fn -> RoutedNotificationWorker.perform(saved) end) |> Task.await() ==
               {:snooze, 1}

      refute_received {:immediate_retry, _, _}
    end)

    assert :ok = RoutedNotificationWorker.perform(Repo.reload!(saved))
    assert 3 == Repo.aggregate(from(a in Attempt, where: a.status == "accepted"), :count)
    refute_received {:request, _, _, _, _, _}
  end

  for {code, delay} <- [{503, 30}, {429, 65}] do
    test "a #{code} retries once for the entire authorized outage", ctx do
      job = outage_job(ctx)
      Agent.update(ctx.responses, fn _ -> [unquote(code)] end)
      assert {:snooze, unquote(delay)} = RoutedNotificationWorker.perform(job)
      assert_receive {:request, _, "/a", %{"count" => 3}, _, _}
      assert {:snooze, seconds} = RoutedNotificationWorker.perform(job)
      assert seconds > unquote(delay) - 2
      make_due()
      assert :ok = RoutedNotificationWorker.perform(job)
      assert_receive {:request, _, "/a", %{"count" => 3}, _, _}
      refute_receive {:request, _, _, _, _, _}
      assert [2, 2, 2] == Repo.all(from c in Mondek.CorrelationCredit, select: c.spent)
      assert 3 == Repo.aggregate(from(a in Attempt, where: a.status == "accepted"), :count)
    end
  end

  test "a newly acknowledged member is held separately on retry", ctx do
    job = outage_job(ctx)
    Agent.update(ctx.responses, fn _ -> [503] end)
    assert {:snooze, 30} = RoutedNotificationWorker.perform(job)
    assert_receive {:request, _, "/a", %{"count" => 3, "members" => [first | _]}, _, _}
    gap = first["fact_id"]
    loss = Repo.one!(Mondek.MonitoringIncident)

    opts = %{
      "revision" => 0,
      "attention_revision" => loss.attention_revision,
      "scope" => "selected",
      "gap_ids" => [gap],
      "mode" => "until_incident_ends"
    }

    assert {:ok, _} =
             Mondek.MonitoringLoss.acknowledge(
               loss.id,
               opts,
               "Investigating",
               DateTime.add(at(), 86401)
             )

    make_due()
    assert :ok = RoutedNotificationWorker.perform(job)
    assert_receive {:request, _, "/a", %{"count" => 2, "members" => members}, _, _}
    refute Enum.any?(members, &(&1["fact_id"] == gap))
    [held] = jobs(RoutedNotificationWorker) -- [job]
    assert {:snooze, _} = RoutedNotificationWorker.perform(held)
    refute_receive {:request, _, _, _, _, _}
  end

  test "a recovery blocked during staging can be rendered after reviewed restoration", ctx do
    job = outage_job(ctx)
    assert :ok = RoutedNotificationWorker.perform(job)
    assert_receive {:request, _, "/a", %{"count" => 3}, _, _}
    id = Ecto.UUID.generate()
    assert {:ok, "pending"} = NotificationRestrictions.deny(id, "ops", "*", "operator")
    Repo.update_all(Mondek.ResultStream, set: [retired_at: DateTime.add(at(), 86401)])
    assert {:ok, _} = Mondek.MonitoringLoss.reconcile(DateTime.add(at(), 86402))
    Mondek.NotificationComparisonFixture.compare!()
    for stage <- jobs(NotificationStagingWorker), do: NotificationStagingWorker.perform(stage)
    [closure] = jobs(RoutedNotificationWorker) -- [job]
    assert {:snooze, 30} = RoutedNotificationWorker.perform(closure)
    assert {:ok, review} = NotificationRestrictions.review_restore(id)

    assert {:ok, "cancelled"} =
             NotificationRestrictions.cancel(id, review.review_token, "operator")

    assert :ok = RoutedNotificationWorker.perform(closure)
    assert_receive {:request, _, "/a", %{"count" => 3, "members" => members}, _, _}
    assert Enum.all?(members, &(&1["kind"] == "withdrawal"))
    assert 6 == Repo.aggregate(Attempt, :count)
  end

  test "a lost receipt retries the group and late acceptance settles a newer failure", ctx do
    job = outage_job(ctx)
    assert {:ok, first} = Mondek.NotificationQualification.admit_monitoring(job)
    assert {:ok, _} = Mondek.NotificationDelivery.deliver_named(first.encoded)
    assert_receive {:request, _, "/a", %{"count" => 3}, _, _}
    assert {:snooze, 1} = RoutedNotificationWorker.perform(job)

    Repo.query!(
      "UPDATE attempts SET started_at=started_at-interval '61 seconds' WHERE status='started'"
    )

    Agent.update(ctx.responses, fn _ -> [503] end)
    assert {:snooze, 60} = RoutedNotificationWorker.perform(job)
    assert_receive {:request, _, "/a", %{"count" => 3}, _, _}

    assert {:ok, {:ok, :ok}} =
             Repo.transaction(fn ->
               Mondek.MonitoringDispatch.finish(first.id, :accepted, nil)
             end)

    make_due()
    assert :ok = RoutedNotificationWorker.perform(job)
    assert 3 == Repo.aggregate(from(o in Occurrence, where: o.status == "delivered"), :count)
    assert 6 == Repo.aggregate(Attempt, :count)
    refute_receive {:request, _, _, _, _, _}
  end

  test "a delayed outage receipt can be replayed without sending again", ctx do
    leader = outage_job(ctx)
    assert {:ok, envelope} = Mondek.NotificationQualification.admit_monitoring(leader)
    assert {:snooze, 1} = RoutedNotificationWorker.perform(leader)
    receipt = %{"monitoring" => envelope.id, "class" => "routine", "accepted" => true}

    saved =
      Repo.update!(Ecto.Changeset.change(leader, args: Map.put(leader.args, "receipt", receipt)))

    assert :ok = RoutedNotificationWorker.perform(saved)
    assert :ok = RoutedNotificationWorker.perform(saved)
    assert 3 == Repo.aggregate(from(a in Attempt, where: a.status == "accepted"), :count)
    refute_receive {:request, _, _, _, _, _}
  end

  test "transport backoff follows spent credits across Oban snoozes", ctx do
    activate(ctx)
    ingest(measurement("CRIT"))
    [_, job] = stage()
    assert {:snooze, 30} = RoutedNotificationWorker.perform(job)
    assert {:snooze, 60} = RoutedNotificationWorker.perform(job)
  end

  test "comparison coalesces queued staging and a replay cannot stage a successor job", ctx do
    activate(ctx)
    ingest(measurement("CRIT"))
    [job] = jobs(NotificationStagingWorker)
    NotificationComparisonFixture.compare!()
    assert [^job] = jobs(NotificationStagingWorker)
    assert [_, _] = stage()
    Repo.transaction(fn -> NotificationStagingWorker.enqueue!(job.args["event_id"]) end)
    assert [_, next] = jobs(NotificationStagingWorker)
    assert :ok = NotificationStagingWorker.perform(job)
    assert [[id]] = Repo.query!("SELECT staging_job FROM notification_decision_work").rows
    assert id == next.id
    assert [_, _] = stage()
  end

  test "first comparison catches eligibility restored after initial staging", ctx do
    activate(ctx)
    ingest(measurement("CRIT"))
    i = Repo.one!(Incident)

    for mode <- ["until_incident_ends", "end"] do
      current = Repo.reload!(i)

      assert {:ok, _} =
               Monitoring.acknowledge(
                 i.id,
                 %{
                   "mode" => mode,
                   "revision" => current.acknowledgement_revision,
                   "attention_revision" => current.attention_revision
                 },
                 "Investigating",
                 at()
               )

      if mode == "until_incident_ends", do: assert(stage() == [])
    end

    NotificationComparisonFixture.compare!()
    assert length(jobs(NotificationStagingWorker)) >= 2
    assert [_, _] = stage()
  end

  test "denial after scheduling blocks the intended receiver before I/O", ctx do
    activate(ctx)
    ingest(measurement("CRIT"))
    assert [a, b] = stage()

    assert {:ok, "pending"} =
             NotificationRestrictions.deny(Ecto.UUID.generate(), "ops", "*", "operator")

    assert {:snooze, _} = RoutedNotificationWorker.perform(a)
    assert Repo.aggregate(Attempt, :count) == 0
    assert {:snooze, _} = RoutedNotificationWorker.perform(b)
    assert_receive {:request, _, "/b", _, _, _}
    refute_receive {:request, _, "/a", _, _, _}
  end
end
