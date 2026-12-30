# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.ConditionDeliveryWebhook do
  import Plug.Conn
  import Ecto.Query

  def init(options), do: options

  def call(conn, options) do
    {:ok, body, conn} = read_body(conn)
    payload = Jason.decode!(body)

    committed =
      Mondek.Repo.exists?(
        from a in Mondek.Attempt,
          where: a.occurrence_id == ^payload["occurrence_id"] and a.status == "started"
      )

    settings = Agent.get(options[:state], & &1)
    send(options[:owner], {:condition_webhook, self(), payload, committed})

    if settings.pause do
      receive do
        :release -> :ok
      after
        2500 -> raise "Test did not release the paused webhook"
      end
    end

    send_resp(conn, settings.status, "recorded")
  end
end

defmodule Mondek.ConditionDeliveryTest do
  use Mondek.DataCase, async: false
  import Phoenix.ConnTest, except: [json_response: 2]
  import Mondek.APIResponse
  import Plug.Conn
  @endpoint MondekWeb.Endpoint

  alias Mondek.{
    Conditions,
    ConditionIncident,
    ConditionFact,
    Maintenance,
    MaintenanceSelection,
    OccurrenceEvidence,
    NotificationQualification,
    CorrelationCredit,
    NotificationWorker,
    Sweeper,
    Control
  }

  @tag :tmp_dir
  test "shared support reevaluations only notify uncovered destinations and preserve attempted ownership",
       %{tmp_dir: dir} do
    Mondek.NotificationFanout.configure(dir)
    Mondek.NotificationFanout.select(["a"])

    events = fn ->
      Repo.query!("SELECT id::text FROM notification_events WHERE kind='condition'").rows
      |> List.flatten()
    end

    [first, peer] = install(check_specs())
    send_sample(first, "WARN", 1, at())
    original = occurrence("WARN")
    assert original.destination == "webhook:a"
    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(original.id, at())

    send_sample(peer, "WARN", 1, at())
    send_sample(peer, "OK", 2, at())
    send_sample(peer, "WARN", 3, at())
    assert Repo.aggregate(Occurrence, :count) == 1

    [initial] = events.()
    Mondek.NotificationFanout.select(~w(a b))
    # A stable report alone does not backfill the new destination.
    send_sample(first, "WARN", 2, at())
    assert Repo.aggregate(Occurrence, :count) == 1
    send_sample(peer, "OK", 4, at())
    other = Repo.get_by!(Occurrence, destination: "webhook:b")
    assert original.condition_fact_id == other.condition_fact_id
    refute original.obligation_id == other.obligation_id
    [reevaluation] = events.() -- [initial]

    assert Enum.sort(
             Enum.map(
               Mondek.NotificationEvent.details(reevaluation),
               &{&1["outcome"], &1["occurrence_id"], &1["native_id"]}
             )
           ) ==
             [
               {"covered", original.id, original.condition_fact_id},
               {"created", other.id, other.condition_fact_id}
             ]

    stream = Repo.get_by!(Mondek.ResultStream, assignment_id: first.id)

    rows =
      Mondek.NotificationBehavior.for_result(Monitoring.stream_inspection(stream.id, at()), at()).recipients

    assert Enum.sort(Enum.map(rows, & &1.latest.id)) == Enum.sort([original.id, other.id])

    assert Map.new(rows, fn %{latest: latest} ->
             [%{"id" => event_id}] = latest.delivery_events
             {latest.id, event_id}
           end) == %{original.id => initial, other.id => reevaluation}

    send_sample(peer, "WARN", 5, at())
    send_sample(peer, "OK", 6, at())
    assert Repo.aggregate(Occurrence, :count) == 2

    # B never attempted, and A is now inactive. Only A is owed a closure.
    assert length(events.()) == 2
    Mondek.NotificationFanout.select(["b"])
    send_sample(first, "OK", 3, at())

    assert Repo.one!(from o in Occurrence, where: o.kind == "resolved").destination ==
             original.destination
  end

  @tag :tmp_dir
  test "a shared CRIT receipt only covers its own WARN during maintenance", %{tmp_dir: dir} do
    pid =
      start_supervised!(
        {Bandit, plug: {Mondek.NotificationFanout, self()}, port: 0, ip: {127, 0, 0, 1}}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    Mondek.NotificationFanout.configure(dir, "http://127.0.0.1:#{port}")
    {[warning, critical], group} = fire_pair()

    [accepted, failed] =
      Repo.all(
        from o in Occurrence, where: not is_nil(o.covered_warn_fact_id), order_by: o.destination
      )

    [covered, uncovered] =
      Repo.all(
        from o in Occurrence,
          where: o.condition_fact_id == ^accepted.covered_warn_fact_id,
          order_by: o.destination
      )

    assert :ok = NotificationWorker.perform(job(accepted))
    assert {:error, _} = NotificationWorker.perform(job(failed))
    assert Repo.reload!(covered).status == "superseded"
    assert Repo.reload!(uncovered).status == "pending"
    assert {:ok, _} = reviewed_maintenance_fixture(critical.id, 3600, "Maintenance", at())
    assert Conditions.delivery_eligibility(uncovered, group, at()) == :eligible
    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(uncovered.id, at())

    Mondek.NotificationFanout.select(["c"])
    send_sample(critical, "OK", 2, at())
    send_sample(warning, "OK", 2, at())

    assert Repo.all(
             from o in Occurrence,
               where: o.kind == "resolved",
               order_by: o.destination,
               select: o.destination
           ) == ["webhook:a", "webhook:b"]
  end

  test "shared facts remain available and changed support can request delivery after off" do
    set_notification_adapter(:off)
    {[_warning, critical], group} = fire_pair()
    assert Repo.get!(ConditionIncident, group.id).status == "open"
    assert Repo.exists?(from f in ConditionFact, where: f.condition_incident_id == ^group.id)
    refute Repo.exists?(Occurrence)
    refute Repo.exists?(Mondek.CorrelationCredit)
    refute Repo.exists?(from j in Oban.Job, where: j.worker == "Mondek.NotificationWorker")

    Application.put_env(:mondek, :notification_adapter, :webhook)
    send_sample(critical, "CRIT", 2, at())
    refute Repo.exists?(Occurrence)

    send_sample(critical, "WARN", 3, at())
    assert Repo.one!(Occurrence).payload["requested_fact"]["key"] == "WARN"
  end

  test "result notification behavior retains shared holds and historical ownership" do
    {[warning, critical], group} = fire_pair()
    assert {:ok, _} = Conditions.acknowledge(group.id, ack(group), "Known issue", at())
    stream = Repo.get_by!(Mondek.ResultStream, assignment_id: warning.id)

    inspect_behavior = fn ->
      [row] =
        Mondek.NotificationBehavior.for_result(
          Monitoring.stream_inspection(stream.id, at()),
          at()
        ).recipients

      row
    end

    shared = inspect_behavior.()
    assert shared.incident_id == group.id

    assert Enum.any?(
             shared.reasons,
             &String.contains?(&1, "shared acknowledgement with no scheduled expiry")
           )

    assert shared.flap == nil
    send_sample(warning, "OK", 2, at())
    send_sample(critical, "OK", 2, at())
    historical = inspect_behavior.()
    assert historical.incident_id == group.id
    assert historical.latest.id == shared.latest.id
    refute Enum.any?(historical.reasons, &String.contains?(&1, "no scheduled expiry"))
  end

  test "the API lists one operator incident and applies reviewed shared acknowledgement to every contribution" do
    {_checks, group} = fire_pair()
    listed = build_conn() |> get("/api/v1/incidents/health") |> json_response(200)
    assert listed["total"] == 1
    assert [%{"id" => id, "incident_kind" => "condition"}] = listed["items"]
    assert id == group.id
    assert hd(listed["items"])["incident_type"] == "condition"

    filtered = build_conn() |> get("/api/v1/incidents/health?search=search") |> json_response(200)
    assert hd(filtered["items"])["health"] == "CRIT"
    assert hd(filtered["items"])["matching_result_count"] == 1

    path = "/api/v1/incidents/health/#{id}"
    detail = build_conn() |> get(path) |> json_response(200)
    assert detail["counts"]["open"] == 2
    assert detail["incident"]["incident_type"] == "condition"
    assert Enum.all?(detail["contributions"], &(&1["incident"]["incident_type"] == "individual"))
    assert detail["counts"]["uncovered"] == 2

    request = ack(group) |> Map.put("note", "Investigating both observers")

    saved =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> post(path <> "/acknowledge", Jason.encode!(request))
      |> json_response(200)

    assert saved["id"] == id
    assert saved["incident_type"] == "condition"
    assert saved["acknowledgement_mode"] == "until_incident_ends"
    detail = build_conn() |> get(path) |> json_response(200)
    assert detail["counts"]["shared_acknowledged"] == 2
    assert detail["counts"]["uncovered"] == 0
    assert Enum.all?(detail["contributions"], & &1["coverage"]["shared_acknowledgement"])
    assert Enum.all?(detail["contributions"], &is_nil(&1["incident"]["acknowledgement_mode"]))

    assert (build_conn()
            |> put_req_header("content-type", "application/json")
            |> post(path <> "/acknowledge", Jason.encode!(request))
            |> json_response(409))["error"]

    empty =
      build_conn()
      |> get(path <> "?state=history&notification_status=delivered")
      |> json_response(200)

    assert empty["contributions"] == []
    assert empty["contribution_page"]["state"] == "history"
    assert empty["counts"]["open"] == 2
    assert empty["notification_page"]["status"] == "delivered"
  end

  test "operator incident queries count each group once and retain whole-group severity under filters" do
    {_checks, group} = fire_pair()
    page = Monitoring.list_incidents(%{}, at())
    assert page.total == 1
    assert [%{"id" => id, "incident_kind" => "condition", "health" => "CRIT"} = item] = page.items
    assert id == group.id
    assert item["open_contribution_count"] == 2
    assert item["result_count"] == 2
    assert item["observer_count"] == 1
    assert Monitoring.overview(at())["open_incident_count"] == 1

    filtered = Monitoring.list_incidents(%{"search" => "search"}, at())
    assert filtered.total == 1
    assert [match] = filtered.items
    assert match["id"] == group.id
    assert match["health"] == "CRIT"
    assert match["matching_result_count"] == 1
    assert match["open_contribution_count"] == 2
    assert match["scope_filtered"]
    assert Monitoring.list_incidents(%{"search" => "search", "health" => "WARN"}, at()).total == 0
    assert Monitoring.list_incidents(%{"runner_id" => Ecto.UUID.generate()}, at()).total == 0
  end

  test "one multi-output report is atomic while ordered buffered reports preserve recurrence" do
    spec = hd(check_specs())
    output = hd(spec["outputs"])
    outputs = for key <- ["local", "service"], do: Map.put(output, "key", key)
    [a] = install([Map.put(spec, "outputs", outputs)])
    first = multi_sample(a, [{"local", "CRIT"}, {"service", "OK"}], 1)
    assert disposition(ingest(first)) == "current"
    original = Repo.one!(ConditionIncident)

    assert {:ok, _} =
             Conditions.acknowledge(original.id, ack(original), "Known storage issue", at())

    handover = multi_sample(a, [{"local", "OK"}, {"service", "CRIT"}], 2)
    assert disposition(ingest(handover)) == "current"
    assert Repo.aggregate(ConditionIncident, :count) == 1
    assert Repo.aggregate(Occurrence, :count) == 1
    assert Repo.aggregate(Observation, :count) == 2
    assert Monitoring.acknowledgement_active?(Repo.get!(ConditionIncident, original.id), at())

    recovery = multi_sample(a, [{"local", "OK"}, {"service", "OK"}], 3)
    recurrence = multi_sample(a, [{"local", "CRIT"}, {"service", "OK"}], 4)

    assert {:ok, %{"dispositions" => dispositions}} =
             Monitoring.ingest(envelope([recovery, recurrence]), at())

    assert Enum.map(dispositions, & &1["disposition"]) == ["current", "current"]
    assert Repo.get!(ConditionIncident, original.id).closing_observation_id == recovery["id"]
    current = Repo.one!(from g in ConditionIncident, where: g.status == "open")
    refute current.id == original.id
    refute Monitoring.acknowledgement_active?(current, at())
    assert Repo.aggregate(Occurrence, :count) == 2
    assert Repo.aggregate(Observation, :count) == 4
  end

  test "a transport batch preserves the final recovery report even with tied receipt times" do
    {checks, group} = fire_pair()
    contributions = Repo.all(from i in Incident, order_by: [desc: i.id])

    [first, last] =
      Enum.map(contributions, fn i -> Enum.find(checks, &(&1.id == i.assignment_id)) end)

    recovery_a = multi_sample(first, [{"pressure", "OK"}], 2)
    recovery_b = multi_sample(last, [{"pressure", "OK"}], 2)

    assert {:ok, %{"dispositions" => dispositions}} =
             Monitoring.ingest(envelope([recovery_a, recovery_b]), at())

    assert Enum.all?(dispositions, &(&1["disposition"] == "current"))
    closed = Repo.get!(ConditionIncident, group.id)
    assert closed.status == "closed"
    assert closed.closing_observation_id == recovery_b["id"]
  end

  test "replacement is committed before the webhook and a retry sends identical evidence" do
    receiver = receiver(503)
    [first, second] = install(check_specs())
    send_sample(first, "CRIT", 1, at())
    original = occurrence("CRIT")
    queued = job(original)
    send_sample(second, "CRIT", 1, at())
    send_sample(first, "OK", 2, DateTime.add(at(), 1))
    assert {:error, _} = NotificationWorker.perform(queued)
    assert_receive {:condition_webhook, _, body, true}
    assert body["contribution_id"] != original.payload["contribution_id"]
    next = Repo.get!(Occurrence, body["occurrence_id"])
    assert next.payload == body
    assert next.obligation_id == original.id
    assert next.status == "retrying"
    assert job(next).id == queued.id

    Agent.update(receiver, &%{&1 | status: 204})
    assert :ok = NotificationWorker.perform(Repo.reload!(queued))
    assert_receive {:condition_webhook, _, ^body, true}
    assert Repo.reload!(next).status == "delivered"
    assert Repo.get!(ConditionFact, next.covered_warn_fact_id).covered_by_occurrence_id == next.id
    assert Repo.get!(Mondek.CorrelationCredit, next.id).spent == 2
  end

  test "rejected group delivery, explicit retry and shared hold preserve payload and fact budget" do
    receiver = receiver(503)
    {_checks, group} = fire_pair()
    critical = occurrence("CRIT")
    warning = occurrence("WARN")
    original_job = job(critical)
    assert {:ok, {:gated, 30}} = NotificationWorker.begin_attempt(warning.id, at())

    assert {:error, _} =
             NotificationWorker.perform(%{original_job | attempt: original_job.max_attempts})

    assert_receive {:condition_webhook, _, payload, true}
    assert payload == critical.payload
    assert Repo.get!(Occurrence, critical.id).status == "exhausted"
    Monitoring.change(original_job, %{state: "discarded"})

    assert Conditions.delivery_eligibility(warning, Repo.get!(ConditionIncident, group.id), at()) ==
             :eligible

    assert {:ok, _} = Conditions.acknowledge(group.id, ack(group), "Investigating storage", at())
    assert {:ok, retried} = Monitoring.retry_notification(critical.id, "Receiver repaired", at())
    assert retried["payload"] == payload
    replacement = job(critical)
    refute replacement.id == original_job.id

    assert {:ok, {:gated, 86_400}} =
             NotificationWorker.begin_attempt(critical.id, at(), replacement)

    assert Repo.aggregate(Attempt, :count) == 1

    assert {:error, :not_exhausted} =
             Monitoring.retry_notification(critical.id, "Duplicate retry", at())

    Monitoring.change(replacement, %{state: "scheduled", scheduled_at: DateTime.add(at(), 86_400)})

    group = Repo.get!(ConditionIncident, group.id)
    assert {:ok, _} = Conditions.acknowledge(group.id, ack(group, "end"), "Resume delivery", at())
    assert {:ok, {count, _}} = Sweeper.wake_held_notifications(at())
    assert count >= 1
    resumed = Repo.get!(Oban.Job, replacement.id)
    assert resumed.state == "available"
    assert resumed.attempt == replacement.attempt
    assert resumed.max_attempts == replacement.max_attempts
    Agent.update(receiver, &%{&1 | status: 204})
    assert :ok = NotificationWorker.perform(resumed)
    assert_receive {:condition_webhook, _, ^payload, true}
    assert Repo.get!(Occurrence, critical.id).status == "delivered"
    assert Repo.get!(Occurrence, warning.id).status == "superseded"

    assert Repo.get!(ConditionFact, critical.covered_warn_fact_id).covered_by_occurrence_id ==
             critical.id

    assert Repo.aggregate(Attempt, :count) == 2
    assert Repo.aggregate(OccurrenceEvidence, :count) == 2

    assert Repo.exists?(
             from c in Control,
               where: c.condition_incident_id == ^group.id and c.kind == "notification_retry"
           )

    assert MapSet.new(
             Enum.map(Monitoring.inspect_occurrences([critical, warning], at()), & &1["id"])
           ) == MapSet.new([critical.id, warning.id])
  end

  test "a second destination owns its shared fact, attempt and closure independently" do
    server = receiver(204)
    [first, peer] = install(check_specs())
    send_sample(first, "CRIT", 1, at())
    original = occurrence("CRIT")
    assert :ok = NotificationWorker.perform(job(original))
    stream = Repo.get_by!(Mondek.ResultStream, assignment_id: first.id)

    inspect_recipient = fn ->
      [row] =
        Mondek.NotificationBehavior.for_result(
          Monitoring.stream_inspection(stream.id, at()),
          at()
        ).recipients

      row
    end

    assert inspect_recipient.().accepted.id == original.id
    destination = original.destination <> "/other"
    Application.put_env(:mondek, :webhook_url, destination)
    refute inspect_recipient.().latest
    refute inspect_recipient.().accepted

    send_sample(peer, "CRIT", 1, DateTime.add(at(), 1))
    other = Repo.get_by!(Occurrence, destination: destination)
    assert other.condition_fact_id == original.condition_fact_id
    refute other.obligation_id == original.obligation_id
    Agent.update(server, &%{&1 | status: 503})
    assert {:error, _} = NotificationWorker.perform(job(other))
    assert inspect_recipient.().latest.id == other.id
    refute inspect_recipient.().accepted

    Application.put_env(:mondek, :webhook_url, original.destination)
    assert inspect_recipient.().latest.id == original.id
    assert inspect_recipient.().accepted.id == original.id
    send_sample(first, "OK", 2, DateTime.add(at(), 2))
    assert Repo.aggregate(Occurrence, :count) == 2
    send_sample(peer, "OK", 2, DateTime.add(at(), 3))
    closures = Repo.all(from o in Occurrence, where: o.kind == "resolved", select: o.destination)
    assert Enum.sort(closures) == Enum.sort([original.destination, destination])
  end

  test "accepted critical cannot cover another recipient's warning or redirect closure" do
    receiver(204)
    {[warning, critical], group} = fire_pair()
    first = occurrence("CRIT")
    assert :ok = NotificationWorker.perform(job(first))
    second = first.destination <> "/other"
    Application.put_env(:mondek, :webhook_url, second)
    send_sample(critical, "OK", 2, DateTime.add(at(), 1))
    next = Repo.get_by!(Occurrence, condition_incident_id: group.id, destination: second)
    assert next.payload["requested_fact"]["key"] == "WARN"
    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(next.id, DateTime.add(at(), 1))
    send_sample(warning, "OK", 2, DateTime.add(at(), 2))
    terminals = Repo.all(from o in Occurrence, where: o.kind == "resolved", select: o.destination)
    assert Enum.sort(terminals) == Enum.sort([first.destination, second])
  end

  test "late accepted critical receipt covers only its original warning lifetime" do
    receiver(204, true)
    {checks, old_group} = fire_pair()
    critical = occurrence("CRIT")
    task = Task.async(fn -> NotificationWorker.perform(job(critical)) end)
    assert_receive {:condition_webhook, server, _, true}, 1000
    for a <- checks, do: send_sample(a, "OK", 2, DateTime.add(at(), 1))
    assert Repo.get!(ConditionIncident, old_group.id).status == "closed"
    send_sample(hd(checks), "WARN", 3, DateTime.add(at(), 2))
    new_group = Repo.one!(from g in ConditionIncident, where: g.status == "open")
    refute new_group.id == old_group.id
    new_warning = occurrence("WARN", new_group.id)
    send(server, :release)
    assert :ok = Task.await(task, 5000)
    assert Repo.get!(Occurrence, critical.id).status == "superseded"

    assert Repo.get!(ConditionFact, critical.covered_warn_fact_id).covered_by_occurrence_id ==
             critical.id

    assert is_nil(
             Repo.get!(ConditionFact, new_warning.condition_fact_id).covered_by_occurrence_id
           )

    assert {:ok, {%Occurrence{id: delivered_id}, %Attempt{occurrence_id: attempted_id}}} =
             NotificationWorker.begin_attempt(new_warning.id, DateTime.add(at(), 2))

    assert delivered_id == new_warning.id
    assert attempted_id == new_warning.id
  end

  test "terminal group pruning removes its reference cycle but unfinished work retains all evidence" do
    receiver(204)
    {checks, group} = fire_pair()
    critical = occurrence("CRIT")
    assert :ok = NotificationWorker.perform(job(critical))
    assert_receive {:condition_webhook, _, _, true}
    for a <- checks, do: send_sample(a, "OK", 2, DateTime.add(at(), 1))

    resolution =
      Repo.one!(
        from o in Occurrence, where: o.condition_incident_id == ^group.id and o.kind == "resolved"
      )

    Repo.update_all(Oban.Job, set: [state: "completed", completed_at: at()])
    future = DateTime.add(at(), 40 * 86_400)
    evidence = Repo.all(Observation) |> Enum.map(& &1.id) |> Enum.sort()
    assert {:ok, _} = Sweeper.sweep(future)
    assert Repo.get!(ConditionIncident, group.id).status == "closed"
    assert Enum.sort(Enum.map(Repo.all(Observation), & &1.id)) == evidence
    assert Repo.aggregate(OccurrenceEvidence, :count) == 3
    # Simulate the missing job being restored after testing retention without it.
    restored = Monitoring.change(job(resolution), %{state: "available", completed_at: nil})
    assert :ok = NotificationWorker.perform(restored)
    Monitoring.change(restored, %{state: "completed", completed_at: at()})
    assert_receive {:condition_webhook, _, _, true}
    assert {:ok, _} = Sweeper.sweep(future)
    assert Repo.aggregate(ConditionIncident, :count) == 0
    assert Repo.aggregate(ConditionFact, :count) == 0
    assert Repo.aggregate(Incident, :count) == 0
    assert Repo.aggregate(Occurrence, :count) == 0
    assert Repo.aggregate(OccurrenceEvidence, :count) == 0
    assert Repo.aggregate(Attempt, :count) == 0
    assert Repo.aggregate(Observation, :count) == 2
  end

  test "partial stable check maintenance wakes the same group job with its original budget" do
    {checks, group} = fire_pair()
    critical = occurrence("CRIT")
    warning = occurrence("WARN")
    original_job = job(critical)
    critical_check = Enum.at(checks, 1)

    selector = %{
      "scope" => "stable_check",
      "source_id" => critical_check.source_id,
      "source_key" => critical_check.source_key,
      "environment" => critical_check.environment
    }

    proposal =
      [selector]
      |> MaintenanceSelection.proposal(at())
      |> Map.put("reason", "Volume maintenance")

    assert {:ok, review} = Maintenance.preview(proposal, 1, at())
    assert {:ok, window} = Maintenance.apply(review["review_token"], review["proposal"], at())

    assert {:ok, {:gated, 3600}} =
             NotificationWorker.begin_attempt(critical.id, at(), original_job)

    assert Conditions.delivery_eligibility(warning, group, at()) == :eligible
    Monitoring.change(original_job, %{state: "scheduled", scheduled_at: DateTime.add(at(), 3600)})

    assert {:ok, _} =
             Maintenance.cancel(window["id"], window["revision"], "Volume work complete", at())

    assert {:ok, {1, _}} = Sweeper.wake_held_notifications(at())
    resumed = Repo.get!(Oban.Job, original_job.id)
    assert resumed.state == "available"
    assert resumed.attempt == original_job.attempt
    assert resumed.max_attempts == original_job.max_attempts
    assert Repo.get!(Occurrence, critical.id).payload == critical.payload
    assert Repo.aggregate(Attempt, :count) == 0

    assert Conditions.delivery_eligibility(critical, Repo.get!(ConditionIncident, group.id), at()) ==
             :eligible
  end

  test "maintenance cancellation serializes with an in-flight grouped receipt" do
    receiver(204, true)
    {checks, group} = fire_pair()
    critical = occurrence("CRIT")
    task = Task.async(fn -> NotificationWorker.perform(job(critical)) end)
    assert_receive {:condition_webhook, server, _, true}, 1000
    a = hd(checks)
    assert {:ok, _} = reviewed_maintenance_fixture(a.id, 3600, "Node maintenance", at())
    # Hold the condition lock while cancellation reaches the same boundary.
    owner = self()

    blocker =
      Task.async(fn ->
        Repo.transaction(fn ->
          Conditions.lock!(group.id)
          %{rows: [[backend_pid]]} = Repo.query!("SELECT pg_backend_pid()")
          send(owner, {:condition_locked, backend_pid})

          receive do
            :unlock -> :ok
          after
            3000 -> raise "Test lock was not released"
          end
        end)
      end)

    assert_receive {:condition_locked, blocker_backend}, 1000

    cancellation =
      Task.async(fn -> reviewed_maintenance_fixture(a.id, 0, "Maintenance ended", at()) end)

    send(server, :release)
    await_lock_waiters(blocker_backend, System.monotonic_time(:millisecond) + 1500)
    send(blocker.pid, :unlock)
    assert {:ok, :ok} = Task.await(blocker, 5000)
    assert {:ok, _} = Task.await(cancellation, 5000)
    assert :ok = Task.await(task, 5000)
    assert Repo.get!(Occurrence, critical.id).status == "delivered"
    assert Repo.aggregate(Attempt, :count) == 1
  end

  defp receiver(status, pause \\ false) do
    state = start_supervised!({Agent, fn -> %{status: status, pause: pause} end})

    server =
      start_supervised!(
        {Bandit,
         plug: {Mondek.ConditionDeliveryWebhook, owner: self(), state: state},
         port: 0,
         ip: {127, 0, 0, 1}}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    previous = Application.fetch_env!(:mondek, :webhook_url)
    Application.put_env(:mondek, :webhook_url, "http://127.0.0.1:#{port}/webhook")
    on_exit(fn -> Application.put_env(:mondek, :webhook_url, previous) end)
    state
  end

  defp await_lock_waiters(blocker_backend, deadline) do
    %{rows: [[waiting]]} =
      Repo.query!(
        """
        SELECT count(*) FROM pg_stat_activity
        WHERE datname=current_database() AND wait_event_type='Lock' AND wait_event='advisory'
          AND $1=ANY(pg_blocking_pids(pid))
        """,
        [blocker_backend]
      )

    if waiting < 2 do
      assert System.monotonic_time(:millisecond) < deadline,
             "Both maintenance cancellation and receipt completion must reach the condition lock"

      Process.sleep(10)
      await_lock_waiters(blocker_backend, deadline)
    end
  end

  @tag :tmp_dir
  test "comparison reevaluates covered support without adding delivery and does not revive old severity facts",
       %{tmp_dir: dir} do
    alias Mondek.NotificationComparison
    [first, peer] = routed_checks(dir)
    send_sample(first, "WARN", 1, at())
    initial = Repo.aggregate(Occurrence, :count)
    send_sample(peer, "WARN", 1, at())
    assert Repo.aggregate(Occurrence, :count) == initial

    run = fn ->
      assert {:ok, n} = NotificationComparison.tick()

      for job <-
            Repo.all(
              from j in Oban.Job,
                where: j.worker == "Mondek.NotificationComparison",
                order_by: [desc: j.id],
                limit: ^n
            ),
          do: assert(:ok == NotificationComparison.perform(job))
    end

    run.()

    choices = fn ->
      Repo.query!("""
      SELECT recipient,actions->0->'preference'->>'urgency',gates
      FROM notification_decisions WHERE active AND actions->0->>'status'='direct' ORDER BY recipient
      """).rows
    end

    assert [["limited", "routine", []], ["ops", "immediate", []]] = choices.()
    assert {:ok, _} = reviewed_maintenance_fixture(peer.id, 3600, "Hold urgent supporter")
    run.()

    assert [["limited", "routine", []], ["ops", "routine", [%{"reason" => "maintenance"}]]] =
             choices.()

    assert {:ok, _} = reviewed_maintenance_fixture(peer.id, 0, "End hold")
    run.()
    assert [["limited", "routine", []], ["ops", "immediate", []]] = choices.()

    send_sample(peer, "CRIT", 2, at())
    send_sample(peer, "WARN", 3, at())
    send_sample(peer, "CRIT", 4, at())
    run.()

    assert [[1]] =
             Repo.query!(
               "SELECT count(*) FROM notification_decisions d, jsonb_array_elements(d.actions) a WHERE active AND a->>'status'='direct' AND a->>'severity'='CRIT'"
             ).rows
  end

  for {prior, spent} <- [pending: 0, failed: 1] do
    @tag :tmp_dir
    test "new support replaces a #{prior} alert even after the only original output recovers", %{
      tmp_dir: dir
    } do
      [visible, original] = routed_checks(dir, "routine")
      event = shared_sample(original, "WARN", 1)
      assert {:ok, [message]} = NotificationQualification.stage(event)
      assert message.projection["recipient"] == "ops"

      if unquote(prior) == :failed do
        assert {:ok, {_, attempt, bytes}} = NotificationQualification.admit(message.id)
        assert bytes =~ original.source_key
        refute bytes =~ visible.source_key
        assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :failed)
      end

      send_sample(visible, "WARN", 1, at())
      latest = shared_sample(original, "OK", 2)
      assert {:ok, rows} = NotificationQualification.stage(latest)
      assert [ops, limited] = Enum.sort_by(rows, & &1.destination)
      assert ops.id == message.id
      assert limited.projection["recipient"] == "limited"
      assert limited.condition_fact_id == ops.condition_fact_id
      assert {:ok, {_, _, bytes}} = NotificationQualification.admit(limited.id)
      assert bytes =~ visible.source_key
      refute bytes =~ original.source_key

      assert_support_successor(message, latest, visible, original, unquote(spent))
    end
  end

  for hold <- [:maintenance, :acknowledgement] do
    @tag :tmp_dir
    test "a failed shared retry keeps its bytes across individual #{hold}", %{tmp_dir: dir} do
      [a, b] = routed_checks(dir, "routine")
      send_sample(a, "WARN", 1, at())
      event = shared_sample(b, "WARN", 1)
      assert {:ok, rows} = NotificationQualification.stage(event)
      message = Enum.find(rows, &(&1.projection["recipient"] == "ops"))
      id = message.id
      assert {:ok, {_, first, bytes}} = NotificationQualification.admit(id)
      assert %{"count" => 2} = Jason.decode!(bytes)
      assert {:ok, :ok} = NotificationQualification.finish(first.id, :failed)

      for enabled <- [true, false] do
        toggle_hold(unquote(hold), b, enabled)

        assert {:ok, {%{id: ^id, transport_expires_at: nil}, attempt, ^bytes}} =
                 NotificationQualification.admit(id)

        assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :failed)
      end

      assert Repo.get!(CorrelationCredit, id).spent == 3
    end
  end

  @tag :tmp_dir
  test "lifting a hold after an attempted narrow alert preserves the original excerpt", %{
    tmp_dir: dir
  } do
    [a, b] = routed_checks(dir, "routine")
    send_sample(a, "WARN", 1, at())
    event = shared_sample(b, "WARN", 1)
    toggle_hold(:maintenance, b, true)
    assert {:ok, rows} = NotificationQualification.stage(event)
    id = Enum.find(rows, &(&1.projection["recipient"] == "ops")).id
    assert {:ok, {_, first, bytes}} = NotificationQualification.admit(id)
    assert %{"count" => 1} = Jason.decode!(bytes)
    assert {:ok, :ok} = NotificationQualification.finish(first.id, :failed)
    toggle_hold(:maintenance, b, false)
    assert {:ok, {%{id: ^id}, _, ^bytes}} = NotificationQualification.admit(id)
  end

  defp toggle_hold(:maintenance, b, enabled) do
    assert {:ok, _} =
             reviewed_maintenance_fixture(b.id, if(enabled, do: 3600, else: 0), "Control test")
  end

  defp toggle_hold(:acknowledgement, b, enabled) do
    i = Repo.get_by!(Mondek.Incident, assignment_id: b.id)
    mode = if enabled, do: "until_incident_ends", else: "end"
    assert {:ok, _} = Monitoring.acknowledge(i.id, ack(i, mode), "Control test", at())
  end

  @tag :tmp_dir
  test "an ordinary recovery narrows a failed shared retry without manual disclosure review", %{
    tmp_dir: dir
  } do
    [remaining, recovered] = routed_checks(dir, "routine")
    send_sample(remaining, "WARN", 1, at())
    event = shared_sample(recovered, "WARN", 1)
    assert {:ok, rows} = NotificationQualification.stage(event)
    message = Enum.find(rows, &(&1.projection["recipient"] == "ops"))
    assert {:ok, {_, attempt, bytes}} = NotificationQualification.admit(message.id)
    assert %{"count" => 2} = Jason.decode!(bytes)
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :failed)
    latest = shared_sample(recovered, "OK", 2)
    assert_support_successor(message, latest, remaining, recovered, 1)
  end

  @tag :tmp_dir
  test "a later recovery cannot authorize automatic replacement of a denied attempted supporter",
       %{tmp_dir: dir} do
    {_, denied, remaining, message, _} = shared_stage(dir)
    assert {:ok, {_, attempt, bytes}} = NotificationQualification.admit(message.id)
    assert bytes =~ denied.source_key
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :failed)
    revoke(denied)
    assert {:ok, :blocked} = NotificationQualification.admit(message.id)
    deadline = Repo.reload!(message).transport_expires_at
    assert deadline

    event = shared_sample(denied, "OK", 2)
    assert {:ok, _} = NotificationQualification.stage(event)
    assert {:ok, :blocked} = NotificationQualification.admit(message.id)
    assert Repo.reload!(message).transport_expires_at == deadline
    assert Repo.get!(CorrelationCredit, message.id).spent == 1
    assert {:ok, %{token: token}} = NotificationQualification.review(message.id)
    assert {:ok, replacement} = NotificationQualification.replace(message.id, token, "operator")
    assert replacement.transport_expires_at == deadline
    assert {:ok, {_, _, body}} = NotificationQualification.admit(replacement.id)
    assert body =~ remaining.source_key
    refute body =~ denied.source_key
    assert Repo.get!(CorrelationCredit, replacement.id).spent == 2
  end

  for timing <- [:before, :after, :delayed] do
    @tag :tmp_dir
    test "revocation #{timing} recovery cannot hide a new visible failure", %{tmp_dir: dir} do
      assert_revoked_recovery(dir, unquote(timing))
    end
  end

  defp assert_revoked_recovery(dir, timing) do
    {initial, a, b, ops, _} = accepted_pair(dir)

    if timing == :before do
      revoke(b)
      assert {:ok, rows} = NotificationQualification.stage(initial)
      refute Enum.any?(rows, &(&1.kind == "resolved"))
    end

    recovered = shared_sample(a, "OK", 2)
    if timing != :before, do: revoke(b)

    if timing != :delayed do
      assert {:ok, rows} = NotificationQualification.stage(recovered)
      assert Enum.any?(rows, &(&1.kind == "resolved" and &1.destination == ops.destination))
    end

    returned = shared_sample(a, "WARN", 3)
    assert {:ok, rows} = NotificationQualification.stage(returned)

    assert [next] =
             Enum.filter(rows, &(&1.kind == "firing" and &1.projection["recipient"] == "ops"))

    refute next.projection["cycle"] == ops.projection["cycle"]
    assert {:ok, {_, attempt, page}} = NotificationQualification.admit(next.id)
    assert page =~ a.source_key
    refute page =~ b.source_key
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :accepted)

    assert [terminal] =
             Enum.filter(rows, &(&1.kind == "resolved" and &1.destination == ops.destination))

    [[request]] =
      Repo.query!("SELECT request_id::text FROM notification_restrictions WHERE recipient='ops'").rows

    assert {:ok, restore} = Mondek.NotificationRestrictions.review_restore(request)

    assert {:ok, _} =
             Mondek.NotificationRestrictions.cancel(request, restore.review_token, "operator")

    assert {:ok, {_, _, body}} = NotificationQualification.admit(terminal.id)
    assert body =~ a.source_key
    refute body =~ b.source_key
    assert {:ok, :delivered} = NotificationQualification.admit(next.id)
  end

  @tag :tmp_dir
  test "a supporter denied before its failure never keeps another output's alert open", %{
    tmp_dir: dir
  } do
    [visible, hidden] = routed_checks(dir)
    send_sample(hidden, "OK", 1, at())
    revoke(hidden)
    send_sample(visible, "WARN", 1, at())
    event = shared_sample(hidden, "WARN", 2)
    assert {:ok, rows} = NotificationQualification.stage(event)
    message = Enum.find(rows, &(&1.projection["recipient"] == "ops"))
    assert {:ok, {_, attempt, page}} = NotificationQualification.admit(message.id)
    assert %{"count" => 1} = Jason.decode!(page)
    refute page =~ hidden.source_key
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :accepted)

    recovered = shared_sample(visible, "OK", 2)
    assert Repo.one!(ConditionIncident).status == "open"
    assert {:ok, [terminal]} = NotificationQualification.stage(recovered)
    assert terminal.kind == "resolved"
    assert terminal.destination == message.destination
    assert {:ok, {_, _, body}} = NotificationQualification.admit(terminal.id)
    assert %{"count" => 1} = Jason.decode!(body)
    assert body =~ visible.source_key
    refute body =~ hidden.source_key
  end

  @tag :tmp_dir
  test "restoring a grant on the current event joins the next support change", %{tmp_dir: dir} do
    [visible, hidden] = routed_checks(dir)
    request = Ecto.UUID.generate()

    assert {:ok, "pending"} =
             Mondek.NotificationRestrictions.deny(request, "ops", "*", "operator")

    event = shared_sample(hidden, "WARN", 1)
    assert {:ok, []} = NotificationQualification.stage(event)
    assert {:ok, restore} = Mondek.NotificationRestrictions.review_restore(request)

    assert {:ok, _} =
             Mondek.NotificationRestrictions.cancel(request, restore.review_token, "operator")

    assert {:ok, [message]} = NotificationQualification.stage(event)
    assert message.projection["cycle"] == event
    assert {:ok, {_, attempt, _}} = NotificationQualification.admit(message.id)
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :accepted)

    joined = shared_sample(visible, "WARN", 1)
    assert {:ok, rows} = NotificationQualification.stage(joined)
    assert [same] = Enum.filter(rows, &(&1.destination == message.destination))
    assert same.id == message.id
  end

  @tag :tmp_dir
  test "pausing delivery through a recovery preserves the next recipient cycle", %{tmp_dir: dir} do
    {_, visible, _, ops, limited} = accepted_pair(dir)
    before = Repo.aggregate(Occurrence, :count)
    set_notification_adapter(:off)
    send_sample(visible, "OK", 2, at())
    assert Repo.aggregate(Occurrence, :count) == before
    Application.put_env(:mondek, :notification_adapter, :webhook)
    returned = shared_sample(visible, "WARN", 3)
    assert {:ok, rows} = NotificationQualification.stage(returned)
    private = Enum.filter(rows, &(&1.destination == limited.destination))
    assert [next, terminal] = Enum.sort_by(private, & &1.kind)
    assert terminal.kind == "resolved"
    assert next.kind == "firing"
    refute next.obligation_id == limited.obligation_id
    assert {:ok, {_, _, _}} = NotificationQualification.admit(terminal.id)
    assert {:ok, {_, _, _}} = NotificationQualification.admit(next.id)
    assert {:ok, :delivered} = NotificationQualification.admit(ops.id)
  end

  @tag :tmp_dir
  test "a recipient's last visible recovery and next failure are independent of ongoing shared support",
       %{tmp_dir: dir} do
    {initial, visible, hidden, ops, limited} = accepted_pair(dir)

    # A hold makes the only visible failure ineligible, without resolving it.
    assert {:ok, _} = reviewed_maintenance_fixture(visible.id, 3600, "Maintenance")
    assert {:ok, held} = NotificationQualification.stage(initial)
    refute Enum.any?(held, &(&1.kind == "resolved"))
    assert {:ok, _} = reviewed_maintenance_fixture(visible.id, 0, "Resume alerts")

    recovered = shared_sample(visible, "OK", 2)
    assert Repo.one!(ConditionIncident).status == "open"
    assert {:ok, rows} = NotificationQualification.stage(recovered)
    assert [terminal] = Enum.filter(rows, &(&1.kind == "resolved"))
    assert terminal.destination == limited.destination
    assert {:ok, {_, attempt, recovery}} = NotificationQualification.admit(terminal.id)

    assert %{"kind" => "resolved", "count" => 1, "summary" => "1 contributor"} =
             Jason.decode!(recovery)

    assert recovery =~ visible.source_key
    refute recovery =~ hidden.source_key
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :accepted)

    returned = shared_sample(visible, "WARN", 3)
    assert {:ok, rows} = NotificationQualification.stage(returned)

    assert [next] =
             Enum.filter(rows, &(&1.destination == limited.destination and &1.kind == "firing"))

    assert next.condition_fact_id == limited.condition_fact_id
    refute next.obligation_id == limited.obligation_id
    assert Repo.get!(CorrelationCredit, next.id).spent == 0
    assert {:ok, {_, _, page}} = NotificationQualification.admit(next.id)
    assert %{"count" => 1, "health" => "WARN"} = Jason.decode!(page)
    assert page =~ visible.source_key
    refute page =~ hidden.source_key
    assert {:ok, :delivered} = NotificationQualification.admit(ops.id)
    assert {:ok, _} = NotificationQualification.stage(returned)
    assert {:ok, _} = NotificationQualification.stage(recovered)
    assert Repo.aggregate(from(o in Occurrence, where: not is_nil(o.projection)), :count) == 4
  end

  @tag :tmp_dir
  test "a delayed worker preserves a recipient's recovery between two failures", %{tmp_dir: dir} do
    {_, visible, hidden, ops, limited} = accepted_pair(dir)
    recovered = shared_sample(visible, "OK", 2)
    returned = shared_sample(visible, "WARN", 3)

    # The worker may see the later transition first. Replaying both events
    # must leave one new opening and one terminal debt for the prior cycle.
    for event <- [returned, recovered, returned, recovered] do
      assert {:ok, _} = NotificationQualification.stage(event)
    end

    named = Repo.all(from o in Occurrence, where: not is_nil(o.projection))
    assert length(named) == 4
    assert [terminal] = Enum.filter(named, &(&1.kind == "resolved"))
    assert terminal.destination == limited.destination
    assert {:ok, {_, _, recovery}} = NotificationQualification.admit(terminal.id)
    assert %{"count" => 1, "kind" => "resolved"} = Jason.decode!(recovery)
    assert recovery =~ visible.source_key
    refute recovery =~ hidden.source_key

    assert [next] =
             Enum.filter(
               named,
               &(&1.kind == "firing" and &1.destination == limited.destination and
                   &1.id != limited.id)
             )

    refute next.obligation_id == limited.obligation_id
    assert {:ok, {_, _, page}} = NotificationQualification.admit(next.id)
    assert %{"count" => 1, "health" => "WARN"} = Jason.decode!(page)
    refute page =~ hidden.source_key
    assert {:ok, :delivered} = NotificationQualification.admit(ops.id)
  end

  @tag :tmp_dir
  test "a recipient projection failure leaves an issue while the other audience can still receive",
       %{tmp_dir: dir} do
    [visible, hidden] = routed_checks(dir)
    send_sample(visible, "WARN", 1, at())
    event = shared_sample(hidden, "WARN", 1)

    # Inject a scope above the private manifest limit without changing
    # either grant. Only ops can see these additional supporters.
    [[evidence]] =
      Repo.query!("SELECT evidence FROM notification_decision_work WHERE event_id=$1", [
        Ecto.UUID.dump!(event)
      ]).rows

    oversized =
      update_in(evidence, ["facts", Access.at(0), "supporters"], fn supporters ->
        source = Enum.find(supporters, &(&1["selector"]["check_key"] == hidden.source_key))
        extras = for _ <- 1..4_999, do: %{source | "id" => "output:" <> Ecto.UUID.generate()}
        supporters ++ extras
      end)

    Repo.query!("UPDATE notification_decision_work SET evidence=$2 WHERE event_id=$1", [
      Ecto.UUID.dump!(event),
      oversized
    ])

    assert {:ok, [limited]} = NotificationQualification.stage(event)
    assert limited.projection["recipient"] == "limited"
    assert {:ok, {_, _, body}} = NotificationQualification.admit(limited.id)
    assert %{"count" => 1} = Jason.decode!(body)
    refute body =~ hidden.source_key
    assert {:ok, _} = NotificationQualification.stage(event)

    assert [
             %{
               id: ^event,
               recipient: "ops",
               status: "blocked",
               reason: "projection_too_large",
               destination: "b"
             }
           ] = NotificationQualification.issues()

    assert Repo.aggregate(from(o in Occurrence, where: not is_nil(o.projection)), :count) == 1
  end

  defp accepted_pair(dir) do
    {_, _, _, ops, limited} = pair = shared_stage(dir)

    for row <- [ops, limited] do
      assert {:ok, {_, attempt, _}} = NotificationQualification.admit(row.id)
      assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :accepted)
    end

    pair
  end

  defp shared_sample(assignment, health, sequence) do
    events = fn ->
      Repo.query!("SELECT event_id::text FROM notification_decision_work WHERE kind='condition'").rows
    end

    before = events.()
    send_sample(assignment, health, sequence, at())
    [[id]] = events.() -- before
    id
  end

  defp assert_support_successor(message, event, remaining, recovered, spent) do
    credit = Repo.get!(CorrelationCredit, message.id)
    assert credit.spent == spent
    assert {:ok, {successor, attempt, bytes}} = NotificationQualification.admit(message.id)
    assert successor.message_version == 2
    assert successor.obligation_id == message.obligation_id
    assert successor.condition_fact_id == message.condition_fact_id
    assert successor.projection["event"] == event
    refute successor.transport_expires_at
    assert %{"count" => 1, "summary" => "1 contributor"} = Jason.decode!(bytes)
    assert bytes =~ remaining.source_key
    refute bytes =~ recovered.source_key
    assert Repo.reload!(message).status == "superseded"
    assert Repo.reload!(message).projection == message.projection
    refute Repo.get(CorrelationCredit, message.id)
    carried = Repo.get!(CorrelationCredit, successor.id)
    assert carried.limit == credit.limit
    assert carried.spent == spent + 1
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :accepted)
    assert {:ok, :delivered} = NotificationQualification.admit(successor.id)
  end

  @tag :tmp_dir
  test "a preattempt denial replaces the shared count under the original obligation",
       %{tmp_dir: dir} do
    {event, first, peer, message, limited} = shared_stage(dir)
    assert {:ok, {_, limited_attempt, bytes}} = NotificationQualification.admit(limited.id)
    assert %{"count" => 1} = Jason.decode!(bytes)
    refute bytes =~ peer.source_key
    assert {:ok, _} = NotificationQualification.finish(limited_attempt.id, :accepted)
    original_credit = Repo.get!(CorrelationCredit, message.id)
    revoke(first)

    assert {:ok, rows} = NotificationQualification.stage(event)
    staged = Enum.find(rows, &(&1.destination == message.destination))
    assert {:ok, {next, _, body}} = NotificationQualification.admit(staged.id)
    assert next.id != message.id
    assert next.obligation_id == message.obligation_id
    assert next.message_version == 2
    assert Repo.reload!(message).status == "superseded"
    refute Repo.get(CorrelationCredit, message.id)
    assert Repo.get!(CorrelationCredit, next.id).spent == original_credit.spent + 1
    assert %{"count" => 1, "summary" => "1 contributor"} = Jason.decode!(body)
    refute body =~ first.source_key
    assert body =~ peer.source_key
  end

  @tag :tmp_dir
  test "a denied attempted version stays frozen until reviewed replacement transfers the remaining budget",
       %{tmp_dir: dir} do
    {event, first, peer, message, _} = shared_stage(dir)
    assert {:ok, {_, attempt, bytes}} = NotificationQualification.admit(message.id)
    assert %{"count" => 2} = Jason.decode!(bytes)
    assert bytes =~ first.source_key
    assert bytes =~ peer.source_key
    assert {:ok, _} = NotificationQualification.finish(attempt.id, :failed)
    revoke(first)
    assert {:ok, :blocked} = NotificationQualification.admit(message.id)
    denied = Repo.reload!(message)
    assert denied.projection == message.projection
    assert denied.transport_expires_at
    assert {:ok, _} = NotificationQualification.stage(event)

    assert Repo.aggregate(
             from(o in Occurrence, where: o.obligation_id == ^message.obligation_id),
             :count
           ) == 1

    assert {:ok, %{token: token, warning: warning}} = NotificationQualification.review(message.id)
    assert is_binary(warning) and warning != ""
    assert {:ok, replacement} = NotificationQualification.replace(message.id, token, "operator")
    assert replacement.obligation_id == message.obligation_id
    assert replacement.message_version == 2
    assert replacement.transport_expires_at == denied.transport_expires_at
    assert Repo.reload!(message).status == "superseded"
    assert Repo.reload!(message).projection == message.projection
    refute Repo.get(CorrelationCredit, message.id)
    assert Repo.get!(CorrelationCredit, replacement.id).spent == 1
    assert {:ok, {_, _, body}} = NotificationQualification.admit(replacement.id)
    assert Repo.get!(CorrelationCredit, replacement.id).spent == 2
    assert %{"count" => 1} = Jason.decode!(body)
    refute body =~ first.source_key
    assert body =~ peer.source_key
  end

  @tag :tmp_dir
  test "closure invalidates a reviewed replacement and filters attempted evidence independently",
       %{tmp_dir: dir} do
    {event, first, peer, message, _} = shared_stage(dir)
    assert {:ok, {_, attempt, _}} = NotificationQualification.admit(message.id)
    assert {:ok, _} = NotificationQualification.finish(attempt.id, :failed)
    revoke(first)
    assert {:ok, :blocked} = NotificationQualification.admit(message.id)
    assert {:ok, %{token: token}} = NotificationQualification.review(message.id)
    send_sample(first, "OK", 2, at())
    send_sample(peer, "OK", 2, at())

    refute match?(
             {:ok, %Occurrence{}},
             NotificationQualification.replace(message.id, token, "operator")
           )

    assert {:ok, [terminal]} = NotificationQualification.stage(event)
    assert terminal.destination == message.destination
    assert {:ok, {_, _, body}} = NotificationQualification.admit(terminal.id)
    assert %{"count" => 1} = Jason.decode!(body)
    refute body =~ first.source_key
    assert body =~ peer.source_key
  end

  @tag :tmp_dir
  test "revoking the Immediate contributor starts the attempted page deadline despite Routine support",
       %{tmp_dir: dir} do
    {_, _, urgent, page, _} = shared_stage(dir)
    assert {:ok, {_, attempt, _}} = NotificationQualification.admit(page.id)
    assert {:ok, _} = NotificationQualification.finish(attempt.id, :failed)
    revoke(urgent)
    assert {:ok, :blocked} = NotificationQualification.admit(page.id)
    deadline = Repo.reload!(page).transport_expires_at
    assert deadline

    assert Enum.any?(
             NotificationQualification.issues(),
             &(&1.id == page.id and &1.deadline == deadline)
           )

    assert {:ok, :blocked} = NotificationQualification.admit(page.id)
    assert Repo.reload!(page).transport_expires_at == deadline
    assert Repo.get!(CorrelationCredit, page.id).spent == 1
  end

  @tag :tmp_dir
  test "a late acceptance fences reviewed replacement before another debit", %{tmp_dir: dir} do
    {_, first, _, message, _} = shared_stage(dir)
    assert {:ok, {_, attempt, _}} = NotificationQualification.admit(message.id)
    revoke(first)
    assert {:ok, :blocked} = NotificationQualification.admit(message.id)
    assert {:ok, %{token: token}} = NotificationQualification.review(message.id)
    finish = Task.async(fn -> NotificationQualification.finish(attempt.id, :accepted) end)

    replacement =
      Task.async(fn -> NotificationQualification.replace(message.id, token, "operator") end)

    assert [{:ok, _}, result] = Task.await_many([finish, replacement])

    current =
      case result do
        {:ok, row} -> row
        {:error, :not_replaceable} -> message
      end

    assert {:ok, :delivered} = NotificationQualification.admit(current.id)
    assert Repo.get!(CorrelationCredit, current.id).spent == 1
  end

  @tag :tmp_dir
  test "a returning Immediate supporter shares the failed page's lifetime and budget", %{
    tmp_dir: dir
  } do
    {event, _, peer, message, _} = shared_stage(dir)
    assert {:ok, {_, attempt, bytes}} = NotificationQualification.admit(message.id)
    assert {:ok, _} = NotificationQualification.finish(attempt.id, :failed)
    send_sample(peer, "OK", 2, at())
    send_sample(peer, "WARN", 3, at())

    [[new_event]] =
      Repo.query!(
        """
        SELECT event_id::text FROM notification_decision_work
        WHERE kind='condition' AND jsonb_array_length(evidence->'facts'->0->'supporters')=2
        AND event_id != $1
        """,
        [Ecto.UUID.dump!(event)]
      ).rows

    assert {:ok, rows} = NotificationQualification.stage(new_event)
    page = Enum.find(rows, &(&1.destination == message.destination))
    assert page.obligation_id == message.obligation_id
    assert Repo.get!(CorrelationCredit, page.id).spent == 1
    assert {:ok, {_, _, ^bytes}} = NotificationQualification.admit(page.id)
    assert Repo.get!(CorrelationCredit, page.id).spent == 2
  end

  @tag :tmp_dir
  test "a held shared CRIT leaves independently supported WARN deliverable", %{tmp_dir: dir} do
    [warning, critical] = routed_checks(dir)
    send_sample(warning, "WARN", 1, at())
    send_sample(critical, "CRIT", 1, at())
    assert {:ok, _} = reviewed_maintenance_fixture(critical.id, 3600, "Held critical")

    [[id]] =
      Repo.query!("""
      SELECT event_id::text FROM notification_decision_work
      WHERE kind='condition' AND jsonb_array_length(evidence->'facts')=2
      """).rows

    assert {:ok, rows} = NotificationQualification.stage(id)
    assert length(rows) == 2

    for row <- rows do
      assert {:ok, {_, _, body}} = NotificationQualification.admit(row.id)
      assert %{"count" => 1, "health" => "WARN"} = Jason.decode!(body)
      refute body =~ critical.source_key
    end
  end

  defp revoke(assignment) do
    stream = Repo.get_by!(Mondek.ResultStream, assignment_id: assignment.id)

    assert {:ok, "pending"} =
             Mondek.NotificationRestrictions.deny(
               Ecto.UUID.generate(),
               "ops",
               "output:" <> stream.id,
               "operator"
             )
  end

  @tag :tmp_dir
  test "shared conditions stage the newest failure first and preserve continuing pages", %{
    tmp_dir: dir
  } do
    alias Mondek.{NotificationPolicy, NotificationProjectPreview, NotificationStagingWorker}
    [first, peer] = routed_checks(dir, "routine")
    on_exit(fn -> Mondek.NotificationTransactions.reserve(false) end)

    project =
      put_in(
        NotificationPolicy.snapshot!(1).manifest,
        ["overrides", Access.at(0), "crit"],
        "immediate"
      )

    assert {:ok, %{valid: true} = preview} =
             NotificationProjectPreview.review(%{"manifest" => project})

    assert {:ok, 2} =
             NotificationPolicy.install(project, preview.review_token, 1, "operator", live: true)

    job = fn event ->
      Repo.one!(
        from j in Oban.Job,
          where:
            j.worker == "Mondek.NotificationStagingWorker" and
              fragment("?->>'event_id' = ?", j.args, ^event)
      )
    end

    earlier = job.(shared_sample(first, "WARN", 1))
    latest = job.(shared_sample(peer, "CRIT", 1))
    assert earlier.queue == "notification_staging"
    assert latest.queue == "notification_staging_immediate"
    assert :ok = NotificationStagingWorker.perform(latest)
    # WARN is still supported for both recipients. Only ops can see CRIT.
    projected = from o in Occurrence, where: not is_nil(o.projection), order_by: o.destination
    rows = Repo.all(projected)
    assert Enum.map(rows, & &1.destination) == ~w(webhook:a webhook:b webhook:c)
    assert :ok = NotificationStagingWorker.perform(earlier)
    assert Repo.all(projected) == rows

    for row <- rows do
      assert row.projection["event"] == latest.args["event_id"]
      assert {:ok, {_, attempt, _}} = NotificationQualification.admit_routed(row.id)
      assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :accepted)
    end

    assert job.(shared_sample(first, "OK", 2)).queue == "notification_staging_immediate"
    assert job.(shared_sample(peer, "OK", 2)).queue == "notification_staging"
  end

  @tag :tmp_dir
  test "an old admission lookup cannot retire the reviewed successor job", %{tmp_dir: dir} do
    [a, b] = routed_checks(dir, "routine")

    on_exit(fn ->
      Mondek.NotificationTransactions.reserve(false)
    end)

    project = Mondek.NotificationPolicy.snapshot!(1).manifest
    assert {:ok, preview} = Mondek.NotificationProjectPreview.review(%{"manifest" => project})

    assert {:ok, 2} =
             Mondek.NotificationPolicy.install(project, preview.review_token, 1, "operator",
               live: true
             )

    send_sample(a, "WARN", 1, at())
    event = shared_sample(b, "WARN", 1)
    assert {:ok, rows} = NotificationQualification.stage(event)
    old = Enum.find(rows, &(&1.projection["recipient"] == "ops"))
    assert {:ok, {_, attempt, _}} = NotificationQualification.admit_routed(old.id)
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :failed)
    revoke(a)
    assert {:ok, :blocked} = NotificationQualification.admit_routed(old.id)
    assert {:ok, review} = NotificationQualification.review(old.id)
    assert {:ok, next} = NotificationQualification.replace(old.id, review.token, "operator")
    assert {:ok, :replaced} = NotificationQualification.admit_routed(old.id)
    assert Repo.get!(CorrelationCredit, next.id).spent == 1
    assert {:ok, {_, _, body}} = NotificationQualification.admit_routed(next.id)
    refute body =~ a.source_key
  end

  defp shared_impact_choice(dir) do
    [_, peer] = routed_checks(dir, "routine")
    on_exit(fn -> Mondek.NotificationTransactions.reserve(false) end)

    project =
      Mondek.NotificationPolicy.snapshot!(1).manifest
      |> put_in(["routes", Access.at(0), "match", "urgency"], "routine")

    {:ok, preview} = Mondek.NotificationProjectPreview.review(%{"manifest" => project})

    {:ok, 2} =
      Mondek.NotificationPolicy.install(project, preview.review_token, 1, "operator", live: true)

    omit = %{"recipient" => "ops", "destination" => "b", "disposition" => "until_change"}

    group = %{
      "id" => "shared",
      "routes" => ["page"],
      "selectable" => [],
      "alternatives" => [%{"id" => "silent", "sends" => [], "omissions" => [omit]}]
    }

    stage = fn ->
      [[event]] = Repo.query!("SELECT event_id::text FROM notification_condition_heads").rows
      Mondek.NotificationStagingWorker.stage_choices(event, [group], 0, 1)
    end

    a = %{"key" => "writes", "label" => "Writes blocked"}
    b = %{"key" => "reads", "label" => "Reads blocked"}
    send_sample(peer, "WARN", 1, at(), [a, b])
    assert {:ok, []} = stage.()
    [[id]] = Repo.query!("SELECT id FROM notification_selections").rows

    {peer, a, b, stage, id}
  end

  @tag :tmp_dir
  test "send-now reviews and reserves the warning and both shared impacts", %{tmp_dir: dir} do
    {_, _, _, _, id} = shared_impact_choice(dir)

    assert {:ok, :ok} =
             Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "silent") end)

    [[omission]] = Repo.query!("SELECT id FROM notification_omissions").rows

    assert {:ok, %{maximum: 3, review_token: token}} =
             Mondek.NotificationDecisions.review(omission, "operator")

    assert {:ok, %{status: "reserved", reserved: 3}} =
             Mondek.NotificationDecisions.apply_review(omission, token, "operator")

    assert [[3, 3]] =
             Repo.query!(
               "SELECT count(DISTINCT condition_fact_id), count(DISTINCT obligation_id) FROM occurrences WHERE destination='webhook:b' AND status='pending'"
             ).rows
  end

  for status <- [:pending, :retrying, :delivered] do
    @tag :tmp_dir
    test "losing one shared impact preserves a #{status} choice", %{tmp_dir: dir} do
      {peer, a, _, stage, id} = shared_impact_choice(dir)
      settle_impact_choice(unquote(status), stage, id)
      send_sample(peer, "WARN", 2, DateTime.add(at(), 1), [a])
      assert {:ok, _} = stage.()
      assert [[^id]] = Repo.query!("SELECT id FROM notification_selections").rows
    end
  end

  defp settle_impact_choice(:pending, _, _), do: :ok

  defp settle_impact_choice(status, stage, id) do
    assert {:ok, :ok} = Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, nil) end)
    assert {:ok, [_ | _] = pages} = stage.()

    for page <- Enum.uniq_by(pages, & &1.id) do
      assert {:ok, {_, attempt, _}} = NotificationQualification.admit(page.id)
      outcome = if status == :retrying, do: :failed, else: :accepted
      assert {:ok, _} = NotificationQualification.finish(attempt.id, outcome)
    end
  end

  @tag :tmp_dir
  test "a returning impact cannot inherit its sibling's silence", %{tmp_dir: dir} do
    {peer, a, b, stage, id} = shared_impact_choice(dir)

    assert {:ok, :ok} =
             Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "silent") end)

    send_sample(peer, "WARN", 2, DateTime.add(at(), 1), [a])
    send_sample(peer, "WARN", 3, DateTime.add(at(), 2), [a, b])
    assert {:ok, []} = stage.()

    assert [["reads"]] =
             Repo.query!(
               "SELECT f.key FROM notification_selections d JOIN condition_facts f ON d.menu->'fact_ids' ? f.id::text WHERE d.outcome IS NULL"
             ).rows
  end

  for expired <- [true, false] do
    @tag :tmp_dir
    test "a shared severity decrease keeps the same timer (expired #{expired})", %{tmp_dir: dir} do
      [_, peer] = routed_checks(dir, "routine")
      on_exit(fn -> Mondek.NotificationTransactions.reserve(false) end)

      project =
        Mondek.NotificationPolicy.snapshot!(1).manifest
        |> put_in(["routes", Access.at(0), "match", "urgency"], "routine")

      {:ok, preview} = Mondek.NotificationProjectPreview.review(%{"manifest" => project})

      {:ok, 2} =
        Mondek.NotificationPolicy.install(project, preview.review_token, 1, "operator",
          live: true
        )

      omit = %{
        "recipient" => "ops",
        "destination" => "b",
        "disposition" => "defer",
        "seconds" => 60
      }

      group = %{
        "id" => "shared",
        "routes" => ["page"],
        "selectable" => [],
        "alternatives" => [%{"id" => "later", "sends" => [], "omissions" => [omit]}]
      }

      first = shared_sample(peer, "CRIT", 1)
      assert {:ok, []} = Mondek.NotificationStagingWorker.stage_choices(first, [group], 0, 1)
      [[id]] = Repo.query!("SELECT id FROM notification_selections").rows

      assert {:ok, :ok} =
               Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "later") end)

      expire = fn ->
        [[timer]] =
          Repo.query!("UPDATE notification_omissions SET due_at=now() RETURNING id").rows

        assert {:ok, :expired} = Mondek.NotificationOmission.expire(timer)
      end

      if unquote(expired), do: expire.()
      later = shared_sample(peer, "WARN", 2)

      unless unquote(expired) do
        assert {:ok, []} = NotificationQualification.stage(later)
        expire.()
      end

      assert {:ok, [page]} = NotificationQualification.stage(later)
      assert page.projection["choice_id"] == id
      assert {:ok, {_, _, body}} = NotificationQualification.admit(page.id)
      assert Jason.decode!(body)["health"] == "WARN"
    end
  end

  for expired <- [true, false] do
    @tag :tmp_dir
    test "a shared impact returning after an unstaged gap gets a new timer (expired #{expired})",
         %{tmp_dir: dir} do
      [first, peer] = routed_checks(dir, "routine")
      on_exit(fn -> Mondek.NotificationTransactions.reserve(false) end)

      project =
        Mondek.NotificationPolicy.snapshot!(1).manifest
        |> put_in(["routes", Access.at(0), "match"], %{
          "kind" => "health",
          "urgency" => "routine",
          "source_id" => "delivery-tests",
          "check_key" => peer.source_key,
          "output_key" => "pressure",
          "impact_key" => "writes"
        })

      {:ok, preview} = Mondek.NotificationProjectPreview.review(%{"manifest" => project})

      {:ok, 2} =
        Mondek.NotificationPolicy.install(project, preview.review_token, 1, "operator",
          live: true
        )

      omit = %{
        "recipient" => "ops",
        "destination" => "b",
        "disposition" => "defer",
        "seconds" => 60
      }

      group = %{
        "id" => "shared",
        "routes" => ["page"],
        "selectable" => [],
        "alternatives" => [%{"id" => "later", "sends" => [], "omissions" => [omit]}]
      }

      stage = fn ->
        [[event]] = Repo.query!("SELECT event_id::text FROM notification_condition_heads").rows
        assert {:ok, rows} = Mondek.NotificationStagingWorker.stage_choices(event, [group], 0, 1)
        refute Enum.any?(rows, &(&1.destination == "webhook:b"))
      end

      impact = [%{"key" => "writes", "label" => "Writes blocked"}]
      send_sample(first, "WARN", 1, at())
      send_sample(peer, "CRIT", 1, at(), impact)
      stage.()
      [[id]] = Repo.query!("SELECT id FROM notification_selections").rows

      assert {:ok, :ok} =
               Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "later") end)

      [[timer, due]] = Repo.query!("SELECT id,due_at FROM notification_omissions").rows
      send_sample(peer, "WARN", 2, DateTime.add(at(), 1), impact)
      stage.()

      assert [[^timer, ^due, "waiting"]] =
               Repo.query!("SELECT id,due_at,state FROM notification_omissions").rows

      if unquote(expired) do
        Repo.query!("UPDATE notification_omissions SET due_at=now()")
        assert {:ok, :expired} = Mondek.NotificationOmission.expire(timer)
      end

      send_sample(peer, "OK", 3, DateTime.add(at(), 2))
      send_sample(peer, "WARN", 4, DateTime.add(at(), 3), impact)
      stage.()
      assert [["cancelled"]] = Repo.query!("SELECT state FROM notification_omissions").rows
      assert [[2]] = Repo.query!("SELECT count(*) FROM notification_selections").rows
    end
  end

  for retrying <- [false, true] do
    @tag :tmp_dir
    test "native escalation keeps the chosen impact obligation (retrying #{retrying})", %{
      tmp_dir: dir
    } do
      [_, peer] = routed_checks(dir, "routine")
      on_exit(fn -> Mondek.NotificationTransactions.reserve(false) end)

      project =
        Mondek.NotificationPolicy.snapshot!(1).manifest
        |> put_in(["routes", Access.at(0), "match", "urgency"], "routine")
        |> put_in(["mappings", Access.at(0), "match", "source_id"], "other")

      {:ok, preview} = Mondek.NotificationProjectPreview.review(%{"manifest" => project})

      {:ok, 2} =
        Mondek.NotificationPolicy.install(project, preview.review_token, 1, "operator",
          live: true
        )

      group = backup_group(Enum.at(project["mappings"], 2)["match"])
      impact = [%{"key" => "writes", "label" => "Writes blocked"}]
      send_sample(peer, "WARN", 1, at(), impact)
      [[event]] = Repo.query!("SELECT event_id::text FROM notification_condition_heads").rows
      assert {:ok, []} = Mondek.NotificationStagingWorker.stage_choices(event, [group], 0, 1)
      [[id]] = Repo.query!("SELECT id FROM notification_selections").rows

      assert {:ok, :ok} =
               Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, nil) end)

      assert {:ok, rows} = NotificationQualification.stage(event)
      row = Enum.find(rows, &(&1.projection["body"]["impacts"] != []))
      assert row.projection["choice_id"] == id

      if unquote(retrying) do
        assert {:ok, {_, first, _}} = NotificationQualification.admit(row.id)
        assert {:ok, :ok} = NotificationQualification.finish(first.id, :failed)
      end

      send_sample(peer, "CRIT", 2, DateTime.add(at(), 1), impact)
      assert {:ok, :busy} = NotificationQualification.admit(row.id)

      [[job]] =
        Repo.query!(
          "SELECT staging_job FROM notification_condition_heads JOIN notification_decision_work USING(event_id)"
        ).rows

      assert :ok = Mondek.NotificationStagingWorker.perform(Repo.get!(Oban.Job, job))
      assert {:ok, {next, attempt, bytes}} = NotificationQualification.admit(row.id)
      assert next.obligation_id == row.obligation_id
      assert next.condition_fact_id == row.condition_fact_id
      assert Jason.decode!(bytes)["health"] == "CRIT"
      refute next.projection["choice_id"]
      assert Repo.get!(CorrelationCredit, next.id).spent == if(unquote(retrying), do: 2, else: 1)
      assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :failed)

      assert {:ok, replay} =
               Mondek.NotificationStagingWorker.stage_choices(
                 next.projection["event"],
                 [group],
                 1,
                 1
               )

      assert [same] = Enum.filter(replay, &(&1.condition_fact_id == row.condition_fact_id))
      assert same.id == next.id
      assert {:ok, {retry, _, ^bytes}} = NotificationQualification.admit(next.id)
      assert retry.id == next.id
    end
  end

  for decision <- ["notify", nil], hold <- [:maintenance, :acknowledgement] do
    @tag :tmp_dir
    test "a chosen #{decision || "fallback"} retry keeps authorized bytes under #{hold}", %{
      tmp_dir: dir
    } do
      {_, peer, _, _, row} = chosen_pair(dir, unquote(decision))
      assert {:ok, {_, first, bytes}} = NotificationQualification.admit(row.id)
      assert Jason.decode!(bytes)["count"] == 2
      assert {:ok, :ok} = NotificationQualification.finish(first.id, :failed)
      toggle_hold(unquote(hold), peer, true)
      assert {:ok, {same, second, ^bytes}} = NotificationQualification.admit(row.id)
      assert same.id == row.id
      refute same.transport_expires_at
      assert {:ok, :ok} = NotificationQualification.finish(second.id, :failed)
      revoke(peer)
      assert {:ok, :blocked} = NotificationQualification.admit(row.id)
      assert Repo.get!(CorrelationCredit, row.id).spent == 2
    end
  end

  defp chosen_pair(dir, decision) do
    [first, peer] = routed_checks(dir, "routine")
    on_exit(fn -> Mondek.NotificationTransactions.reserve(false) end)

    project =
      Mondek.NotificationPolicy.snapshot!(1).manifest
      |> put_in(["routes", Access.at(0), "match", "urgency"], "routine")
      |> put_in(["mappings", Access.at(0), "match", "source_id"], "other")

    {:ok, preview} = Mondek.NotificationProjectPreview.review(%{"manifest" => project})

    {:ok, 2} =
      Mondek.NotificationPolicy.install(project, preview.review_token, 1, "operator", live: true)

    shared_sample(first, "WARN", 1)
    event = shared_sample(peer, "WARN", 1)

    group = backup_group(Enum.at(project["mappings"], 2)["match"])
    assert {:ok, []} = Mondek.NotificationStagingWorker.stage_choices(event, [group], 0, 1)
    [[id]] = Repo.query!("SELECT id FROM notification_selections").rows

    assert {:ok, :ok} =
             Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, decision) end)

    assert {:ok, [row]} = NotificationQualification.stage(event)
    {first, peer, event, group, row}
  end

  @tag :tmp_dir
  test "a selectable condition cycle stays open until the last contributor recovers", %{
    tmp_dir: dir
  } do
    {first, peer, event, group, row} = chosen_pair(dir, "notify")
    assert row.projection["cycle"] == event
    assert {:ok, {_, attempt, bytes}} = NotificationQualification.admit_routed(row.id)
    assert Jason.decode!(bytes)["count"] == 2
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :accepted)
    partial = shared_sample(first, "OK", 2)
    assert {:ok, [same]} = Mondek.NotificationStagingWorker.stage_choices(partial, [group], 0, 1)
    assert same.id == row.id
    terminal = shared_sample(peer, "OK", 2)
    assert {:ok, [closure]} = NotificationQualification.stage(terminal)
    assert closure.destination == "webhook:c"
    assert {:ok, {_, _, body}} = NotificationQualification.admit_routed(closure.id)
    assert Jason.decode!(body)["count"] == 2
  end

  @tag :tmp_dir
  test "an ordinary contributor joining a selectable recipient keeps its open cycle", %{
    tmp_dir: dir
  } do
    [first, peer] = routed_checks(dir, "routine")
    on_exit(fn -> Mondek.NotificationTransactions.reserve(false) end)

    project =
      Mondek.NotificationPolicy.snapshot!(1).manifest
      |> put_in(["routes", Access.at(0), "match", "urgency"], "routine")

    {:ok, preview} = Mondek.NotificationProjectPreview.review(%{"manifest" => project})

    {:ok, 2} =
      Mondek.NotificationPolicy.install(project, preview.review_token, 1, "operator", live: true)

    event = shared_sample(peer, "WARN", 1)

    group =
      backup_group(
        put_in(hd(project["mappings"]), ["match", "check_key"], peer.source_key)["match"]
      )

    assert {:ok, []} = Mondek.NotificationStagingWorker.stage_choices(event, [group], 0, 1)
    [[id]] = Repo.query!("SELECT id FROM notification_selections").rows

    assert {:ok, :ok} =
             Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "notify") end)

    assert {:ok, [row]} = NotificationQualification.stage(event)
    assert {:ok, {_, attempt, _}} = NotificationQualification.admit_routed(row.id)
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :accepted)
    latest = shared_sample(first, "WARN", 1)

    assert [[^event]] =
             Repo.query!(
               "SELECT cycles->>'limited' FROM notification_condition_heads WHERE event_id=$1",
               [Ecto.UUID.dump!(latest)]
             ).rows

    assert {:ok, rows} = NotificationQualification.stage(latest)
    assert [same] = Enum.filter(rows, &(&1.destination == "webhook:c"))
    assert same.id == row.id
  end

  defp backup_group(match) do
    grant = %{"id" => "alternate", "recipient" => "limited", "match" => match}
    omit = %{"recipient" => "ops", "destination" => "b", "disposition" => "replaced"}

    %{
      "id" => "shared",
      "routes" => ["page"],
      "selectable" => [grant],
      "alternatives" => [
        %{
          "id" => "notify",
          "sends" => [%{"recipient" => "limited", "destination" => "c", "urgency" => "routine"}],
          "omissions" => [omit]
        }
      ]
    }
  end

  for timing <- [:before_admission, :retry, :expiry] do
    @tag :tmp_dir
    test "a chosen action follows the current shared head at #{timing}", %{tmp_dir: dir} do
      [first, peer] = routed_checks(dir, "routine")
      on_exit(fn -> Mondek.NotificationTransactions.reserve(false) end)

      project =
        Mondek.NotificationPolicy.snapshot!(1).manifest
        |> put_in(["routes", Access.at(0), "match", "urgency"], "routine")

      {:ok, preview} = Mondek.NotificationProjectPreview.review(%{"manifest" => project})

      {:ok, 2} =
        Mondek.NotificationPolicy.install(project, preview.review_token, 1, "operator",
          live: true
        )

      original = shared_sample(first, "WARN", 1)
      omit = %{"recipient" => "ops", "destination" => "b", "disposition" => "replaced"}

      group = %{
        "id" => "shared",
        "routes" => ["page"],
        "selectable" => [],
        "alternatives" => [
          %{
            "id" => "notify",
            "sends" => [%{"recipient" => "ops", "destination" => "a", "urgency" => "routine"}],
            "omissions" => [omit]
          }
        ]
      }

      assert {:ok, _} = Mondek.NotificationStagingWorker.stage_choices(original, [group], 0, 1)
      [[id]] = Repo.query!("SELECT id FROM notification_selections").rows

      row =
        if unquote(timing) != :expiry do
          assert {:ok, :ok} =
                   Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "notify") end)

          assert {:ok, rows} = NotificationQualification.stage(original)
          row = Enum.find(rows, &(&1.destination == "webhook:a"))

          if unquote(timing) == :retry do
            assert {:ok, {_, attempt, _}} = NotificationQualification.admit_routed(row.id)
            assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :failed)
          end

          row
        end

      latest = shared_sample(peer, "WARN", 1)

      row =
        if unquote(timing) == :expiry do
          Repo.query!("UPDATE notification_selections SET deadline=now()")
          assert {:ok, :ok} = Mondek.NotificationDispatch.release(id, "timeout", :due)
          assert {:ok, [fallback]} = NotificationQualification.stage(original)
          assert fallback.destination == "webhook:b"
          fallback
        else
          row
        end

      assert {:ok, {current, _, bytes}} = NotificationQualification.admit_routed(row.id)
      assert current.projection["event"] == latest
      assert current.obligation_id == row.obligation_id
      assert Jason.decode!(bytes)["count"] == 2

      assert Repo.get!(CorrelationCredit, current.id).spent ==
               if(unquote(timing) == :retry, do: 2, else: 1)
    end
  end

  for retrying <- [true, false] do
    @tag :tmp_dir
    test "ending a selected WARN preserves CRIT delivery (retrying #{retrying})", %{tmp_dir: dir} do
      [crit, warn] = routed_checks(dir, "routine")
      on_exit(fn -> Mondek.NotificationTransactions.reserve(false) end)

      project =
        Mondek.NotificationPolicy.snapshot!(1).manifest
        |> put_in(["routes", Access.at(0), "match", "urgency"], "routine")

      {:ok, preview} = Mondek.NotificationProjectPreview.review(%{"manifest" => project})

      {:ok, 2} =
        Mondek.NotificationPolicy.install(project, preview.review_token, 1, "operator",
          live: true
        )

      send_sample(warn, "WARN", 1, at())
      event = shared_sample(crit, "CRIT", 1)
      omit = %{"recipient" => "ops", "destination" => "b", "disposition" => "until_change"}

      group = %{
        "id" => "shared",
        "routes" => ["page"],
        "selectable" => [],
        "alternatives" => [%{"id" => "silent", "sends" => [], "omissions" => [omit]}]
      }

      assert {:ok, [_]} = Mondek.NotificationStagingWorker.stage_choices(event, [group], 0, 1)
      [[id]] = Repo.query!("SELECT id FROM notification_selections").rows

      assert {:ok, :ok} =
               Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, nil) end)

      assert {:ok, rows} = NotificationQualification.stage(event)

      pages =
        for o <- rows,
            o.destination == "webhook:b",
            into: %{},
            do: {Repo.get!(ConditionFact, o.condition_fact_id).key, o}

      assert %{"WARN" => warning, "CRIT" => critical} = pages

      if unquote(retrying) do
        assert {:ok, {_, attempt, _}} = NotificationQualification.admit_routed(critical.id)
        assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :failed)
      end

      send_sample(warn, "OK", 2, DateTime.add(at(), 1))
      assert {:ok, :blocked} = NotificationQualification.admit_routed(warning.id)
      assert {:ok, {_, _, _}} = NotificationQualification.admit_routed(critical.id)
    end
  end

  @tag :tmp_dir
  test "a recipient returning to an open condition reuses the choice with a new obligation", %{
    tmp_dir: dir
  } do
    [first, peer] = routed_checks(dir, "routine")
    on_exit(fn -> Mondek.NotificationTransactions.reserve(false) end)

    route = %{
      "id" => "limited-page",
      "recipient" => "limited",
      "match" => %{"kind" => "health", "urgency" => "routine"},
      "priority" => 1,
      "destinations" => ["c"]
    }

    project =
      Mondek.NotificationPolicy.snapshot!(1).manifest |> Map.update!("routes", &[route | &1])

    {:ok, preview} = Mondek.NotificationProjectPreview.review(%{"manifest" => project})

    {:ok, 2} =
      Mondek.NotificationPolicy.install(project, preview.review_token, 1, "operator", live: true)

    omit = %{"recipient" => "limited", "destination" => "c", "disposition" => "until_change"}

    group = %{
      "id" => "shared",
      "routes" => ["limited-page"],
      "selectable" => [],
      "alternatives" => [%{"id" => "silent", "sends" => [], "omissions" => [omit]}]
    }

    stage = fn event -> Mondek.NotificationStagingWorker.stage_choices(event, [group], 0, 1) end
    send_sample(peer, "WARN", 1, at())
    event = shared_sample(first, "WARN", 1)
    assert {:ok, _} = stage.(event)
    [[id]] = Repo.query!("SELECT id FROM notification_selections").rows
    assert {:ok, :ok} = Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, nil) end)
    assert {:ok, rows} = stage.(event)
    original = Enum.find(rows, &(&1.destination == "webhook:c"))
    assert {:ok, {_, attempt, _}} = NotificationQualification.admit_routed(original.id)
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :accepted)
    ended = shared_sample(first, "OK", 2)
    assert {:ok, _} = NotificationQualification.stage(ended)
    returned = shared_sample(first, "WARN", 3)
    assert {:ok, rows} = stage.(returned)
    [next] = Enum.filter(rows, &(&1.destination == "webhook:c" and &1.kind == "firing"))
    refute next.projection["cycle"] == original.projection["cycle"]
    refute next.id == original.id

    assert [[^id, 2]] =
             Repo.query!(
               "SELECT selection_id,count(*) FROM notification_choice_obligations GROUP BY selection_id"
             ).rows
  end

  for timing <- [
        :queued,
        :in_flight,
        :changed,
        :queued_unstaged,
        :in_flight_unstaged,
        :covered_warn
      ] do
    @tag :tmp_dir
    @tag timing: timing
    test "provider checks the latest claimed condition event #{timing}", %{
      tmp_dir: dir,
      timing: timing
    } do
      [first, peer] = routed_checks(dir, "routine")
      on_exit(fn -> Mondek.NotificationTransactions.reserve(false) end)

      project =
        Mondek.NotificationPolicy.snapshot!(1).manifest
        |> put_in(["routes", Access.at(0), "match", "urgency"], "routine")

      {:ok, preview} = Mondek.NotificationProjectPreview.review(%{"manifest" => project})

      {:ok, 2} =
        Mondek.NotificationPolicy.install(project, preview.review_token, 1, "operator",
          live: true
        )

      omit = %{"recipient" => "ops", "destination" => "b", "disposition" => "until_change"}

      group = %{
        "id" => "shared",
        "routes" => ["page"],
        "selectable" => [],
        "alternatives" => [%{"id" => "silent", "sends" => [], "omissions" => [omit]}]
      }

      stage = fn event -> Mondek.NotificationStagingWorker.stage_choices(event, [group], 0, 1) end
      event = shared_sample(first, if(timing == :covered_warn, do: "CRIT", else: "WARN"), 1)
      assert {:ok, _} = stage.(event)

      c =
        Mondek.ChoiceFixture.provider(event, [group], %{{"ops", "b", "routine"} => "notify_owner"})

      join = fn ->
        next = shared_sample(peer, if(timing == :changed, do: "CRIT", else: "WARN"), 1)

        unless timing in [:queued_unstaged, :in_flight_unstaged, :covered_warn],
          do: assert({:ok, _} = stage.(next))

        next
      end

      queued = if timing in [:queued, :queued_unstaged], do: join.()
      task = Task.async(fn -> Mondek.NotificationDispatch.run(c.id, c.source) end)
      assert_receive {:request, pid, _, _}, 1000
      current = queued || join.()
      send(pid, {:reply, 1})
      Task.await(task)

      [[result]] =
        Repo.query!("SELECT outcome FROM notification_selections WHERE id=$1", [c.id]).rows

      if timing == :changed do
        refute result == "silent"
      else
        assert result == "silent"
        assert {:ok, rows} = NotificationQualification.stage(current)
        refute Enum.any?(rows, &(&1.destination == "webhook:b"))
        assert [[1]] = Repo.query!("SELECT count(*) FROM notification_selections").rows
      end

      refute_receive {:request, _, _, _}
    end
  end

  @tag :tmp_dir
  test "an older condition claim cannot keep a transferred warning pending", %{tmp_dir: dir} do
    [first, peer] = routed_checks(dir, "routine")
    on_exit(fn -> Mondek.NotificationTransactions.reserve(false) end)

    project =
      Mondek.NotificationPolicy.snapshot!(1).manifest
      |> put_in(["routes", Access.at(0), "match", "urgency"], "routine")

    {:ok, preview} = Mondek.NotificationProjectPreview.review(%{"manifest" => project})

    {:ok, 2} =
      Mondek.NotificationPolicy.install(project, preview.review_token, 1, "operator", live: true)

    earlier = shared_sample(first, "WARN", 1)
    latest = shared_sample(peer, "WARN", 1)

    [[episode]] =
      Repo.query!("SELECT owner_id::text FROM notification_condition_heads WHERE event_id=$1", [
        Ecto.UUID.dump!(latest)
      ]).rows

    reserve = fn event, severity ->
      set = %{
        identity: {2, :condition, episode, [event]},
        levels: %{"disk" => %{"severity" => severity, "impact_key" => "disk"}}
      }

      menu = %{
        fact_ids: ["disk"],
        fallback: [%{recipient: "ops", destination: "b"}],
        alternatives: [%{id: "silent"}]
      }

      Mondek.NotificationSelection.reserve!(
        set,
        menu,
        "shared",
        0,
        1,
        Mondek.NotificationScheduler.now(),
        2000
      )
    end

    Repo.transaction(fn ->
      warning = reserve.(earlier, "WARN")
      assert warning == reserve.(latest, "WARN")
      refute warning == reserve.(latest, "CRIT")

      assert [["superseded"]] =
               Repo.query!("SELECT outcome FROM notification_selections WHERE id=$1", [warning]).rows
    end)
  end

  defp shared_stage(dir) do
    [first, peer] = routed_checks(dir)
    send_sample(first, "WARN", 1, at())
    send_sample(peer, "WARN", 1, at())

    [[event]] =
      Repo.query!("""
      SELECT event_id::text FROM notification_decision_work
      WHERE kind='condition' AND jsonb_array_length(evidence->'facts'->0->'supporters')=2
      """).rows

    assert {:ok, rows} = NotificationQualification.stage(event)
    assert [ops, limited] = Enum.sort_by(rows, & &1.destination)
    assert ops.destination == "webhook:b"
    assert limited.destination == "webhook:c"
    {event, first, peer, ops, limited}
  end

  defp routed_checks(dir, peer_urgency \\ "immediate") do
    alias Mondek.{
      NotificationPolicy,
      NotificationPolicyFixture,
      NotificationProjectPreview
    }

    Mondek.NotificationFanout.configure(dir)
    NotificationPolicyFixture.reset!()
    on_exit(&NotificationPolicyFixture.reset!/0)
    [first, peer] = install(check_specs())
    runner = control()["installation_id"]

    project = %{
      "version" => 1,
      "operator" => %{"recipient" => "ops", "destination" => "a"},
      "recipients" => [
        %{"id" => "limited", "destinations" => ["c"], "fallback" => "c"},
        %{"id" => "ops", "destinations" => ~w(a b), "fallback" => "a", "interrupting" => ["b"]}
      ],
      "defaults" => %{"warn" => "routine", "crit" => "routine"},
      "overrides" => [
        %{
          "priority" => 1,
          "id" => "page-peer",
          "source_id" => "delivery-tests",
          "check_key" => peer.source_key,
          "warn" => peer_urgency
        }
      ],
      "mappings" => [
        %{
          "id" => "first-only",
          "recipient" => "limited",
          "match" => %{
            "kind" => "health",
            "runner_id" => runner,
            "source_id" => "delivery-tests",
            "check_key" => first.source_key
          }
        },
        %{
          "id" => "health",
          "recipient" => "ops",
          "match" => %{
            "kind" => "health",
            "runner_id" => runner,
            "source_id" => "controller-fixture-source"
          }
        },
        %{
          "id" => "delivery",
          "recipient" => "ops",
          "match" => %{"kind" => "health", "runner_id" => runner, "source_id" => "delivery-tests"}
        },
        %{
          "id" => "runner",
          "recipient" => "ops",
          "match" => %{"kind" => "runner", "runner_id" => runner}
        }
      ],
      "routes" => [
        %{
          "id" => "page",
          "priority" => 1,
          "recipient" => "ops",
          "match" => %{"kind" => "health", "urgency" => "immediate"},
          "destinations" => ["b"]
        }
      ]
    }

    assert {:ok, %{valid: true} = preview} =
             NotificationProjectPreview.review(%{"manifest" => project})

    assert {:ok, 1} = NotificationPolicy.install(project, preview.review_token, 0, "operator")
    [first, peer]
  end

  defp fire_pair do
    rows = install(check_specs())
    [warning, critical] = rows
    send_sample(warning, "WARN", 1, at())
    send_sample(critical, "CRIT", 1, at())
    {rows, Repo.one!(ConditionIncident)}
  end

  defp check_specs do
    declaration = %{"namespace" => "delivery", "key" => "storage", "label" => "Storage pressure"}

    for {key, kind} <- [{"volume", "volume"}, {"search", "service"}] do
      %{
        "key" => key,
        "label" => key,
        "definition_revision" => String.duplicate("b", 64),
        "environment" => "production",
        "params_owner" => "source",
        "parameter_schema" => %{"fields" => %{}},
        "params" => %{},
        "interval_seconds" => 3,
        "timeout_seconds" => 2,
        "freshness_seconds" => 12,
        "outputs" => [
          %{
            "key" => "pressure",
            "label" => key,
            "target" => %{"kind" => kind, "key" => key, "label" => key},
            "condition" => declaration
          }
        ]
      }
    end
  end

  defp install(checks) do
    assert {:ok, _} =
             Monitoring.inventory(
               Map.merge(control(), %{
                 "runner_label" => "Delivery observer",
                 "source_id" => "delivery-tests",
                 "source_revision" => String.duplicate("a", 64),
                 "inventory_revision" => 1,
                 "complete" => true,
                 "checks" => checks
               }),
               at()
             )

    rows =
      Repo.all(
        from a in Assignment, where: a.source_id == "delivery-tests", order_by: a.source_key
      )

    assert {:ok, _} = connect(%{"prepared" => Map.new(rows, &{&1.id, 1})})
    rows
  end

  defp multi_sample(a, healths, sequence),
    do:
      measurement("OK", sequence, %{
        "assignment_id" => a.id,
        "generation" => 1,
        "started_at" => Monitoring.iso(at()),
        "evaluated_at" => Monitoring.iso(at()),
        "results" =>
          Enum.map(healths, fn {key, health} ->
            %{
              "key" => key,
              "health" => health,
              "summary" => "Observed storage",
              "source_at" => Monitoring.iso(at())
            }
          end)
      })

  defp send_sample(a, health, sequence, time, impacts \\ []) do
    sample =
      measurement(health, sequence, %{
        "assignment_id" => a.id,
        "generation" => 1,
        "started_at" => Monitoring.iso(time),
        "evaluated_at" => Monitoring.iso(time),
        "results" => [
          %{
            "key" => "pressure",
            "health" => health,
            "summary" => "Observed storage",
            "source_at" => Monitoring.iso(time)
          }
        ]
      })

    sample =
      if impacts == [],
        do: sample,
        else: put_in(sample, ["results", Access.at(0), "impacts"], impacts)

    assert disposition(ingest(sample, time)) == "current"
  end

  defp occurrence(severity, group_id \\ nil) do
    query =
      from o in Occurrence,
        join: f in ConditionFact,
        on: f.id == o.condition_fact_id,
        where: f.kind == "severity" and f.key == ^severity

    query =
      if group_id, do: from(o in query, where: o.condition_incident_id == ^group_id), else: query

    Repo.one!(query)
  end

  defp job(occurrence),
    do:
      Repo.one!(
        from j in Oban.Job,
          where: fragment("?->>'occurrence_id'", j.args) == ^occurrence.id,
          order_by: [desc: j.id],
          limit: 1
      )

  defp ack(group, mode \\ "until_incident_ends"),
    do: %{
      "mode" => mode,
      "revision" => group.acknowledgement_revision,
      "attention_revision" => group.attention_revision
    }
end
