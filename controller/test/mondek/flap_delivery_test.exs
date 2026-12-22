# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.FlapDeliveryTest do
  use Mondek.DataCase, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint MondekWeb.Endpoint
  alias Mondek.{FlappingPolicy, NotificationWorker, ResultStream}

  setup do
    pid =
      start_supervised!(
        {Bandit,
         plug: {Mondek.TestWebhook, [owner: self(), status: 204]}, port: 0, ip: {127, 0, 0, 1}}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    previous = Application.fetch_env!(:mondek, :webhook_url)
    Application.put_env(:mondek, :webhook_url, "http://127.0.0.1:#{port}/webhook")
    on_exit(fn -> Application.put_env(:mondek, :webhook_url, previous) end)
    connect()
    :ok
  end

  defp sample(health, second, impacts \\ []) do
    now = upload(health, second, impacts)
    Repo.one(from o in Occurrence, where: o.inserted_at == ^now and not is_nil(o.incident_id))
  end

  defp upload(health, second, impacts) do
    now = DateTime.add(at(), second, :second)
    time = Monitoring.iso(now)

    r =
      measurement(health, second + 1, %{"evaluated_at" => time, "started_at" => time})
      |> put_in(["results", Access.at(0), "source_at"], time)

    r = if impacts == [], do: r, else: put_in(r, ["results", Access.at(0), "impacts"], impacts)
    assert disposition(ingest(r, now)) == "current"
    now
  end

  defp deliver(o) do
    job = Repo.one!(from j in Oban.Job, where: fragment("?->>'occurrence_id'", j.args) == ^o.id)
    assert :ok = NotificationWorker.perform(job)
    assert_receive {:webhook, payload, true}
    assert payload == o.payload
    payload
  end

  defp suppressed(o) do
    assert o.status == "suppressed"
    assert o.payload["flapping"]["suppressed"]

    refute Repo.exists?(
             from j in Oban.Job, where: fragment("?->>'occurrence_id'", j.args) == ^o.id
           )
  end

  defp start_flapping do
    for {h, t} <- Enum.with_index(~w(WARN OK WARN OK)) do
      deliver(sample(h, t))
    end

    sample("WARN", 4)
  end

  defp receivers(dir) do
    pid =
      start_supervised!(
        {Bandit, plug: {Mondek.NotificationFanout, self()}, port: 0, ip: {127, 0, 0, 1}},
        id: :fanout
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    Mondek.NotificationFanout.configure(dir, "http://127.0.0.1:#{port}")
  end

  defp notices(health, second) do
    now = upload(health, second, [])

    Repo.all(
      from o in Occurrence,
        where: o.inserted_at == ^now and not is_nil(o.incident_id),
        order_by: o.destination
    )
  end

  defp send_to(o) do
    job = Repo.one!(from j in Oban.Job, where: fragment("?->>'occurrence_id'", j.args) == ^o.id)
    result = NotificationWorker.perform(job)
    id = o.id
    path = "/" <> String.replace_prefix(o.destination, "webhook:", "")
    assert_receive {:received, ^path, ^id}
    result
  end

  @tag :tmp_dir
  test "a temporary recovery counts only receivers owed a message", %{tmp_dir: dir} do
    receivers(dir)
    :ok = FlappingPolicy.save("observe", 0)
    for {h, t} <- Enum.with_index(~w(WARN OK WARN OK)), do: notices(h, t)
    [a, _b] = notices("WARN", 4)
    assert :ok = send_to(a)
    [recovery] = notices("OK", 5)
    assert :ok = send_to(recovery)

    now = DateTime.add(at(), 5)
    [event] = Mondek.NotificationEventInspection.for_occurrences([recovery.id], now)[recovery.id]
    [row] = Monitoring.inspect_occurrences([recovery], now)
    assert row["delivery_events"] == [Map.delete(event, "destinations")]
    assert event["total"] == 1
    assert event["summary"] == "1 of 1 delivered · 1 skipped"

    assert [
             %{"id" => "a", "status" => "delivered"},
             %{"id" => "b", "status" => "skipped", "messages" => []}
           ] = event["destinations"]
  end

  @tag :tmp_dir
  test "acceptance, eligibility preview, retries and final stability belong to each receiver", %{
    tmp_dir: dir
  } do
    receivers(dir)
    for {h, t} <- Enum.with_index(~w(WARN OK WARN OK)), do: notices(h, t)
    [a, b] = notices("WARN", 4)
    assert :ok = send_to(a)
    assert {:error, _} = send_to(b)
    assert Repo.reload!(b).status == "retrying"
    assert Repo.reload!(a).status == "delivered"
    [recovered_a, recovered_b] = notices("OK", 5)
    suppressed(recovered_a)
    assert recovered_b.payload["flapping"]["event"] == "started"

    [repeat_a, repeat_b] = notices("WARN", 6)
    suppressed(repeat_a)
    assert repeat_b.status == "pending"
    stream_id = a.payload["stream_id"]
    inspection = Monitoring.stream_inspection(stream_id, at())
    [first, second] = Mondek.NotificationBehavior.for_result(inspection, at()).recipients
    assert first.label =~ "Receiver a"
    assert first.accepted.id == a.id
    assert first.latest.id == repeat_a.id
    assert second.label =~ "Receiver b"
    refute second.accepted
    assert second.latest.id == repeat_b.id

    [crit_a, crit_b] = notices("CRIT", 7)
    assert :ok = send_to(crit_a)
    assert {:error, _} = send_to(crit_b)
    Mondek.NotificationFanout.select(["c"])
    notices("OK", 8)
    assert [] == notices("OK", 3700)

    assert [
             %{destination: "webhook:a", kind: "flapping_ended"},
             %{destination: "webhook:b", kind: "flapping_ended"}
           ] = notices("OK", 3701)
  end

  @tag :tmp_dir
  test "a sibling without a failure attempt records suppression but earns no recovery", %{
    tmp_dir: dir
  } do
    receivers(dir)
    for {h, t} <- Enum.with_index(~w(WARN OK WARN OK)), do: notices(h, t)
    Mondek.NotificationFanout.select(["a"])
    [a] = notices("WARN", 4)
    assert :ok = send_to(a)
    [_] = notices("OK", 5)
    Mondek.NotificationFanout.select(~w(a b))
    [critical_a, _] = notices("CRIT", 6)
    assert :ok = send_to(critical_a)
    [temporary, unattempted] = notices("OK", 7)
    assert temporary.kind == "flapping_recovery"
    suppressed(unattempted)
    assert [] == notices("OK", 3700)
    assert [%{destination: "webhook:a", kind: "flapping_ended"}] = notices("OK", 3701)
  end

  test "a suppressed recovery ends the original recipient's cycle after a destination change" do
    first = start_flapping()
    deliver(first)
    Application.put_env(:mondek, :webhook_url, first.destination <> "/next")
    recovery = sample("OK", 5)
    suppressed(recovery)
    assert recovery.destination == first.destination
    assert Mondek.NotificationOwnership.recoveries(first.incident_id, :current_cycle) == []

    assert [%{destination: address}] =
             Mondek.NotificationOwnership.recoveries(first.incident_id, :unresolved)

    assert address == first.destination
  end

  test "a replacement recipient cannot inherit coverage and both original attempts own recovery" do
    first = start_flapping()
    deliver(first)
    suppressed(sample("OK", 5))
    second_url = first.destination <> "/second"
    Application.put_env(:mondek, :webhook_url, second_url)
    second = sample("WARN", 6)
    assert second.status == "pending"
    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(second.id, DateTime.add(at(), 6))
    suppressed(sample("OK", 7))
    assert sample("WARN", 8).status == "pending"
    suppressed(sample("OK", 9))
    Application.put_env(:mondek, :webhook_url, first.destination)
    suppressed(sample("WARN", 10))
    suppressed(sample("OK", 11))
    Application.put_env(:mondek, :webhook_url, first.destination <> "/third")

    for t <- 3700..3712 do
      time = Monitoring.iso(DateTime.add(at(), t))

      r =
        measurement("OK", t + 1, %{"evaluated_at" => time, "started_at" => time})
        |> put_in(["results", Access.at(0), "source_at"], time)

      assert disposition(ingest(r, DateTime.add(at(), t))) == "current"
    end

    ends = Repo.all(from o in Occurrence, where: o.kind == "flapping_ended")
    assert length(ends) == 2

    assert Map.new(ends, &{&1.destination, &1.payload["flapping"]["suppressed_count"]}) ==
             %{first.destination => 3, second_url => 2}
  end

  test "legacy pending state follows its only known endpoint and never the replacement" do
    first = start_flapping()
    stream = Repo.get!(ResultStream, first.payload["stream_id"])

    legacy =
      Map.merge(Map.drop(stream.flap_delivery, ["recipients"]), %{
        "pending_start" => first.incident_id,
        "pending_revision" => first.attention_revision,
        "suppressed" => 2
      })

    Monitoring.change(stream, %{flap_delivery: legacy})
    assert Mondek.FlapDelivery.coverage(legacy)["suppressed"] == 2
    Application.put_env(:mondek, :webhook_url, first.destination <> "/other")
    assert Mondek.FlapDelivery.coverage(legacy) == %{}
    assert sample("CRIT", 5).payload["flapping"]["event"] == "active"
    Application.put_env(:mondek, :webhook_url, first.destination)
    assert sample("WARN", 6).payload["flapping"]["event"] == "started"
    assert Mondek.FlapDelivery.coverage(legacy) == %{}
  end

  test "a pending start and its late acceptance stay with the original recipient" do
    first = start_flapping()
    Application.put_env(:mondek, :webhook_url, first.destination <> "/other")
    second = sample("CRIT", 5)
    assert second.payload["flapping"]["event"] == "active"
    Mondek.FlapDelivery.accepted!(first)

    assert Mondek.FlapDelivery.coverage(
             Repo.get!(ResultStream, first.payload["stream_id"]).flap_delivery
           ) == %{}

    deliver(second)
    suppressed(sample("OK", 6))
    suppressed(sample("CRIT", 7))
  end

  test "each recipient must accept new impact and late receipts cannot erase it" do
    first = start_flapping()
    deliver(first)
    impacts = [%{"key" => "writes", "label" => "Writes blocked"}]
    second = first.destination <> "/second"
    Application.put_env(:mondek, :webhook_url, second)
    deliver(sample("WARN", 5, impacts))
    now = upload("OK", 6, [])

    recoveries =
      Repo.all(from o in Occurrence, where: o.inserted_at == ^now and not is_nil(o.incident_id))

    assert length(recoveries) == 2
    Enum.each(recoveries, &suppressed/1)
    Application.put_env(:mondek, :webhook_url, first.destination)
    deliver(sample("WARN", 7, impacts))
    Mondek.FlapDelivery.accepted!(first)
    suppressed(sample("OK", 8))
    suppressed(sample("WARN", 9, impacts))
    Application.put_env(:mondek, :webhook_url, first.destination <> "/third")
    for t <- 3700..3710, do: upload("WARN", t, impacts)
    ends = Repo.all(from o in Occurrence, where: o.kind == "flapping_ended")
    assert length(ends) == 3

    assert Map.new(ends, &{&1.destination, &1.payload["flapping"]["suppressed_count"]}) ==
             %{first.destination => 3, second => 1, (first.destination <> "/third") => 0}
  end

  test "a healthy start on an older incident retains ownership through pruning" do
    start_flapping()
    healthy = sample("OK", 5)
    deliver(healthy)
    incident = Repo.get!(Incident, healthy.incident_id)

    Monitoring.change(incident, %{
      status: "closed",
      closure_reason: "measured_recovery",
      closed_at: DateTime.add(at(), 5),
      closing_observation_id: incident.latest_observation_id
    })

    Application.put_env(:mondek, :webhook_url, healthy.destination <> "/second")
    second = sample("WARN", 6)
    deliver(second)
    Repo.delete_all(Oban.Job)
    future = 40 * 86_400
    assert {:ok, _} = Mondek.RetentionSweeper.sweep(DateTime.add(at(), future))
    assert Repo.get(Incident, healthy.incident_id)
    for t <- future..(future + 2), do: upload("WARN", t, [])

    ends =
      Repo.all(from o in Occurrence, where: o.kind == "flapping_ended", select: o.destination)

    assert Enum.sort(ends) == Enum.sort([healthy.destination, second.destination])
  end

  test "a recovery keeps the attempted destination across a configuration edit" do
    original = sample("CRIT", 0)
    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(original.id, at())
    Application.put_env(:mondek, :webhook_url, original.destination <> "/other")
    resolved = sample("OK", 1)
    assert resolved.destination == original.destination
    assert deliver(resolved)["kind"] == "resolved"
  end

  test "bounded detail preserves the acknowledgement, accepted peak and outstanding recovery" do
    start = start_flapping()
    deliver(start)
    acknowledge(start.incident_id)

    rows =
      for t <- 5..74 do
        o = sample(if(rem(t, 2) == 1, do: "OK", else: "WARN"), t)
        suppressed(o)
        o
      end

    incident = Repo.get!(Incident, start.incident_id)
    stream_id = incident.stream_id
    now = DateTime.add(at(), 74)

    # A busy owner is skipped, including when a delivery holds the lock.
    Repo.transaction(fn ->
      Monitoring.lock_assignment(incident.assignment_id)

      assert {:ok, 0} =
               Task.async(fn -> Repo.transaction(fn -> Mondek.FlapHistory.prune!(100) end) end)
               |> Task.await()
    end)

    assert {:ok, %{deleted: %{flap_suppressions: 2}, more?: true}} =
             Mondek.RetentionSweeper.sweep(now, 2)

    assert {:ok, %{deleted: %{flap_suppressions: 4}}} = Mondek.RetentionSweeper.sweep(now)
    assert {:ok, %{deleted: %{flap_suppressions: 0}}} = Mondek.RetentionSweeper.sweep(now)
    assert Mondek.FlapHistory.omitted(stream_id) == 6
    assert {:ok, _} = Mondek.RetentionSweeper.sweep(DateTime.add(now, 10 * 86_400))
    refute Repo.get(Observation, hd(rows).payload["observation_id"])
    assert Repo.get!(Observation, incident.opening_observation_id)
    assert Repo.get!(Incident, incident.id) == incident
    assert Repo.get!(Occurrence, start.id).status == "delivered"
    assert Repo.get!(Observation, incident.latest_failure_observation_id)

    assert Enum.map(Enum.drop(rows, 6), & &1.id) ==
             Repo.all(
               from o in Occurrence,
                 where: o.status == "suppressed",
                 order_by: o.attention_revision,
                 select: o.id
             )

    for path <- ["/results/#{stream_id}", "/results/#{stream_id}/full"] do
      {:ok, view, _} = live(build_conn(), path)

      for selector <- ["[data-result-timeline]", "[data-result-notifications]"] do
        assert has_element?(view, selector, "6 older flapping suppressions")
      end
    end

    suppressed(sample("OK", 75))
    :ok = FlappingPolicy.save("observe", 0)
    for t <- 3700..3708, do: refute(sample("OK", t))
    assert deliver(sample("OK", 3709))["kind"] == "resolved"
    assert Repo.get!(Incident, incident.id).status == "closed"
    Repo.update_all(Oban.Job, set: [state: "completed", completed_at: now])
    assert {:ok, _} = Mondek.RetentionSweeper.sweep(DateTime.add(now, 40 * 86_400))
    refute Repo.get(Incident, incident.id)
    assert Mondek.FlapHistory.omitted(stream_id) == 0
  end

  test "concurrent ingestion and delivery preserve the attempt while retention catches up" do
    deliver(start_flapping())
    for t <- 5..70, do: suppressed(sample(if(rem(t, 2) == 1, do: "OK", else: "WARN"), t))
    escalation = sample("CRIT", 71)
    credit = Repo.get!(Mondek.CorrelationCredit, escalation.id)
    parent = self()

    tasks =
      for operation <- [
            fn -> Repo.transaction(fn -> Mondek.FlapHistory.prune!(100) end) end,
            fn -> NotificationWorker.begin_attempt(escalation.id, DateTime.add(at(), 72)) end,
            fn -> sample("CRIT", 72) end
          ] do
        Task.async(fn ->
          send(parent, :ready)

          receive do
            :go -> operation.()
          end
        end)
      end

    for _ <- tasks, do: assert_receive(:ready, 1000)
    for t <- tasks, do: send(t.pid, :go)
    assert [{:ok, pruned}, {:ok, {_, attempt}}, nil] = Task.await_many(tasks)
    assert {:ok, remaining} = Repo.transaction(fn -> Mondek.FlapHistory.prune!(100) end)
    assert pruned + remaining == 2
    assert Repo.get!(Attempt, attempt.id).status == "started"
    assert Repo.get!(Occurrence, escalation.id).status == "delivering"
    assert Repo.get!(Mondek.CorrelationCredit, escalation.id).limit == credit.limit
  end

  test "accepted severity survives recovery, escalates once and reports stable failure" do
    start = start_flapping()
    assert %{"kind" => "firing", "flapping" => %{"event" => "started"}} = deliver(start)
    suppressed(sample("OK", 5))
    suppressed(sample("WARN", 6))
    assert %{"kind" => "update", "health" => "CRIT"} = deliver(sample("CRIT", 7))
    suppressed(sample("OK", 8))
    suppressed(sample("CRIT", 9))
    assert Repo.aggregate(Incident, :count) == 3
    assert Repo.get_by!(Incident, status: "open").id == start.incident_id
    assert is_nil(sample("CRIT", 3700))
    for t <- 3701..3708, do: assert(is_nil(sample("CRIT", t)))

    final =
      sample("CRIT", 3709)

    assert %{"flapping" => %{"event" => "ended", "health" => "CRIT", "suppressed_count" => 4}} =
             deliver(final)

    assert %{"kind" => "resolved"} = deliver(sample("OK", 3710))
  end

  test "a second episode on the same incident cannot inherit the first Critical peak" do
    deliver(start_flapping())
    deliver(sample("CRIT", 5))
    suppressed(sample("WARN", 6))
    refute sample("WARN", 3700)
    assert %{"flapping" => %{"event" => "ended"}} = deliver(sample("WARN", 3701))
    for t <- 3702..3705, do: refute(sample("WARN", t))
    sample("CRIT", 3706)
    sample("WARN", 3707)
    sample("CRIT", 3708)
    assert %{"flapping" => %{"event" => "started"}} = deliver(sample("WARN", 3709))
    suppressed(sample("OK", 3710))
    assert %{"health" => "CRIT"} = deliver(sample("CRIT", 3711))
  end

  test "stable healthy notification closes the retained incident" do
    deliver(start_flapping())
    suppressed(sample("OK", 5))
    assert is_nil(sample("OK", 3700))
    final = sample("OK", 3701)
    assert %{"flapping" => %{"event" => "ended", "health" => "OK"}} = deliver(final)
    assert is_nil(sample("OK", 3702))
    refute Repo.get_by!(ResultStream, result_key: "capacity").flapping["active"]
  end

  test "an upload that recovers before dispatch replaces an obsolete start once" do
    reports =
      for {health, sequence} <-
            Enum.with_index(~w(WARN CRIT WARN CRIT WARN WARN WARN WARN WARN WARN OK), 1) do
        time = Monitoring.iso(DateTime.add(at(), sequence - 11))

        measurement(health, sequence, %{"evaluated_at" => time, "started_at" => time})
        |> put_in(["results", Access.at(0), "source_at"], time)
      end

    assert {:ok, _} = Monitoring.ingest(envelope(reports), at())

    pending =
      Repo.one!(from o in Occurrence, where: o.status == "pending" and not is_nil(o.incident_id))

    assert %{"flapping" => %{"event" => "started", "health" => "OK"}} = deliver(pending)
    assert {:ok, _} = Monitoring.ingest(envelope(reports), at())
    assert Repo.aggregate(Attempt, :count) == 1
  end

  test "delayed end cannot announce OK after another failure" do
    deliver(start_flapping())
    suppressed(sample("OK", 5))
    sample("OK", 3700)
    final = sample("OK", 3701)
    assert sample("CRIT", 3702).kind == "firing"

    assert {:ok, :superseded} =
             NotificationWorker.begin_attempt(final.id, DateTime.add(at(), 3702))
  end

  test "an older attempted incident owns the final notice across legacy closed incidents" do
    first = start_flapping()
    deliver(first)
    close_legacy(sample("OK", 5), 5)
    suppressed(sample("WARN", 6))
    last = sample("OK", 7)
    close_legacy(last, 7)
    refute last.incident_id == first.incident_id

    Application.put_env(:mondek, :webhook_url, first.destination <> "/replacement")
    :ok = FlappingPolicy.save("observe", 0)
    Repo.delete_all(Oban.Job)
    future = 40 * 86_400
    assert {:ok, _} = Mondek.RetentionSweeper.sweep(DateTime.add(at(), future))
    assert Repo.get!(Incident, first.incident_id).status == "closed"
    refute sample("OK", future)
    final = sample("OK", future + 1)
    assert final.incident_id == last.incident_id
    assert final.destination == first.destination
    assert deliver(final)["kind"] == "flapping_ended"
  end

  # Reproduce the pre-continuity shape without changing published migrations.
  defp close_legacy(notice, second) do
    incident = Repo.get!(Incident, notice.incident_id)

    Monitoring.change(incident, %{
      status: "closed",
      closure_reason: "measured_recovery",
      closed_at: DateTime.add(at(), second),
      closing_observation_id: incident.latest_observation_id
    })

    Repo.delete!(notice)

    attrs =
      Map.take(notice, [
        :id,
        :incident_id,
        :attention_revision,
        :status,
        :suppression,
        :destination,
        :inserted_at
      ])

    Repo.insert!(
      struct!(
        Occurrence,
        Map.merge(attrs, %{kind: "resolved", payload: Map.put(notice.payload, "kind", "resolved")})
      )
    )
  end

  test "retention keeps the last owner until fresh evidence settles the episode" do
    deliver(start_flapping())
    closed = sample("OK", 5)
    Repo.delete_all(Oban.Job)
    future = 40 * 86_400
    assert {:ok, _} = Mondek.Sweeper.sweep(DateTime.add(at(), future))
    assert Repo.get(Incident, closed.incident_id)
    sample("OK", future)
    assert sample("OK", future + 1).kind == "flapping_ended"
  end

  test "a start follows a new revision when the entire cycle precedes dispatch" do
    first = start_flapping()
    recovery = sample("OK", 5)
    next = sample("CRIT", 6)
    assert {:ok, :superseded} = NotificationWorker.begin_attempt(first.id, at())
    assert {:ok, :superseded} = NotificationWorker.begin_attempt(recovery.id, at())
    assert %{"flapping" => %{"event" => "started", "health" => "CRIT"}} = deliver(next)
    suppressed(sample("OK", 7))
  end

  test "switching to observe does not strand a previously suppressed failure" do
    deliver(start_flapping())
    suppressed(sample("OK", 5))
    suppressed(sample("WARN", 6))
    assert :ok = FlappingPolicy.save("observe", 0)
    sample("WARN", 3700)

    assert %{"flapping" => %{"event" => "ended", "health" => "WARN"}} =
             deliver(sample("WARN", 3701))
  end

  test "observe does not repeat an accepted escalation from a later revision" do
    deliver(start_flapping())
    suppressed(sample("OK", 5))
    suppressed(sample("WARN", 6))
    assert :ok = FlappingPolicy.save("observe", 0)

    assert %{"kind" => "update", "health" => "CRIT", "stream_id" => stream_id} =
             deliver(sample("CRIT", 7))

    refute sample("CRIT", 3700)
    refute sample("CRIT", 3701)
    assert Repo.get!(ResultStream, stream_id).flapping["active"] == false
  end

  test "an expired healthy flap boundary is history even while its incident stays open" do
    start = start_flapping()
    notice = sample("OK", 5)
    assert notice.kind == "flapping_started"
    assert Repo.get!(Incident, start.incident_id).status == "open"
    Monitoring.change(notice, %{status: "expired", transport_expires_at: DateTime.add(at(), 5)})
    pending = Monitoring.delivery_inspection(%{}, DateTime.add(at(), 6))["occurrences"]
    refute Enum.any?(pending, &(&1["id"] == notice.id))

    refute Mondek.NotificationFilters.outstanding_expiry?(
             hd(
               Monitoring.delivery_inspection(
                 %{"notification_status" => "expired"},
                 DateTime.add(at(), 6)
               )["occurrences"]
             )
           )
  end

  test "a healthy start alone cannot authorize recovery of a held failure" do
    start = start_flapping()
    assert %{"kind" => "flapping_started", "health" => "OK"} = deliver(sample("OK", 5))
    assert :ok = FlappingPolicy.save("observe", 0)
    acknowledge(start.incident_id, 5)
    held = sample("WARN", 6)
    assert {:ok, {:gated, _}} = NotificationWorker.begin_attempt(held.id, DateTime.add(at(), 6))
    refute sample("OK", 7)
    refute sample("OK", 3700)
    refute sample("OK", 3701)
    assert Repo.get!(Incident, start.incident_id).status == "closed"
  end

  test "suppression explanation and history match in panel and page" do
    deliver(start_flapping())
    o = sample("OK", 5)

    for suffix <- ["", "/full"] do
      {:ok, view, _} = live(build_conn(), "/notifications/#{o.id}#{suffix}")

      assert has_element?(
               view,
               "[data-notification-body]",
               "Suppressed while this result was flapping"
             )

      refute has_element?(view, "#retry-notification-#{o.id}")
    end

    {:ok, list, _} = live(build_conn(), "/notifications?notification_status=suppressed")
    assert has_element?(list, "#notification-row-#{o.id}", "Suppressed while flapping")
  end

  test "the API distinguishes deliberate suppression from obsolete work without creating any delivery obligation" do
    deliver(start_flapping())
    recovery = sample("OK", 5)
    repeat = sample("WARN", 6)

    assert %{"policy" => "flapping", "reason" => "repeat_failure", "episode_id" => episode} =
             repeat.suppression

    assert %{"policy" => "flapping", "reason" => "recovery", "episode_id" => ^episode} =
             recovery.suppression

    for o <- [repeat, recovery] do
      assert {:error, :suppressed} = Monitoring.retry_notification(o.id, "Manual retry")

      refused =
        build_conn()
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> post("/api/v1/notifications/#{o.id}/retry", Jason.encode!(%{reason: "Manual retry"}))

      assert json_response(refused, 409)["error"]["code"] == "suppressed"
      assert {:ok, :suppressed} = NotificationWorker.begin_attempt(o.id, at())
      refute Repo.get(Mondek.CorrelationCredit, o.id)
      refute Repo.exists?(from t in Attempt, where: t.occurrence_id == ^o.id)
      detail = get(build_conn(), "/api/v1/notifications/#{o.id}") |> json_response(200)
      assert detail["data"]["occurrence"]["suppression"] == o.suppression
      assert detail["data"]["occurrence"]["status"] == "suppressed"
      refute detail["data"]["occurrence"]["can_retry"]
    end

    filtered =
      get(build_conn(), "/api/v1/notifications?notification_status=suppressed")
      |> json_response(200)

    only_recovery =
      get(
        build_conn(),
        "/api/v1/notifications?notification_status=suppressed&notification_event=flapping_recovery"
      )
      |> json_response(200)

    assert Enum.map(only_recovery["data"]["occurrences"], & &1["id"]) == [recovery.id]
    assert filtered["data"]["notification_page"]["total"] == 2
    assert filtered["data"]["notification_backlog"]["total"] == 0
    assert Enum.map(filtered["data"]["occurrences"], & &1["id"]) == [repeat.id, recovery.id]
    assert Monitoring.delivery_inspection(%{})["occurrences"] == []

    assert Monitoring.delivery_inspection(%{"notification_status" => "superseded"})["occurrences"] ==
             []

    sample("OK", 7)
    sample("OK", 3700)
    deliver(sample("OK", 3701))
    obsolete = sample("CRIT", 3702)
    sample("OK", 3703)
    assert %Occurrence{status: "superseded", suppression: nil} = Repo.reload!(obsolete)
    Repo.delete_all(Oban.Job)
    assert {:ok, _} = Mondek.Sweeper.sweep(DateTime.add(at(), 40 * 86_400))
    refute Repo.get(Occurrence, recovery.id)
    refute Repo.get(Occurrence, repeat.id)
  end

  test "failed delivery does not cover a repeat" do
    Application.put_env(:mondek, :webhook_url, "http://127.0.0.1:1/webhook")
    for {h, t} <- Enum.with_index(~w(WARN OK WARN OK)), do: sample(h, t)
    start = sample("WARN", 4)

    job =
      Repo.one!(from j in Oban.Job, where: fragment("?->>'occurrence_id'", j.args) == ^start.id)

    assert {:error, _} = NotificationWorker.perform(job)
    sample("OK", 5)
    assert sample("WARN", 6).status == "pending"
  end

  test "rapid changes detected while already OK still announce the episode" do
    for {h, t} <- Enum.with_index(~w(OK CRIT OK CRIT OK OK OK OK OK)) do
      if o = sample(h, t), do: deliver(o)
    end

    assert %{"flapping" => %{"event" => "started", "health" => "OK"}} = deliver(sample("OK", 9))
    suppressed(sample("CRIT", 10))
  end

  test "notify and observe preserve ordinary recovery delivery" do
    assert :ok = FlappingPolicy.save("notify", 0)
    deliver(start_flapping())

    assert %{"kind" => "flapping_recovery", "flapping" => %{"suppressed" => false}} =
             deliver(sample("OK", 5))

    assert :ok = FlappingPolicy.save("observe", 1)
    refute deliver(sample("WARN", 6))["flapping"]
    refute deliver(sample("OK", 7))["flapping"]
  end

  defp acknowledge(id, second \\ 4) do
    incident = Repo.get!(Incident, id)

    assert {:ok, _} =
             reviewed_acknowledgement_fixture(
               id,
               %{
                 "mode" => "until_incident_ends",
                 "revision" => incident.acknowledgement_revision,
                 "attention_revision" => incident.attention_revision
               },
               "Investigating recurring failures",
               DateTime.add(at(), second)
             )
  end

  test "brief recoveries preserve acknowledgement, evidence and overview counts until stable" do
    start = start_flapping()
    deliver(start)
    id = start.incident_id
    acknowledge(id)

    for {h, t} <- Enum.with_index(~w(OK WARN OK WARN OK), 5) do
      o = sample(h, t)
      suppressed(o)
      assert o.incident_id == id
      assert o.payload["health"] == h
      row = Repo.get_by!(Incident, status: "open")
      assert row.id == id
      assert row.acknowledgement_revision == 1
      assert is_nil(row.closing_observation_id)
      assert row.latest_observation_id == o.payload["observation_id"]
      assert Repo.get!(ResultStream, row.stream_id).current["health"] == h
      now = DateTime.add(at(), t)
      pages = Mondek.Inspection.overview_incident_pages(%{}, now)
      assert pages["unacknowledged"].total == 0
      assert [{"health", %{"id" => ^id}}] = pages["acknowledged"].items
      assert Mondek.Inspection.navigation_counts(now)["unacknowledged_incident_count"] == 0
    end

    for t <- 3700..3708, do: refute(sample("OK", t))
    assert Repo.get!(Incident, id).status == "open"
    final = sample("OK", 3709)
    assert final.incident_id == id
    assert Repo.get!(Incident, id).closing_observation_id == final.payload["observation_id"]
    assert Repo.get!(Incident, id).acknowledgement_mode == nil
    assert %{"flapping" => %{"event" => "ended"}} = deliver(final)
    refute sample("OK", 3710)
    fresh = sample("WARN", 3711)
    refute fresh.incident_id == id
    assert Repo.get!(Incident, fresh.incident_id).acknowledgement_mode == nil
  end

  test "an OK that first crosses the rapid threshold preserves the open incident" do
    for {h, t} <- Enum.with_index(~w(OK WARN WARN CRIT WARN WARN WARN WARN WARN)) do
      if o = sample(h, t), do: deliver(o)
    end

    i = Repo.one!(Incident)
    acknowledge(i.id, 8)
    boundary = sample("OK", 9)
    assert boundary.payload["flapping"]["event"] == "started"
    assert boundary.payload["health"] == "OK"
    assert Repo.reload!(i).acknowledgement_mode == "until_incident_ends"
    assert Repo.reload!(i).latest_failure_observation_id == i.latest_failure_observation_id
    assert Repo.reload!(i).status == "open"
  end

  test "escalation and new impacts after temporary OK still end the reviewed acknowledgement" do
    start = start_flapping()
    deliver(start)
    id = start.incident_id
    acknowledge(id)
    suppressed(sample("OK", 5))
    crit = sample("CRIT", 6)
    assert crit.incident_id == id
    assert Repo.get!(Incident, id).acknowledgement_mode == nil
    deliver(crit)
    acknowledge(id)
    suppressed(sample("OK", 7))
    impact = sample("CRIT", 8, [%{"key" => "writes", "label" => "Writes blocked"}])
    assert impact.incident_id == id
    assert Repo.get!(Incident, id).acknowledgement_mode == nil
    assert deliver(impact)["health"] == "CRIT"
  end

  test "a late start receipt cannot clear a newer pending start on the same incident" do
    old = start_flapping()
    sample("OK", 5)
    next = sample("WARN", 6)
    Mondek.FlapDelivery.accepted!(old)

    assert Mondek.FlapDelivery.coverage(
             Repo.get_by!(ResultStream, result_key: "capacity").flap_delivery
           )["pending_revision"] ==
             next.attention_revision

    deliver(next)

    refute Mondek.FlapDelivery.coverage(
             Repo.get_by!(ResultStream, result_key: "capacity").flap_delivery
           )["pending_start"]
  end

  test "observe delivers a recovery still pending when stability returns" do
    :ok = FlappingPolicy.save("observe", 0)
    deliver(start_flapping())
    temporary = sample("OK", 5)
    refute sample("OK", 3700)
    final = sample("OK", 3701)
    assert Repo.reload!(temporary).status == "superseded"
    assert deliver(final)["kind"] == "resolved"
  end

  test "a delivered temporary OK does not redirect the final stability notice" do
    :ok = FlappingPolicy.save("notify", 0)
    first = start_flapping()
    deliver(first)
    temporary = sample("OK", 5)
    deliver(temporary)
    Application.put_env(:mondek, :webhook_url, first.destination <> "/other")
    end_notice = sample("OK", 3700) || sample("OK", 3701)
    assert end_notice.destination == first.destination
    assert end_notice.kind == "flapping_ended"
    assert Repo.get!(Mondek.NotificationObligation, temporary.id).purpose == "temporary_recovery"
    assert Repo.get!(Mondek.NotificationObligation, end_notice.id).purpose == "flap_end"
    assert Repo.get!(Mondek.NotificationObligation, first.id).boundary == "flap_start"
  end

  test "observe does not duplicate a delivered temporary recovery at stability" do
    :ok = FlappingPolicy.save("observe", 0)
    deliver(start_flapping())
    assert deliver(sample("OK", 5))["kind"] == "flapping_recovery"
    refute sample("OK", 3700)
    refute sample("OK", 3701)
    refute Repo.get_by(Incident, status: "open")
  end

  test "healthy periods keep timed and removable controls on the original incident" do
    start = start_flapping()
    deliver(start)
    id = start.incident_id

    assert {:ok, _} =
             reviewed_acknowledgement_fixture(id, 10, "Investigating", DateTime.add(at(), 4))

    suppressed(sample("OK", 5))
    assert Monitoring.acknowledgement_active?(Repo.get!(Incident, id), DateTime.add(at(), 13))
    refute Monitoring.acknowledgement_active?(Repo.get!(Incident, id), DateTime.add(at(), 14))

    assert {:ok, _} =
             reviewed_acknowledgement_fixture(id, 60, "Investigating", DateTime.add(at(), 15))

    assert {:ok, _} = reviewed_acknowledgement_fixture(id, 0, "Done", DateTime.add(at(), 16))
    assert sample("WARN", 17).incident_id == id
    assert Repo.get!(Incident, id).acknowledgement_mode == nil
  end

  test "remaining unhealthy at stability keeps the same acknowledgement and gates delivery" do
    start = start_flapping()
    deliver(start)
    acknowledge(start.incident_id)
    suppressed(sample("OK", 5))
    suppressed(sample("WARN", 6))
    refute sample("WARN", 3700)
    final = sample("WARN", 3701)
    assert final.incident_id == start.incident_id
    assert final.payload["flapping"]["event"] == "ended"

    assert {:ok, {:gated, 86_400}} =
             NotificationWorker.begin_attempt(final.id, DateTime.add(at(), 3701))

    assert {:ok, _} =
             reviewed_acknowledgement_fixture(
               start.incident_id,
               0,
               "Done",
               DateTime.add(at(), 3701)
             )

    deliver(final)
  end

  test "a gated stability notice leaves the original failure owed a recovery" do
    start = start_flapping()
    deliver(start)
    acknowledge(start.incident_id)
    suppressed(sample("OK", 5))
    suppressed(sample("WARN", 6))
    refute sample("WARN", 3700)
    final = sample("WARN", 3701)

    assert {:ok, {:gated, _}} =
             NotificationWorker.begin_attempt(final.id, DateTime.add(at(), 3701))

    assert deliver(sample("OK", 3702))["kind"] == "resolved"
    assert Repo.get!(Occurrence, final.id).status == "superseded"
  end

  test "temporary recovery and acknowledgement agree in both incident views" do
    start = start_flapping()
    deliver(start)
    acknowledge(start.incident_id)
    suppressed(sample("OK", 5))

    for suffix <- ["", "/full"] do
      {:ok, view, _} = live(build_conn(), "/incidents/health/#{start.incident_id}#{suffix}")
      assert has_element?(view, ".preview-caption", "Severity reflects the last failure")

      assert has_element?(
               view,
               ".preview-acknowledged-section",
               "Investigating recurring failures"
             )
    end
  end
end
