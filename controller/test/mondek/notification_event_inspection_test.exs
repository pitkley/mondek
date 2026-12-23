# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationEventInspectionTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    CaseControls,
    CorrelationBatch,
    CorrelationDelivery,
    Correlations,
    MonitoringIncident,
    MonitoringLoss,
    NotificationEvent,
    NotificationEventInspection,
    NotificationFanout,
    NotificationWorker
  }

  defp detail(message, now \\ at()) do
    [event] = NotificationEventInspection.for_occurrences([message.id], now)[message.id]

    [summary] =
      NotificationEventInspection.for_occurrences([message.id], now, :summary)[message.id]

    assert Map.delete(event, "destinations") == summary
    event
  end

  defp accepted(message, now) do
    Repo.insert!(%Attempt{
      occurrence_id: message.id,
      status: "accepted",
      started_at: now,
      finished_at: now
    })

    Monitoring.change(message, %{status: "delivered", delivered_at: now})
  end

  @tag :tmp_dir
  test "waiting siblings add no queries to a summary page", %{tmp_dir: dir} do
    ids = ["a", "b" | for(i <- 3..16, do: "receiver_#{i}")]
    NotificationFanout.configure(dir, "https://example.invalid", ids)
    connect()
    Mondek.NotificationComparisonFixture.install!()

    counts =
      for {key, size} <- [{"capacity", 1}, {"readiness", 3}, {"backlog", 16}] do
        NotificationFanout.select(Enum.take(ids, size))
        sample(key, "CRIT", 1, size)
        Mondek.NotificationComparisonFixture.compare!()
        now = DateTime.add(at(), size)
        notices = Repo.all(from o in Occurrence, where: o.inserted_at == ^now)
        assert length(notices) == size
        [notice | _] = notices

        query_count(fn ->
          [row] = Monitoring.inspect_occurrences([notice], now)
          assert [%{"total" => ^size, "summary" => summary}] = row["delivery_events"]
          assert [%{"comparison" => %{"recipients" => [_, _]}}] = row["delivery_events"]
          assert summary == "0 of #{size} delivered · #{size} pending"
        end)
      end

    assert [same, same, same] = counts
    assert same > 0
  end

  @tag :tmp_dir
  test "summary uses a recorded hold only until it is due or invalidated", %{tmp_dir: dir} do
    NotificationFanout.configure(dir)
    connect()
    ingest(measurement("CRIT"))
    a = Repo.get_by!(Occurrence, destination: "webhook:a")
    b = Repo.get_by!(Occurrence, destination: "webhook:b")
    job = Repo.one!(from j in Oban.Job, where: fragment("?->>'occurrence_id'", j.args) == ^b.id)
    deadline = DateTime.add(at(), 60)
    Mondek.NotificationScheduler.record!(b, job, at(), ["maintenance"], deadline, false)

    summary = fn now ->
      [event] = NotificationEventInspection.for_occurrences([a.id], now, :summary)[a.id]
      event["summary"]
    end

    assert summary.(at()) == "0 of 2 delivered · 1 held · 1 pending"
    assert summary.(deadline) == "0 of 2 delivered · 2 pending"
    Monitoring.change(b, %{gate_revision: b.gate_revision + 1})
    assert summary.(at()) == "0 of 2 delivered · 2 pending"
  end

  defp query_count(fun) do
    handler = make_ref()
    counter = :counters.new(1, [])

    :ok =
      :telemetry.attach(
        handler,
        [:mondek, :repo, :query],
        &__MODULE__.count_query/4,
        {self(), counter}
      )

    try do
      fun.()
      :counters.get(counter, 1)
    after
      :telemetry.detach(handler)
    end
  end

  def count_query(_, _, _, {owner, counter}) do
    if self() == owner, do: :counters.add(counter, 1, 1)
  end

  @tag :tmp_dir
  test "separate prior coverage from acceptance, keep the original denominator and bound failed history",
       %{tmp_dir: dir} do
    NotificationFanout.configure(dir)
    NotificationFanout.select(~w(a b c))
    connect()
    ingest(measurement("WARN"))
    [a, b, c] = Repo.all(from o in Occurrence, order_by: o.destination)
    accepted(a, at())
    accepted(b, at())

    for i <- 1..7 do
      Repo.insert!(%Attempt{
        occurrence_id: c.id,
        status: "failed_or_ambiguous",
        started_at: DateTime.add(at(), i),
        finished_at: DateTime.add(at(), i),
        error: "private diagnostic"
      })
    end

    Monitoring.change(c, %{status: "retrying"})
    NotificationFanout.select(["a"])
    event = detail(c)
    assert event["summary"] == "2 of 3 delivered · 1 retrying"
    [_, _, %{"messages" => [message]}] = event["destinations"]
    assert length(message["attempts"]) == 5
    assert message["more_attempts"]
    refute inspect(event) =~ ~r/private diagnostic|example.invalid/

    Repo.transaction(fn ->
      event_id =
        NotificationEvent.record!("condition", Ecto.UUID.generate(), "contribution", at(), [
          {a, :created, "new_fact", "a", a},
          {b, :covered, "already_requested", "b", b},
          {c, :created, "new_fact", "c", c}
        ])

      events = NotificationEventInspection.for_occurrences([c.id], at())[c.id]
      mixed = Enum.find(events, &(&1["id"] == event_id))
      assert mixed["summary"] == "1 of 3 delivered · 1 covered · 1 retrying"
      # Backlinks from later contributors must not grow the opening's event list.
      assert detail(b) == event

      # Pre-event work may be the only coverage for a later transition.
      # The later transition cannot establish intent for that old message.
      Repo.query!("DELETE FROM notification_events WHERE id=$1", [Ecto.UUID.dump!(event["id"])])
      assert NotificationEventInspection.for_occurrences([b.id], at()) == %{}
      assert detail(c) == mixed
    end)

    Repo.query!("DELETE FROM notification_events")
    assert NotificationEventInspection.for_occurrences([c.id], at()) == %{}
  end

  @tag :tmp_dir
  test "a missing destination keeps its deadline without affecting its sibling", %{tmp_dir: dir} do
    NotificationFanout.configure(dir)
    connect()
    ingest(measurement("CRIT"))
    b = Repo.get_by!(Occurrence, destination: "webhook:b")
    file = Application.fetch_env!(:mondek, :notification_destinations)

    Application.put_env(:mondek, :notification_destinations, %{
      file
      | destinations: Map.delete(file.destinations, "b")
    })

    deadline = DateTime.add(at(), 30)
    Monitoring.change(b, %{transport_expires_at: deadline})

    assert [
             %{"status" => "pending"},
             %{"status" => "blocked", "messages" => [%{"deadline" => until}]}
           ] = detail(b)["destinations"]

    assert until == Monitoring.iso(deadline)

    Monitoring.change(b, %{status: "retrying"})
    assert {:ok, _} = reviewed_acknowledgement_fixture(b.incident_id, 600, "Investigating", at())

    assert [
             %{"status" => "held"},
             %{
               "status" => "blocked",
               "messages" => [
                 %{"deadline" => ^until, "next_action" => "Restore the original destination"}
               ]
             }
           ] = detail(b)["destinations"]

    adapter = Application.fetch_env!(:mondek, :notification_adapter)
    Application.put_env(:mondek, :notification_adapter, :off)

    try do
      rows = Monitoring.inspect_occurrences(Repo.all(Occurrence), at())

      assert Enum.all?(rows, fn row ->
               [summary] = row["delivery_events"]

               summary["summary"] == "0 of 2 delivered · 2 paused" and
                 not Map.has_key?(summary, "destinations")
             end)
    after
      Application.put_env(:mondek, :notification_adapter, adapter)
    end

    Monitoring.change(b, %{status: "expired"})
    assert List.last(detail(b)["destinations"])["status"] == "expired"
  end

  defp monitoring_setup(dir) do
    NotificationFanout.configure(dir)

    for {key, value} <- [monitoring_loss_grace_seconds: 5, monitoring_contact_seconds: 1000] do
      old = Application.get_env(:mondek, key)
      Application.put_env(:mondek, key, value)
      on_exit(fn -> Application.put_env(:mondek, key, old) end)
    end

    connect()
  end

  defp sample(key, health, sequence, seconds) do
    time = DateTime.add(at(), seconds)

    id =
      "10000000-0000-4000-8000-00000000000" <>
        %{"capacity" => "1", "readiness" => "2", "backlog" => "3"}[key]

    report =
      measurement(health, sequence, %{
        "assignment_id" => id,
        "started_at" => Monitoring.iso(time),
        "evaluated_at" => Monitoring.iso(time),
        "results" => [
          %{
            "key" => key,
            "health" => health,
            "summary" => "Unknown",
            "source_at" => Monitoring.iso(time)
          }
        ]
      })

    assert disposition(ingest(report, time)) == "current"
  end

  defp expand_audience(dir) do
    monitoring_setup(dir)
    NotificationFanout.select(["a"])
    sample("capacity", "UNKNOWN", 1, 1)
    sample("readiness", "OK", 1, 1)
    sample("backlog", "OK", 1, 1)
    assert {:ok, _} = MonitoringLoss.reconcile(DateTime.add(at(), 6))
    original = Repo.one!(Occurrence)
    NotificationFanout.select(~w(a b))
    sample("readiness", "UNKNOWN", 2, 8)
    now = DateTime.add(at(), 13)
    assert {:ok, _} = MonitoringLoss.reconcile(now)
    b = Repo.get_by!(Occurrence, destination: "webhook:b")
    {original, b, now}
  end

  defp select_one(now) do
    loss = Repo.one!(MonitoringIncident)

    opts = %{
      "mode" => "until_incident_ends",
      "scope" => "selected",
      "gap_ids" => [hd(loss.active_gap_ids)],
      "revision" => 0,
      "attention_revision" => loss.attention_revision
    }

    assert {:ok, _} = MonitoringLoss.acknowledge(loss.id, opts, "One", now)
  end

  @tag :tmp_dir
  test "a split child naming only a newly coalesced gap can inspect that admission", %{
    tmp_dir: dir
  } do
    {a, b, now} = expand_audience(dir)
    select_one(now)

    children =
      Repo.all(
        from o in Occurrence, where: o.destination == ^a.destination and o.status == "pending"
      )

    assert length(children) == 2

    assert Enum.sort(Enum.map(children, &detail(&1, now)["id"])) ==
             Enum.sort([detail(a, now)["id"], detail(b, now)["id"]])
  end

  @tag :tmp_dir
  test "a refreshed opening retains one receiver and newly covered work keeps its own denominator",
       %{tmp_dir: dir} do
    {original, b, now} = expand_audience(dir)
    assert {:ok, {refreshed, _}} = NotificationWorker.begin_attempt(original.id, now)
    event = detail(refreshed, now)
    assert event == detail(original, now)
    assert event["total"] == 1
    assert [%{"messages" => [%{"version" => 2}, %{"version" => 1}]}] = event["destinations"]
    assert detail(b, now)["summary"] == "0 of 2 delivered · 1 covered · 1 pending"
  end

  @tag :tmp_dir
  test "a selected monitoring split is incomplete until both pieces settle", %{tmp_dir: dir} do
    monitoring_setup(dir)

    sample("capacity", "UNKNOWN", 1, 1)
    sample("readiness", "UNKNOWN", 1, 1)
    now = DateTime.add(at(), 6)
    assert {:ok, _} = MonitoringLoss.reconcile(now)
    [a, b] = Repo.all(from o in Occurrence, order_by: o.destination)
    accepted(a, now)
    select_one(now)

    [first, second] =
      Repo.all(
        from o in Occurrence,
          where: o.destination == ^b.destination and o.status == "pending",
          order_by: o.attention_revision
      )

    accepted(second, now)
    assert detail(first, now)["summary"] == "1 of 2 delivered · 1 partial"
    assert detail(b, now) == detail(first, now)
    accepted(first, now)
    assert detail(b, now)["summary"] == "2 of 2 delivered"
  end

  test "only an accepted exact case batch counts as delivered" do
    episodes =
      for label <- ["network", "app"] do
        {:ok, a} =
          create_source_fixture("python", label, %{
            "path" => "/",
            "warn_percent" => 80,
            "crit_percent" => 90
          })

        connect(%{"prepared" => %{a["id"] => 1}})

        assert disposition(ingest(measurement("CRIT", 1, %{"assignment_id" => a["id"]}))) ==
                 "current"

        Repo.get_by!(Incident, assignment_id: a["id"])
      end

    {:ok, review} =
      Correlations.preview(
        %{
          "action" => "create",
          "request_id" => Ecto.UUID.generate(),
          "title" => "Cluster",
          "reason" => "Related",
          "episodes" => Enum.map(episodes, &%{"type" => "individual", "id" => &1.id})
        },
        at()
      )

    {:ok, r} = Correlations.apply(review["review_token"], at())

    {:ok, preview} =
      CaseControls.preview(
        r["case_id"],
        %{"action" => "enable", "note" => "Related", "request_id" => Ecto.UUID.generate()},
        at()
      )

    {:ok, _} = CaseControls.apply(preview["review_token"], at())
    [original | _] = Repo.all(Occurrence)
    assert {:ok, {:gated, 1}} = NotificationWorker.begin_attempt(original.id, at())
    batch = Repo.one!(CorrelationBatch)
    held = detail(original)
    [%{"status" => "held", "messages" => [waiting]}] = held["destinations"]
    assert waiting["deadline"] == Monitoring.iso(batch.deadline)
    assert waiting["next_action"] == "Recheck case batch delivery"
    assert {:ok, {:send, _, attempt, _}} = CorrelationDelivery.begin_attempt(batch.id, at())
    sending = detail(original)
    assert sending["delivered"] == 0
    [%{"messages" => [current]}] = sending["destinations"]
    assert current["remaining_attempts"] == waiting["remaining_attempts"] - 1
    assert {:ok, _} = CorrelationDelivery.finish(batch.id, attempt.id, {:ok, :smtp}, at())
    event = detail(original)
    assert event["delivered"] == 1
    [%{"messages" => [receipt]}] = event["destinations"]
    refute receipt["deadline"]

    assert [%{"messages" => [%{"attempts" => [%{"status" => "accepted", "via" => "case"}]}]}] =
             event["destinations"]
  end
end
