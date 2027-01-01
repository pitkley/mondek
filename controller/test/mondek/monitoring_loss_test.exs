# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.MonitoringLossTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    MonitoringLoss,
    MonitoringGap,
    MonitoringNoticeMember,
    MonitoringInterruption,
    MonitoringIncident,
    ResultStream,
    NotificationFanout,
    NotificationWorker
  }

  alias Mondek.CoverageFixtures, as: F

  setup do
    previous = Application.get_env(:mondek, :monitoring_loss_grace_seconds)
    contact = Application.get_env(:mondek, :monitoring_contact_seconds)
    Application.put_env(:mondek, :monitoring_loss_grace_seconds, 5)
    Application.put_env(:mondek, :monitoring_contact_seconds, 1000)

    on_exit(fn ->
      Application.put_env(:mondek, :monitoring_loss_grace_seconds, previous)
      Application.put_env(:mondek, :monitoring_contact_seconds, contact)
    end)

    :ok
  end

  defp single do
    connect()

    for id <- ["10000000-0000-4000-8000-000000000002", "10000000-0000-4000-8000-000000000003"],
        do: withdraw_source_fixture(id, "Keep one test result", at())

    sample("OK", 1, 1)
  end

  defp sample(health, sequence, seconds, source_seconds \\ nil) do
    report = sample_report(health, sequence, seconds, source_seconds)
    assert disposition(ingest(report, time(seconds))) == "current"
    report
  end

  defp sample_report(health, sequence, seconds, source_seconds \\ nil) do
    measurement(health, sequence, %{
      "started_at" => Monitoring.iso(time(seconds)),
      "evaluated_at" => Monitoring.iso(time(seconds)),
      "results" => [
        %{
          "key" => "capacity",
          "health" => health,
          "summary" => "Measurement #{health}",
          "source_at" => Monitoring.iso(time(source_seconds || seconds))
        }
      ]
    })
  end

  defp time(seconds), do: DateTime.add(at(), seconds)
  defp tick(seconds), do: assert({:ok, _} = MonitoringLoss.reconcile(time(seconds)))
  defp episode, do: Repo.one!(from i in MonitoringIncident, where: i.status == "open")

  test "a fresh report admits a sibling assignment gap at the grace boundary" do
    connect()
    restore_others(1)
    sample("OK", 1, 1)
    readiness = "10000000-0000-4000-8000-000000000002"
    sample_other(readiness, "readiness", "UNKNOWN", 2, 2)
    sample("OK", 2, 7)
    assert episode().member_count == 1
    assert Repo.one!(MonitoringGap).details["assignment_id"] == readiness
  end

  test "a fresh measurement cannot hide overdue contact at equality" do
    Application.put_env(:mondek, :monitoring_contact_seconds, 3)
    single()
    sample("OK", 2, 3)
    assert Repo.one!(MonitoringGap).details["knowledge"] == "control_contact_overdue"
  end

  test "Unknown is debounced without manufacturing target failure or refreshing retained evidence" do
    single()
    sample("UNKNOWN", 2, 2)
    gap = Repo.one!(MonitoringGap)
    sample("UNKNOWN", 3, 5)
    assert Repo.one!(MonitoringGap).since_at == gap.since_at
    tick(6)
    refute Repo.exists?(MonitoringIncident)
    tick(7)
    incident = episode()
    assert incident.member_count == 1
    assert incident.member_snapshot |> hd() |> Map.fetch!("knowledge") == "unavailable"

    assert Repo.one!(
             from s in ResultStream,
               where: s.assignment_id == "10000000-0000-4000-8000-000000000001"
           ).current[
             "health"
           ] == "OK"

    refute Repo.exists?(Incident)
    assert Repo.aggregate(Occurrence, :count) == 1
    tick(20)
    assert episode().id == incident.id
    assert Repo.aggregate(Occurrence, :count) == 1
  end

  test "acknowledged flapping health never holds a monitoring loss" do
    single()
    for {h, n} <- Enum.with_index(~w(CRIT OK CRIT OK CRIT), 2), do: sample(h, n, n)
    health = Repo.get_by!(Incident, status: "open")
    assert Repo.get!(ResultStream, health.stream_id).flapping["active"]
    assert {:ok, _} = reviewed_acknowledgement_fixture(health.id, 600, "Flapping", time(6))
    sample("UNKNOWN", 7, 7)
    tick(12)
    loss = episode()
    notice = Repo.get_by!(Occurrence, monitoring_incident_id: loss.id)
    assert :eligible = MonitoringLoss.delivery_eligibility(notice, loss, time(12))
    assert Monitoring.acknowledgement_active?(Repo.reload!(health), time(12))
  end

  test "short interruption clears before grace and starts the next candidate afresh" do
    single()
    sample("UNKNOWN", 2, 2)
    sample("OK", 3, 4)
    refute Repo.exists?(MonitoringGap)
    sample("UNKNOWN", 4, 5)
    tick(7)
    refute Repo.exists?(MonitoringIncident)
    tick(10)
    assert episode().opened_at == time(10)
  end

  test "ordered upload preserves recovery then failure and retry is inert" do
    single()
    failed = sample("UNKNOWN", 2, 2)
    tick(7)
    old = episode()
    assert disposition(ingest(failed, time(8))) == "duplicate"
    assert episode().id == old.id
    recovery = sample_report("OK", 3, 9)
    next = sample_report("UNKNOWN", 4, 10)
    assert {:ok, _} = Monitoring.ingest(envelope([recovery, next]), time(10))
    assert Repo.get!(MonitoringIncident, old.id).closure_reason == "monitoring_restored"
    assert Repo.one!(MonitoringGap).since_at == time(10)
    refute Repo.exists?(from i in MonitoringIncident, where: i.status == "open")
    tick(15)
    refute episode().id == old.id
  end

  test "fresh Critical restores monitoring while the measured health incident stays Critical" do
    single()
    sample("CRIT", 2, 2)
    health_incident = Repo.one!(Incident)
    sample("UNKNOWN", 3, 3)
    tick(8)
    loss = episode()
    sample("CRIT", 4, 9)
    assert Repo.get!(MonitoringIncident, loss.id).closure_reason == "monitoring_restored"
    assert Repo.get!(Incident, health_incident.id).status == "open"
    assert Repo.get!(Incident, health_incident.id).health == "CRIT"
  end

  test "contact recovery, stale buffered samples and cached fresh data cannot close an outage" do
    Application.put_env(:mondek, :monitoring_contact_seconds, 3)
    single()
    tick(4)
    tick(8)
    loss = episode()
    assert {:ok, _} = Monitoring.control(control(), time(9))
    tick(9)
    assert episode().id == loss.id
    sample("OK", 2, 10, 1)
    assert episode().id == loss.id
    sample("OK", 3, 11)
    assert Repo.get!(MonitoringIncident, loss.id).closure_reason == "monitoring_restored"
  end

  test "stale measurements have a durable grace and unknown reason changes do not restart it" do
    single()
    tick(13)
    gap = Repo.one!(MonitoringGap)
    assert gap.details["knowledge"] == "stale"
    sample("UNKNOWN", 2, 14)
    assert Repo.one!(MonitoringGap).since_at == gap.since_at
    tick(18)
    assert episode().member_count == 1
  end

  test "weekly source evidence expires at its fractional cutoff before loss grace" do
    Application.put_env(:mondek, :monitoring_contact_seconds, 86_400)
    single()
    assignment = Repo.get!(Assignment, "10000000-0000-4000-8000-000000000001")

    Monitoring.change(assignment, %{
      interval_seconds: 86_400.0,
      freshness_seconds: 604_800.1250004
    })

    assert {:ok, _} = Monitoring.control(control(), time(604_801))
    report = sample("OK", 2, 604_801, 1)
    stream = Repo.get_by!(ResultStream, assignment_id: assignment.id)
    assert stream.current["source_at"] == hd(report["results"])["source_at"]

    cutoff = DateTime.add(time(1), 604_800_125_001, :microsecond)
    before_cutoff = DateTime.add(cutoff, -1, :microsecond)
    assert {:ok, _} = MonitoringLoss.reconcile(before_cutoff)
    assert Mondek.Inspection.coverage(before_cutoff)["fresh"] == 1
    refute Repo.exists?(MonitoringGap)

    assert {:ok, _} = MonitoringLoss.reconcile(cutoff)
    assert Mondek.Inspection.coverage(cutoff)["stale"] == 1
    gap = Repo.one!(MonitoringGap)
    assert gap.details["knowledge"] == "stale"
    assert gap.since_at == cutoff
    assert gap.ready_at == DateTime.add(cutoff, 5)
    refute Repo.exists?(MonitoringIncident)

    assert {:ok, _} = MonitoringLoss.reconcile(gap.ready_at)
    assert episode().opened_at == gap.ready_at
  end

  test "delivery off retains loss and restoration without new notification work" do
    set_notification_adapter(:off)
    single()
    sample("UNKNOWN", 2, 2)
    tick(7)
    loss = episode()
    refute Repo.exists?(Occurrence)

    sample("OK", 3, 9)
    assert Repo.get!(MonitoringIncident, loss.id).closure_reason == "monitoring_restored"
    refute Repo.exists?(Occurrence)
    refute Repo.exists?(Mondek.CorrelationCredit)
  end

  test "retirement ends monitoring administratively and does not claim restoration" do
    single()
    sample("UNKNOWN", 2, 2)
    tick(7)
    loss = episode()
    firing = Repo.one!(Occurrence)
    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(firing.id, time(7))

    assert {:ok, _} =
             withdraw_source_fixture(
               "10000000-0000-4000-8000-000000000001",
               "No longer monitored",
               time(8)
             )

    tick(8)
    assert Repo.get!(MonitoringIncident, loss.id).closure_reason == "scope_withdrawn"
    resolved = Repo.one!(from o in Occurrence, where: o.kind == "resolved")
    assert resolved.payload["closure_reason"] == "scope_withdrawn"
    assert resolved.payload["closing_evidence"] == []
    refute Repo.exists?(MonitoringGap)
  end

  test "initializing upgraded membership invalidates an older review without extending its scope" do
    connect()
    sample("UNKNOWN", 1, 1)
    tick(6)
    old = Monitoring.change(episode(), %{active_gap_ids: nil})
    tick(14)
    assert episode().member_count == 3

    assert {:error, :stale} =
             MonitoringLoss.acknowledge(
               old.id,
               %{
                 "mode" => "until_incident_ends",
                 "revision" => 0,
                 "attention_revision" => old.attention_revision
               },
               "Old selection",
               time(14)
             )
  end

  test "a delayed sweep cannot readmit covered interruptions or duplicate work" do
    connect()
    sample("UNKNOWN", 1, 1)
    tick(6)

    assert {:ok, _} =
             reviewed_monitoring_acknowledgement_fixture(episode().id, 600, "First", time(6))

    tick(14)

    assert {:ok, _} =
             reviewed_monitoring_acknowledgement_fixture(episode().id, 600, "All", time(14))

    before = episode()
    tick(6)
    assert episode().covered_gap_ids == before.covered_gap_ids
    tick(15)
    assert episode().attention_revision == before.attention_revision
    assert Repo.aggregate(Occurrence, :count) == 2
  end

  test "a gap admitted while delivery is off never releases older held work" do
    connect()
    sample("UNKNOWN", 1, 1)
    tick(6)
    loss = episode()
    opening = Repo.one!(Occurrence)

    assert {:ok, _} =
             reviewed_monitoring_acknowledgement_fixture(loss.id, 600, "Investigating", time(6))

    set_notification_adapter(:off)
    tick(14)
    Application.put_env(:mondek, :notification_adapter, :webhook)
    tick(15)
    assert Repo.aggregate(Occurrence, :count) == 1

    assert {:gated, ["acknowledgement"], _} =
             MonitoringLoss.delivery_eligibility(opening, episode(), time(15))
  end

  defp switch_destination(original) do
    on_exit(fn -> Application.put_env(:mondek, :webhook_url, original) end)
    Application.put_env(:mondek, :webhook_url, original <> "/next")
  end

  defp sample_other(id, key, health, sequence, seconds) do
    report =
      sample_report(health, sequence, seconds)
      |> Map.put("assignment_id", id)
      |> put_in(["results", Access.at(0), "key"], key)

    assert disposition(ingest(report, time(seconds))) == "current"
  end

  defp restore_others(seconds) do
    sample_other("10000000-0000-4000-8000-000000000002", "readiness", "OK", 1, seconds)
    sample_other("10000000-0000-4000-8000-000000000003", "backlog", "OK", 1, seconds)
  end

  test "interruption evidence outlives live gaps and expires with its episode" do
    single()
    sample("UNKNOWN", 2, 2)
    tick(7)
    gap = Repo.one!(MonitoringGap)
    opening = Repo.one!(Occurrence)
    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(opening.id, time(7))
    sample("OK", 3, 8)
    refute Repo.exists?(MonitoringGap)

    assert Repo.get!(MonitoringInterruption, gap.identity).evidence["source_at"] ==
             Monitoring.iso(time(8))

    assert Repo.aggregate(MonitoringNoticeMember, :count) == 2
    Repo.delete_all(Oban.Job)
    terminal = Repo.get_by!(Occurrence, kind: "resolved")
    Monitoring.change(terminal, %{status: "delivered", delivered_at: time(9)})
    assert {:ok, _} = Mondek.Sweeper.sweep(time(40 * 86_400))
    refute Repo.get(MonitoringIncident, opening.monitoring_incident_id)
    refute Repo.exists?(MonitoringNoticeMember)
    refute Repo.exists?(MonitoringInterruption)
  end

  test "a pre-scope notice keeps its original gate and cannot acquire guessed links on selection" do
    connect()
    sample("UNKNOWN", 1, 1)
    tick(6)
    tick(14)
    notice = Repo.one!(Occurrence)
    loss = Monitoring.change(episode(), %{active_gap_ids: nil})
    Repo.delete_all(MonitoringInterruption)
    Repo.update_all(MonitoringGap, set: [notice_revision: 1])
    id = hd(Repo.all(from g in MonitoringGap, select: g.identity))

    opts = %{
      "mode" => "until_incident_ends",
      "scope" => "selected",
      "gap_ids" => [id],
      "revision" => 0,
      "attention_revision" => loss.attention_revision
    }

    assert {:ok, _} = MonitoringLoss.acknowledge(loss.id, opts, "Legacy", time(15))
    assert Repo.aggregate(MonitoringInterruption, :count) == 3
    refute Repo.exists?(MonitoringNoticeMember)
    assert Repo.one!(Occurrence).id == notice.id
    assert :eligible = MonitoringLoss.delivery_eligibility(notice, episode(), time(15))
  end

  test "an attempted legacy batch and exact work at the same endpoint both survive closure" do
    connect()
    sample("UNKNOWN", 1, 1)
    tick(6)
    legacy = Repo.one!(Occurrence)
    Repo.delete_all(MonitoringNoticeMember)
    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(legacy.id, time(6))
    tick(14)
    later = Repo.one!(from o in Occurrence, where: o.id != ^legacy.id)
    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(later.id, time(15))
    restore_others(16)
    sample("OK", 2, 17)
    terminal = Repo.get_by!(Occurrence, kind: "resolved")
    assert terminal.payload["member_count"] == 3

    assert Enum.sort(terminal.payload["member_snapshot"]) ==
             Enum.sort(legacy.payload["member_snapshot"] ++ later.payload["member_snapshot"])

    assert Repo.aggregate(
             from(m in MonitoringNoticeMember, where: m.occurrence_id == ^terminal.id),
             :count
           ) == 2
  end

  defp delivery_events(loss) do
    Repo.all(
      from e in "notification_events",
        where: e.owner_id == type(^loss.id, Ecto.UUID),
        order_by: e.inserted_at,
        select: type(e.id, Ecto.UUID)
    )
  end

  @tag :tmp_dir
  test "a selection splits only the unattempted destination sharing the same live gaps", %{
    tmp_dir: dir
  } do
    NotificationFanout.configure(dir)
    connect()
    sample("UNKNOWN", 1, 1)
    sample_other("10000000-0000-4000-8000-000000000002", "readiness", "UNKNOWN", 1, 1)
    tick(6)
    original = Repo.get_by!(Occurrence, destination: "webhook:a")

    other =
      Repo.get_by!(Occurrence, destination: "webhook:b")
      |> Monitoring.change(%{transport_expires_at: time(20)})

    loss = episode()
    [held, free] = loss.active_gap_ids
    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(original.id, time(6))

    opts = %{
      "mode" => "until_incident_ends",
      "scope" => "selected",
      "gap_ids" => [held],
      "revision" => 0,
      "attention_revision" => loss.attention_revision
    }

    assert {:ok, _} = MonitoringLoss.acknowledge(loss.id, opts, "One", time(7))
    assert Repo.reload!(other).status == "superseded"
    assert :eligible = MonitoringLoss.delivery_eligibility(original, episode(), time(7))

    [first, second] =
      Repo.all(
        from o in Occurrence,
          where: o.destination == ^other.destination and o.status == "pending",
          order_by: o.attention_revision
      )

    assert first.transport_expires_at == time(20)
    assert second.transport_expires_at == time(20)

    assert {:gated, ["acknowledgement"], nil} =
             MonitoringLoss.delivery_eligibility(first, episode(), time(7))

    assert :eligible = MonitoringLoss.delivery_eligibility(second, episode(), time(7))

    assert Repo.aggregate(
             from(m in MonitoringNoticeMember, where: m.occurrence_id == ^original.id),
             :count
           ) == 2

    assert Mondek.MonitoringMembership.named_ids(first) == [held]
    assert Mondek.MonitoringMembership.named_ids(second) == [free]
    [event] = delivery_events(loss)
    links = Mondek.NotificationEvent.details(event)

    for {notice, ids} <- [
          {original, [held, free]},
          {other, [held, free]},
          {first, [held]},
          {second, [free]}
        ] do
      linked = for %{"occurrence_id" => id, "native_id" => gap} <- links, id == notice.id, do: gap
      assert Enum.sort(linked) == Enum.sort(ids)
    end

    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(second.id, time(7))

    # The route now selects only A. B still owns its attempted subset.
    NotificationFanout.select(~w(a))
    sample("OK", 2, 8)
    sample_other("10000000-0000-4000-8000-000000000002", "readiness", "OK", 2, 8)
    tick(9)
    a = Repo.get_by!(Occurrence, kind: "resolved", destination: "webhook:a")
    b = Repo.get_by!(Occurrence, kind: "resolved", destination: "webhook:b")
    assert MapSet.new(Mondek.MonitoringMembership.named_ids(a)) == MapSet.new([held, free])
    assert Mondek.MonitoringMembership.named_ids(b) == [free]
    assert length(a.payload["closing_evidence"]) == 2
    assert length(b.payload["closing_evidence"]) == 1
  end

  @tag :tmp_dir
  test "current scope holds both openings and coalescing resumes separately after acknowledgement",
       %{tmp_dir: dir} do
    NotificationFanout.configure(dir)
    connect()
    readiness = "10000000-0000-4000-8000-000000000002"
    backlog = "10000000-0000-4000-8000-000000000003"
    sample("UNKNOWN", 1, 1)
    restore_others(1)
    tick(6)
    loss = episode()

    opts = %{
      "scope" => "current",
      "mode" => "until_incident_ends",
      "revision" => 0,
      "attention_revision" => loss.attention_revision
    }

    assert {:ok, _} = MonitoringLoss.acknowledge(loss.id, opts, "Current losses", time(7))
    openings = Repo.all(Occurrence)
    assert length(openings) == 2

    for opening <- openings do
      assert {:gated, ["acknowledgement"], nil} =
               MonitoringLoss.delivery_eligibility(opening, episode(), time(7))
    end

    sample_other(readiness, "readiness", "UNKNOWN", 2, 8)
    tick(13)

    fresh =
      Repo.all(from o in Occurrence, where: o.inserted_at == ^time(13), order_by: o.destination)

    assert Enum.map(fresh, & &1.destination) == ~w(webhook:a webhook:b)

    for notice <- fresh do
      assert :eligible = MonitoringLoss.delivery_eligibility(notice, episode(), time(13))
    end

    assert {:ok, _} =
             reviewed_monitoring_acknowledgement_fixture(loss.id, 0, "Resume alerts", time(14))

    finish_pending(14, "delivered")
    events = delivery_events(loss)
    assert length(events) == 2
    sample_other(backlog, "backlog", "UNKNOWN", 2, 15)
    tick(20)
    assert delivery_events(loss) == events
    opening_details = Mondek.NotificationEvent.details(hd(events))
    assert Enum.count(opening_details, &(&1["reason"] == "coalesced_member")) == 2
    assert Repo.aggregate(Occurrence, :count) == 4

    for opening <- openings do
      assert Repo.aggregate(
               from(m in MonitoringNoticeMember, where: m.occurrence_id == ^opening.id),
               :count
             ) == 2
    end
  end

  @tag :tmp_dir
  test "an uncovered destination gets only new losses while the prior opening keeps coverage", %{
    tmp_dir: dir
  } do
    NotificationFanout.configure(dir)
    NotificationFanout.select(~w(a))
    connect()
    sample("UNKNOWN", 1, 1)
    restore_others(1)
    tick(6)
    a = Repo.one!(Occurrence)
    NotificationFanout.select(~w(a b))
    tick(7)
    assert Repo.aggregate(Occurrence, :count) == 1
    sample_other("10000000-0000-4000-8000-000000000002", "readiness", "UNKNOWN", 2, 8)
    tick(13)
    b = Repo.get_by!(Occurrence, destination: "webhook:b")
    assert b.payload["member_count"] == 1
    assert Repo.aggregate(Occurrence, :count) == 2
    [_opening, joined] = delivery_events(episode())
    details = Mondek.NotificationEvent.details(joined)
    assert Enum.sort(Enum.map(details, & &1["outcome"])) == ~w(covered created)
    assert {:ok, {refreshed, _}} = NotificationWorker.begin_attempt(a.id, time(13))

    assert Enum.any?(
             Mondek.NotificationEvent.details(joined),
             &(&1["occurrence_id"] == refreshed.id)
           )

    assert refreshed.message_version == 2
    assert refreshed.payload["member_count"] == 2

    assert Mondek.MonitoringMembership.named_ids(b) --
             Mondek.MonitoringMembership.named_ids(refreshed) == []
  end

  test "expired loss failures stay outstanding only while the loss remains open" do
    single()
    sample("UNKNOWN", 2, 2)
    tick(7)
    notice = Monitoring.change(Repo.one!(Occurrence), %{transport_expires_at: time(8)})
    assert {:ok, :expired} = NotificationWorker.begin_attempt(notice.id, time(8))

    assert [%{"status" => "expired"}] =
             Monitoring.delivery_inspection(%{}, time(8))["occurrences"]

    sample("OK", 3, 9)
    assert Monitoring.delivery_inspection(%{}, time(9))["occurrences"] == []
    assert Repo.reload!(notice).status == "expired"
  end

  test "a fresh loss cannot join an overdue opening before its worker restarts" do
    connect()
    readiness = "10000000-0000-4000-8000-000000000002"
    sample_other(readiness, "readiness", "OK", 1, 1)
    sample("UNKNOWN", 1, 1)
    tick(6)
    opening = Monitoring.change(Repo.one!(Occurrence), %{transport_expires_at: time(12)})
    sample_other(readiness, "readiness", "UNKNOWN", 2, 7)
    tick(12)
    fresh = Repo.one!(from o in Occurrence, where: o.id != ^opening.id)
    assert is_nil(fresh.transport_expires_at)
    assert {:ok, :expired} = NotificationWorker.begin_attempt(opening.id, time(12))
    assert {:ok, {_, %Attempt{}}} = NotificationWorker.begin_attempt(fresh.id, time(12))
  end

  test "a fresh interruption gets its own notice after the opening exhausted its budget" do
    connect()
    readiness = "10000000-0000-4000-8000-000000000002"

    assert {:ok, _} =
             withdraw_source_fixture("10000000-0000-4000-8000-000000000003", "Unused", at())

    sample_other(readiness, "readiness", "OK", 1, 1)
    sample("UNKNOWN", 1, 1)
    tick(6)
    opening = Repo.one!(Occurrence)
    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(opening.id, time(6))
    Monitoring.change(opening, %{status: "exhausted"})

    sample_other(readiness, "readiness", "UNKNOWN", 2, 7)
    tick(12)
    fresh = Repo.get_by!(Occurrence, status: "pending")
    assert fresh.monitoring_incident_id == opening.monitoring_incident_id
    assert fresh.obligation_id != opening.obligation_id
    assert Repo.get!(Occurrence, opening.id).status == "exhausted"
    assert Repo.aggregate(MonitoringNoticeMember, :count) == 2
    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(fresh.id, time(12))
  end

  for exhaust_again <- [false, true] do
    @exhaust_again exhaust_again
    test "later losses share the next opening after exhaustion, repeated=#{exhaust_again}" do
      connect()
      readiness = "10000000-0000-4000-8000-000000000002"
      backlog = "10000000-0000-4000-8000-000000000003"
      sample_other(backlog, "backlog", "OK", 1, 1)
      sample_other(readiness, "readiness", "OK", 1, 1)
      sample("UNKNOWN", 1, 1)
      tick(6)
      finish_pending(6, "exhausted")

      if @exhaust_again do
        sample_other(backlog, "backlog", "UNKNOWN", 2, 7)
        tick(12)
        finish_pending(12, "exhausted")
      end

      repeat_interruptions(readiness, "readiness", 1)
      assert Repo.aggregate(Attempt, :count) == if(@exhaust_again, do: 3, else: 2)
      assert Repo.aggregate(Occurrence, :count) == Repo.aggregate(Attempt, :count)
    end
  end

  defp finish_pending(seconds, status) do
    for o <- Repo.all(from o in Occurrence, where: o.status == "pending") do
      assert {:ok, {notice, %Attempt{}}} = NotificationWorker.begin_attempt(o.id, time(seconds))

      Monitoring.change(notice, %{
        status: status,
        delivered_at: if(status == "delivered", do: time(seconds))
      })
    end
  end

  defp repeat_interruptions(id, key, seq) do
    for n <- 1..10 do
      t = 20 * n + 20
      sample_other(id, key, "UNKNOWN", seq + 2 * n - 1, t)
      tick(t + 6)
      finish_pending(t + 6, "delivered")
      sample_other(id, key, "OK", seq + 2 * n, t + 10)
    end
  end

  for scope <- ["current", "selected"], ending <- [:manual, :timed, :automatic] do
    @scope scope
    @ending ending
    test "#{scope} scope stops separating losses after #{ending} acknowledgement end" do
      connect()
      readiness = "10000000-0000-4000-8000-000000000002"
      backlog = "10000000-0000-4000-8000-000000000003"
      sample("UNKNOWN", 1, 1)
      sample_other(readiness, "readiness", "OK", 1, 1)
      sample_other(backlog, "backlog", "OK", 1, 1)
      tick(6)
      loss = episode()

      opts = %{
        "scope" => @scope,
        "revision" => 0,
        "attention_revision" => loss.attention_revision,
        "mode" => "until_incident_ends"
      }

      opts =
        if @scope == "selected", do: Map.put(opts, "gap_ids", loss.active_gap_ids), else: opts

      opts =
        if @ending == :timed,
          do: Map.merge(opts, %{"mode" => "duration", "seconds" => 39}),
          else: opts

      assert {:ok, _} = MonitoringLoss.acknowledge(loss.id, opts, "Current outage", time(7))

      case @ending do
        :manual ->
          assert {:ok, _} =
                   reviewed_monitoring_acknowledgement_fixture(
                     loss.id,
                     0,
                     "Resume alerts",
                     time(8)
                   )

        :timed ->
          assert Monitoring.acknowledgement_active?(episode(), time(45))

        :automatic ->
          sample_other(backlog, "backlog", "UNKNOWN", 2, 8)
          tick(13)
          sample("OK", 2, 14)
          assert is_nil(episode().acknowledgement_mode)
      end

      refute Monitoring.acknowledgement_active?(episode(), time(46))
      if @ending != :timed, do: finish_pending(16, "delivered")
      before = Repo.aggregate(Attempt, :count)
      repeat_interruptions(readiness, "readiness", 1)
      assert episode().id == loss.id
      assert Repo.aggregate(Attempt, :count) - before == if(@ending == :manual, do: 0, else: 1)
      refute Repo.exists?(from o in Occurrence, where: o.status == "pending")
    end
  end

  for later_destination <- [false, true] do
    @later_destination later_destination
    test "new losses cannot join a split opening, later destination=#{later_destination}" do
      connect()
      backlog = "10000000-0000-4000-8000-000000000003"
      readiness = "10000000-0000-4000-8000-000000000002"
      sample("OK", 1, 1)
      sample_other(readiness, "readiness", "OK", 1, 1)

      if @later_destination do
        sample_other(backlog, "backlog", "UNKNOWN", 1, 1)
        tick(6)
        switch_destination(Repo.one!(Occurrence).destination)
      end

      sample("UNKNOWN", 2, 7)
      sample_other(readiness, "readiness", "UNKNOWN", 2, 7)
      tick(12)
      sample_other(backlog, "backlog", "OK", 2, 13)
      opening = Repo.get_by!(Occurrence, status: "pending")
      assert opening.attention_revision == if(@later_destination, do: 2, else: 1)
      loss = episode()
      [held, _] = loss.active_gap_ids

      opts = %{
        "mode" => "until_incident_ends",
        "scope" => "selected",
        "gap_ids" => [held],
        "revision" => 0,
        "attention_revision" => loss.attention_revision
      }

      assert {:ok, _} = MonitoringLoss.acknowledge(loss.id, opts, "One result", time(14))
      assert Repo.reload!(opening).status == "superseded"
      pending = Repo.all(from o in Occurrence, where: o.status == "pending")
      assert length(pending) == 2

      [free] =
        Enum.filter(
          pending,
          &(MonitoringLoss.delivery_eligibility(&1, episode(), time(14)) == :eligible)
        )

      assert {:ok, {_, _}} = NotificationWorker.begin_attempt(free.id, time(14))
      Monitoring.change(free, %{status: "delivered", delivered_at: time(14)})

      whole = %{
        "mode" => "until_incident_ends",
        "scope" => "episode",
        "revision" => 1,
        "attention_revision" => episode().attention_revision
      }

      assert {:ok, _} = MonitoringLoss.acknowledge(loss.id, whole, "Entire runner", time(15))

      assert {:ok, _} =
               reviewed_monitoring_acknowledgement_fixture(loss.id, 0, "Resume alerts", time(16))

      finish_pending(16, "delivered")
      before = Repo.aggregate(Attempt, :count)
      sample_other(backlog, "backlog", "UNKNOWN", 3, 17)
      tick(22)
      fresh = Repo.get_by!(Occurrence, kind: "firing", inserted_at: time(22))
      assert fresh.destination == opening.destination
      assert [%{"assignment_id" => ^backlog}] = fresh.payload["member_snapshot"]
      assert :eligible = MonitoringLoss.delivery_eligibility(fresh, episode(), time(22))
      finish_pending(22, "delivered")
      sample_other(backlog, "backlog", "OK", 4, 23)
      repeat_interruptions(backlog, "backlog", 4)
      assert Repo.aggregate(Attempt, :count) == before + 1
    end
  end

  test "a long-running loss retains attempted recovery evidence without retaining coalesced churn" do
    connect()
    readiness = "10000000-0000-4000-8000-000000000002"

    assert {:ok, _} =
             withdraw_source_fixture("10000000-0000-4000-8000-000000000003", "Unused", at())

    sample_other(readiness, "readiness", "UNKNOWN", 1, 1)
    sample("UNKNOWN", 1, 1)
    tick(6)
    opening = Repo.one!(Occurrence)
    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(opening.id, time(6))
    Monitoring.change(opening, %{status: "delivered", delivered_at: time(6)})
    sample("OK", 2, 7)

    for n <- 1..40 do
      t = 20 * n
      sample("UNKNOWN", 2 * n + 1, t)
      tick(t + 6)
      assert episode().member_count == 2
      sample("OK", 2 * n + 2, t + 10)
    end

    cutoff = 60 * 86_400
    Application.put_env(:mondek, :monitoring_contact_seconds, cutoff + 60)
    assert {:ok, _} = Mondek.Sweeper.sweep(time(cutoff))
    assert episode().id == opening.monitoring_incident_id
    assert Repo.aggregate(Occurrence, :count) == 1
    assert Repo.aggregate(MonitoringInterruption, :count) == 2
    assert Repo.aggregate(MonitoringNoticeMember, :count) == 2
    [event] = delivery_events(episode())
    assert length(Mondek.NotificationEvent.details(event)) == 2
    # Current measurements plus the opening and its first recovery at most.
    assert Repo.aggregate(Observation, :count) <= 4

    sample_other(readiness, "readiness", "OK", 2, cutoff + 1)
    terminal = Repo.get_by!(Occurrence, kind: "resolved")
    assert terminal.payload["member_snapshot"] == opening.payload["member_snapshot"]

    assert Enum.sort(Enum.map(terminal.payload["closing_evidence"], & &1["source_at"])) ==
             [Monitoring.iso(time(7)), Monitoring.iso(time(cutoff + 1))]
  end

  test "an unchanged destination coalesces new gaps but closes only attempted members" do
    connect()
    sample("UNKNOWN", 1, 1)
    tick(6)
    opening = Repo.one!(Occurrence)
    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(opening.id, time(6))
    tick(14)
    tick(15)
    assert episode().member_count == 3
    assert Repo.aggregate(Occurrence, :count) == 1
    sample("OK", 2, 16)

    for id <- ["10000000-0000-4000-8000-000000000002", "10000000-0000-4000-8000-000000000003"] do
      assert {:ok, _} = withdraw_source_fixture(id, "End expectation", time(17))
    end

    tick(18)
    terminal = Repo.get_by!(Occurrence, kind: "resolved")
    assert terminal.payload["member_snapshot"] == opening.payload["member_snapshot"]
    assert terminal.payload["member_count"] == 1

    assert Repo.get!(MonitoringIncident, opening.monitoring_incident_id).closure_reason ==
             "scope_withdrawn"

    assert terminal.payload["closure_reason"] == "monitoring_restored"
    assert [restored] = terminal.payload["closing_evidence"]
    assert restored["source_at"] == Monitoring.iso(time(16))
  end

  test "switching back coalesces with the active opening for that endpoint" do
    connect()
    sample("UNKNOWN", 1, 1)
    tick(6)
    opening = Repo.one!(Occurrence)
    switch_destination(opening.destination)
    tick(14)
    later = Repo.one!(from o in Occurrence, where: o.id != ^opening.id)
    assert later.destination == opening.destination <> "/next"
    Application.put_env(:mondek, :webhook_url, opening.destination)
    id = "10000000-0000-4000-8000-000000000002"
    sample_other(id, "readiness", "OK", 1, 16)
    sample_other(id, "readiness", "UNKNOWN", 2, 17)
    tick(22)
    assert episode().member_count == 3
    assert Repo.aggregate(Occurrence, :count) == 2

    sample("OK", 2, 23)
    assert :eligible = MonitoringLoss.delivery_eligibility(opening, episode(), time(23))
    assert :eligible = MonitoringLoss.delivery_eligibility(later, episode(), time(23))
  end

  test "an episode hold also gates a newly admitted endpoint until released" do
    connect()
    sample("UNKNOWN", 1, 1)
    tick(6)
    opening = Repo.one!(Occurrence)

    opts = %{
      "mode" => "until_incident_ends",
      "scope" => "episode",
      "revision" => 0,
      "attention_revision" => 1
    }

    assert {:ok, _} = MonitoringLoss.acknowledge(episode().id, opts, "Whole runner", time(6))
    switch_destination(opening.destination)
    tick(14)
    later = Repo.one!(from o in Occurrence, where: o.id != ^opening.id)
    assert later.destination == opening.destination <> "/next"
    assert later.payload["member_count"] == 2

    for notice <- [opening, later] do
      assert {:gated, ["acknowledgement"], nil} =
               MonitoringLoss.delivery_eligibility(notice, episode(), time(14))
    end

    assert {:ok, _} =
             reviewed_monitoring_acknowledgement_fixture(
               episode().id,
               0,
               "Resume alerts",
               time(15)
             )

    for notice <- [opening, later] do
      assert :eligible = MonitoringLoss.delivery_eligibility(notice, episode(), time(15))
    end
  end

  test "a destination change without acknowledgement separates attempts and exact recoveries" do
    connect()
    sample("UNKNOWN", 1, 1)
    tick(6)
    opening = Repo.one!(Occurrence)
    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(opening.id, time(6))
    switch_destination(opening.destination)
    tick(14)
    tick(15)
    later = Repo.one!(from o in Occurrence, where: o.id != ^opening.id)
    assert later.destination == opening.destination <> "/next"
    assert later.payload["member_count"] == 2
    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(later.id, time(15))
    sample("OK", 2, 16)

    # A second interruption coalesces at the new endpoint. Neither endpoint
    # attempted it, and it cannot replace the original recovery evidence.
    sample("UNKNOWN", 3, 17)
    tick(22)
    assert Repo.aggregate(Occurrence, :count) == 2
    restore_others(23)
    sample("OK", 4, 24)
    assert [_] = Repo.get!(MonitoringIncident, opening.monitoring_incident_id).closing_evidence

    for {notice, restored} <- [{opening, 16}, {later, 23}] do
      terminal = Repo.get_by!(Occurrence, kind: "resolved", destination: notice.destination)
      assert terminal.payload["member_count"] == notice.payload["member_count"]
      assert terminal.payload["member_snapshot"] == notice.payload["member_snapshot"]

      assert Enum.sort(
               for row <- terminal.payload["closing_evidence"],
                   do: {row["stream_id"], row["since_at"], row["source_at"]}
             ) ==
               Enum.sort(
                 for row <- notice.payload["member_snapshot"],
                     do: {row["stream_id"], row["since_at"], Monitoring.iso(time(restored))}
               )
    end
  end

  test "two attempted interruptions of one stream share a terminal with distinct recoveries" do
    connect()
    sample("UNKNOWN", 1, 1)
    tick(6)
    opening = Repo.one!(Occurrence)
    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(opening.id, time(6))
    opts = %{"mode" => "until_incident_ends", "revision" => 0, "attention_revision" => 1}
    assert {:ok, _} = MonitoringLoss.acknowledge(episode().id, opts, "Current losses", time(6))
    tick(14)
    sample("OK", 2, 16)
    sample("UNKNOWN", 3, 17)
    tick(22)
    fresh = Repo.one!(from o in Occurrence, order_by: [desc: o.inserted_at], limit: 1)
    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(fresh.id, time(22))
    restore_others(23)
    sample("OK", 4, 24)

    terminal = Repo.get_by!(Occurrence, kind: "resolved")
    assert terminal.payload["member_count"] == 2
    [first] = opening.payload["member_snapshot"]
    [second] = fresh.payload["member_snapshot"]
    assert first["stream_id"] == second["stream_id"]
    refute first["since_at"] == second["since_at"]
    assert Enum.sort(terminal.payload["member_snapshot"]) == Enum.sort([first, second])

    assert Enum.sort(
             for row <- terminal.payload["closing_evidence"],
                 do: {row["since_at"], row["source_at"]}
           ) ==
             [
               {first["since_at"], Monitoring.iso(time(16))},
               {second["since_at"], Monitoring.iso(time(24))}
             ]
  end

  for attempted <- [false, true] do
    @attempted attempted
    test "new gaps coalesce independently of original delivery, attempted=#{attempted}" do
      connect()
      sample("UNKNOWN", 1, 1)
      tick(6)
      loss = episode()
      opening = Repo.one!(Occurrence)

      if @attempted do
        assert {:ok, {_, _}} = NotificationWorker.begin_attempt(opening.id, time(6))
        Monitoring.change(opening, %{status: "delivered", delivered_at: time(6)})
      end

      opts = %{"mode" => "until_incident_ends", "revision" => 0, "attention_revision" => 1}
      assert {:ok, _} = MonitoringLoss.acknowledge(loss.id, opts, "Current losses", time(6))
      tick(14)
      tick(15)
      current = episode()
      assert current.id == loss.id
      assert current.member_count == 3
      assert Repo.aggregate(Occurrence, :count) == 2
      later = Repo.one!(from o in Occurrence, where: o.id != ^opening.id)
      assert later.payload["member_count"] == 2
      refute hd(opening.payload["member_snapshot"]) in later.payload["member_snapshot"]
      assert :eligible = MonitoringLoss.delivery_eligibility(later, current, time(15))

      if @attempted do
        assert Repo.reload!(opening).status == "delivered"
      else
        assert {:gated, ["acknowledgement"], nil} =
                 MonitoringLoss.delivery_eligibility(opening, current, time(15))
      end

      assert MonitoringLoss.counts(time(15))["unacknowledged_count"] == 1
      assert MonitoringLoss.list(%{"acknowledgement" => "acknowledged"}, time(15))["total"] == 0
      assert Mondek.Inspection.overview_incident_pages(%{}, time(15))["unacknowledged"].total == 1
      detail = MonitoringLoss.detail(loss.id, time(15))
      assert detail["partial_acknowledgement"]
      assert detail["covered_count"] == 1

      for member <- detail["members"]["items"] do
        explanation = MonitoringLoss.result_acknowledgement(member["stream_id"], time(15))

        if member["acknowledged"],
          do: assert(explanation =~ "is acknowledged"),
          else: assert(explanation =~ "is unacknowledged")
      end

      assert Enum.count(detail["members"]["items"], & &1["acknowledged"]) == 1

      assert {:error, :stale} =
               MonitoringLoss.acknowledge(loss.id, %{opts | "revision" => 1}, "Stale", time(15))

      sample("OK", 2, 16)
      assert is_nil(episode().acknowledgement_mode)
      sample("UNKNOWN", 3, 17)
      tick(22)
      assert episode().id == loss.id

      if @attempted do
        assert Repo.aggregate(Occurrence, :count) == 2

        assert Repo.exists?(
                 from m in MonitoringNoticeMember,
                   where: m.occurrence_id == ^opening.id and is_nil(m.position)
               )
      else
        assert Repo.reload!(opening).status == "superseded"
        assert Repo.aggregate(Occurrence, :count) == 3
        fresh = Repo.one!(from o in Occurrence, order_by: [desc: o.inserted_at], limit: 1)
        assert :eligible = MonitoringLoss.delivery_eligibility(fresh, episode(), time(22))
        assert fresh.payload["member_count"] == 1
      end
    end
  end

  test "runner acknowledgement covers late members and expiry/end uses the same delivery" do
    connect()
    sample("UNKNOWN", 1, 1)
    tick(6)
    loss = episode()
    firing = Repo.one!(Occurrence)

    assert {:ok, _} =
             reviewed_monitoring_acknowledgement_fixture(
               loss.id,
               %{
                 "mode" => "until_incident_ends",
                 "scope" => "episode",
                 "revision" => 0,
                 "attention_revision" => 1
               },
               "Investigating this runner",
               time(6)
             )

    tick(14)
    assert episode().member_count == 3

    assert {:gated, ["acknowledgement"], nil} =
             MonitoringLoss.delivery_eligibility(firing, episode(), time(14))

    assert Repo.aggregate(Occurrence, :count) == 1

    assert {:ok, _} =
             reviewed_monitoring_acknowledgement_fixture(loss.id, 0, "Resume alerts", time(15))

    assert :eligible = MonitoringLoss.delivery_eligibility(firing, episode(), time(15))

    assert {:ok, _} =
             reviewed_monitoring_acknowledgement_fixture(loss.id, 1, "Short hold", time(16))

    assert {:gated, _, until} = MonitoringLoss.delivery_eligibility(firing, episode(), time(16))
    assert until == time(17)
    assert :eligible = MonitoringLoss.delivery_eligibility(firing, episode(), time(17))
  end

  test "concurrent ticks create exactly one episode and durable notification" do
    single()
    sample("UNKNOWN", 2, 2)
    tasks = for _ <- 1..6, do: Task.async(fn -> MonitoringLoss.reconcile(time(7)) end)
    for task <- tasks, do: assert({:ok, _} = Task.await(task))
    assert Repo.aggregate(MonitoringIncident, :count) == 1
    assert Repo.aggregate(Occurrence, :count) == 1
  end

  @tag empty_source_fixture: true
  test "known missing scopes survive republishing and clear only after fresh selected evidence" do
    candidate = F.candidate(F.check(), false)
    publication = F.publication([candidate])
    assert {:ok, _} = Monitoring.inventory(publication, at())
    tick(0)
    first_gap = Repo.one!(MonitoringGap)
    assert first_gap.details["source_key"] == candidate["key"]
    assert {:ok, _} = Monitoring.inventory(Map.put(publication, "inventory_revision", 2), time(2))
    tick(2)
    assert Repo.one!(MonitoringGap).since_at == first_gap.since_at
    tick(5)
    loss = episode()
    assert loss.scope_kind == "coverage"
    opening = Repo.get_by!(Occurrence, monitoring_incident_id: loss.id)
    assert {:ok, {_, _}} = NotificationWorker.begin_attempt(opening.id, time(5))
    assert hd(loss.member_snapshot)["source_key"] == candidate["key"]
    selected = F.publication([F.candidate(F.check())])
    assert {:ok, _} = Monitoring.inventory(selected, time(6))
    assert {:ok, _} = F.activate(selected, time(6))
    assert disposition(F.sample(selected, "UNKNOWN", 1, time(6))) == "current"
    tick(15)
    assert Repo.aggregate(from(i in MonitoringIncident, where: i.status == "open"), :count) == 1
    assert episode().id == loss.id
    assert disposition(F.sample(selected, "OK", 2, time(16))) == "current"
    assert Repo.get!(MonitoringIncident, loss.id).closure_reason == "monitoring_restored"
    terminal = Repo.get_by!(Occurrence, monitoring_incident_id: loss.id, kind: "resolved")
    assert [evidence] = terminal.payload["closing_evidence"]
    assert evidence["coverage_id"] == first_gap.key
    assert evidence["since_at"] == Monitoring.iso(first_gap.since_at)
    assert evidence["source_at"] == Monitoring.iso(time(16))
  end

  test "unbound declarations never invent missing targets and authoritative withdrawal is closure" do
    candidate = F.candidate(F.check(), false)

    unbound =
      candidate
      |> Map.merge(%{
        "key" => "template",
        "scope_resolved" => false,
        "scope_reason" => "Needs a target"
      })
      |> put_in(["outputs", Access.at(0), "target"], nil)

    p = F.publication([candidate, unbound])
    assert {:ok, _} = Monitoring.inventory(p, at())
    tick(0)
    tick(5)
    assert episode().member_count == 1
    loss = episode()

    [id] = loss.active_gap_ids

    assert %{^id => :eligible} =
             MonitoringLoss.decision_gates(loss, [id], time(5), :qualification)

    removed =
      p |> Map.put("inventory_revision", 2) |> put_in(["coverage", "candidates"], [unbound])

    assert {:ok, _} = Monitoring.inventory(removed, time(6))
    assert MonitoringLoss.decision_gates(loss, [id], time(6), :qualification) == %{}
    tick(6)
    assert Repo.get!(MonitoringIncident, loss.id).closure_reason == "scope_withdrawn"
  end

  @tag empty_source_fixture: true
  test "hundreds of missing results produce one group with bounded, complete pagination" do
    candidates = for n <- 1..300, do: F.candidate(F.check("check-#{n}"))
    p = F.publication(candidates)
    assert {:ok, _} = Monitoring.inventory(p, at())
    tick(0)
    tick(8)
    loss = episode()
    assert loss.member_count == 300
    assert length(loss.member_snapshot) == 100
    assert Repo.aggregate(MonitoringNoticeMember, :count) == 300
    assert Repo.aggregate(MonitoringInterruption, :count) == 300
    assert Repo.aggregate(Occurrence, :count) == 1
    assert MonitoringLoss.detail(loss.id, time(8))["members"]["total"] == 300

    assert MonitoringLoss.detail(loss.id, time(8), %{"members_page" => "12"})["members"]["items"]
           |> length() == 25

    assert length(MonitoringLoss.detail(loss.id, time(8))["members"]["items"]) == 25
    opts = %{"mode" => "until_incident_ends", "revision" => 0, "attention_revision" => 1}

    original = Repo.one!(Occurrence)
    switch_destination(original.destination)

    last =
      List.last(
        MonitoringLoss.detail(loss.id, time(8), %{"members_page" => "12"})["members"]["items"]
      )

    assert {:error, :stale} =
             MonitoringLoss.acknowledge(
               loss.id,
               Map.merge(opts, %{"scope" => "selected", "gap_ids" => [Ecto.UUID.generate()]}),
               "Foreign gap",
               time(8)
             )

    assert {:ok, _} =
             MonitoringLoss.acknowledge(
               loss.id,
               Map.merge(opts, %{"scope" => "selected", "gap_ids" => [last["gap_id"]]}),
               "One interruption",
               time(8)
             )

    assert List.last(
             MonitoringLoss.detail(loss.id, time(8), %{"members_page" => "12"})["members"][
               "items"
             ]
           )["acknowledged"]

    assert MonitoringLoss.counts(time(8))["unacknowledged_count"] == 1

    [held, free] =
      Repo.all(from o in Occurrence, where: o.status == "pending", order_by: o.attention_revision)

    assert held.destination == original.destination
    assert free.destination == original.destination
    assert held.payload["member_count"] == 1
    assert hd(held.payload["member_snapshot"])["key"] == last["key"]
    assert free.payload["member_count"] == 299
    assert length(free.payload["member_snapshot"]) == 100

    assert {:gated, ["acknowledgement"], nil} =
             MonitoringLoss.delivery_eligibility(held, episode(), time(8))

    assert :eligible = MonitoringLoss.delivery_eligibility(free, episode(), time(8))

    assert {:ok, _} =
             MonitoringLoss.acknowledge(
               loss.id,
               %{opts | "revision" => 1, "attention_revision" => episode().attention_revision},
               "All current",
               time(8)
             )

    assert length(episode().covered_gap_ids) == 300
    assert MonitoringLoss.counts(time(8))["acknowledged_count"] == 1
  end
end
