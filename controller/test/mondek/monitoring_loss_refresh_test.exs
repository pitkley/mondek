# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.MonitoringLossRefreshTest do
  use Mondek.DataCase, async: false

  alias Mondek.{CorrelationCredit, MonitoringLoss, MonitoringNoticeMember, NotificationWorker}

  @capacity "10000000-0000-4000-8000-000000000001"
  @readiness "10000000-0000-4000-8000-000000000002"
  @backlog "10000000-0000-4000-8000-000000000003"

  setup do
    for {key, value} <- [monitoring_loss_grace_seconds: 5, monitoring_contact_seconds: 1000] do
      previous = Application.get_env(:mondek, key)
      Application.put_env(:mondek, key, value)
      on_exit(fn -> Application.put_env(:mondek, key, previous) end)
    end

    connect()
    :ok
  end

  defp time(seconds), do: DateTime.add(at(), seconds)

  defp sample(id, health, sequence, second) do
    key =
      Map.fetch!(%{@capacity => "capacity", @readiness => "readiness", @backlog => "backlog"}, id)

    timestamp = Monitoring.iso(time(second))

    report =
      measurement(health, sequence, %{
        "assignment_id" => id,
        "started_at" => timestamp,
        "evaluated_at" => timestamp,
        "results" => [
          %{
            "key" => key,
            "health" => health,
            "summary" => "Measurement #{health}",
            "source_at" => timestamp
          }
        ]
      })

    assert disposition(ingest(report, time(second))) == "current"
  end

  defp opening(readiness) do
    sample(@capacity, "UNKNOWN", 1, 1)
    sample(@readiness, readiness, 1, 1)
    sample(@backlog, "OK", 1, 1)
    assert {:ok, _} = MonitoringLoss.reconcile(time(6))
    Repo.one!(Occurrence)
  end

  defp join_readiness do
    sample(@readiness, "UNKNOWN", 2, 7)
    assert {:ok, _} = MonitoringLoss.reconcile(time(13))
    assert Repo.aggregate(Occurrence, :count) == 1
  end

  defp job, do: Repo.one!(from j in Oban.Job, where: j.worker == "Mondek.NotificationWorker")

  defp members(notice) do
    snapshot = notice.payload["member_snapshot"]
    assert length(snapshot) == notice.payload["member_count"]
    Enum.sort(Enum.map(snapshot, & &1["assignment_id"]))
  end

  test "a delayed first attempt names the remaining loss and carries its delivery budget forward" do
    original = opening("OK")
    assert members(original) == [@capacity]
    join_readiness()
    sample(@capacity, "OK", 2, 14)

    previous = Application.fetch_env!(:mondek, :webhook_url)
    on_exit(fn -> Application.put_env(:mondek, :webhook_url, previous) end)
    Application.put_env(:mondek, :webhook_url, previous <> "/other")

    old = Repo.reload!(original)
    queued = Monitoring.change(job(), %{attempt: 3, max_attempts: 7})
    Mondek.NotificationScheduler.record!(old, queued, time(10), ["maintenance"], time(15), false)
    deadline = time(12)
    credit = Repo.get!(CorrelationCredit, original.id)
    Monitoring.change(credit, %{epoch: 2, limit: 7, handover_until: deadline})

    assert {:ok, {next, attempt}} =
             NotificationWorker.begin_attempt(original.id, time(15), queued)

    assert members(next) == [@readiness]
    assert next.id != original.id
    assert next.obligation_id == original.obligation_id
    assert next.message_version == 2
    assert next.gate_revision == old.gate_revision
    assert next.monitoring_incident_id == original.monitoring_incident_id
    assert next.destination == original.destination
    assert next.payload["webhook_delivery"] == original.payload["webhook_delivery"]
    assert next.payload["occurrence_id"] == next.id
    assert attempt.occurrence_id == next.id
    assert Repo.reload!(original).payload == original.payload
    assert Repo.reload!(original).status == "superseded"
    refute Repo.get(CorrelationCredit, original.id)

    assert [[nil, nil]] ==
             Repo.query!("SELECT held_job_id, next_due_at FROM occurrences WHERE id=$1", [
               Ecto.UUID.dump!(original.id)
             ]).rows

    assert %{epoch: 2, spent: 1, limit: 7, handover_until: ^deadline} =
             Repo.get!(CorrelationCredit, next.id)

    assert {:ok, :superseded} = NotificationWorker.begin_attempt(original.id, time(15), queued)
    assert %{attempt: 3, max_attempts: 7} = resumed = job()
    assert resumed.id == queued.id
    assert resumed.args["occurrence_id"] == next.id
    assert Repo.aggregate(Attempt, :count) == 1

    sample(@readiness, "OK", 3, 16)
    terminal = Repo.get_by!(Occurrence, kind: "resolved")
    assert members(terminal) == [@readiness]
    assert [restored] = terminal.payload["closing_evidence"]
    assert restored["stream_id"] == hd(next.payload["member_snapshot"])["stream_id"]
    assert restored["source_at"] == Monitoring.iso(time(16))
  end

  test "a new member joins the first message even when the opening loss is still active" do
    original = opening("OK")
    join_readiness()
    assert {:ok, {next, _}} = NotificationWorker.begin_attempt(original.id, time(14))
    assert members(next) == [@capacity, @readiness]
    assert next.message_version == 2
  end

  test "partial recovery removes a member of the original snapshot before dispatch" do
    original = opening("UNKNOWN")
    assert members(original) == [@capacity, @readiness]
    sample(@capacity, "OK", 2, 7)
    assert {:ok, {next, _}} = NotificationWorker.begin_attempt(original.id, time(8))
    assert members(next) == [@readiness]
    assert next.message_version == 2
  end

  test "maintenance holds the live member until dispatch can refresh the opening" do
    original = opening("UNKNOWN")
    assert {:ok, _} = reviewed_maintenance_fixture(@readiness, 3600, "Collector work", time(7))
    sample(@capacity, "OK", 2, 8)
    queued = job()
    assert {:ok, {:gated, _}} = NotificationWorker.begin_attempt(original.id, time(9), queued)
    refute Repo.exists?(Attempt)
    assert Repo.one!(Occurrence).id == original.id
    assert Repo.get!(CorrelationCredit, original.id).spent == 0
    assert {:ok, _} = reviewed_maintenance_fixture(@readiness, 0, "Work complete", time(10))
    assert {:ok, {next, _}} = NotificationWorker.begin_attempt(original.id, time(11), job())
    assert members(next) == [@readiness]
    assert job().id == queued.id
    assert job().args["occurrence_id"] == next.id
  end

  test "a retry preserves the attempted message after partial recovery" do
    original = opening("UNKNOWN")
    assert {:ok, {sent, attempt}} = NotificationWorker.begin_attempt(original.id, time(6))
    Monitoring.change(attempt, %{status: "failed_or_ambiguous", finished_at: time(7)})
    Monitoring.change(sent, %{status: "retrying"})
    sample(@capacity, "OK", 2, 8)
    assert {:ok, {retry, _}} = NotificationWorker.begin_attempt(sent.id, time(9))
    assert retry.id == original.id
    assert retry.payload == original.payload
    assert Repo.aggregate(Occurrence, :count) == 1
  end

  test "a legacy opening does not prevent subsequent exact work from coalescing" do
    original = opening("OK")
    Repo.delete_all(MonitoringNoticeMember)
    sample(@readiness, "UNKNOWN", 2, 7)
    assert {:ok, _} = MonitoringLoss.reconcile(time(13))
    next = Repo.one!(from o in Occurrence, where: o.id != ^original.id)
    sample(@backlog, "UNKNOWN", 2, 14)
    assert {:ok, _} = MonitoringLoss.reconcile(time(20))
    assert Repo.aggregate(Occurrence, :count) == 2

    assert Repo.aggregate(
             from(m in MonitoringNoticeMember, where: m.occurrence_id == ^next.id),
             :count
           ) == 2
  end

  test "retiring the last pending member releases earlier recoveries too" do
    original = opening("OK")
    on_exit(fn -> Application.put_env(:mondek, :webhook_url, original.destination) end)
    Application.put_env(:mondek, :webhook_url, original.destination <> "/other")
    sample(@readiness, "UNKNOWN", 2, 7)
    sample(@backlog, "UNKNOWN", 2, 7)
    assert {:ok, _} = MonitoringLoss.reconcile(time(13))
    other = Repo.one!(from o in Occurrence, where: o.id != ^original.id)
    sample(@readiness, "OK", 3, 14)
    assert Repo.aggregate(Mondek.MonitoringInterruption, :count) == 3
    sample(@backlog, "OK", 3, 15)
    assert Repo.reload!(other).status == "superseded"
    assert Repo.aggregate(Mondek.MonitoringInterruption, :count) == 1
    assert Repo.one!(MonitoringNoticeMember).occurrence_id == original.id
  end

  test "an unlinked legacy snapshot cannot be replaced from the remaining live gaps" do
    original = opening("UNKNOWN")
    Repo.delete_all(MonitoringNoticeMember)
    sample(@capacity, "OK", 2, 7)
    assert {:ok, {sent, _}} = NotificationWorker.begin_attempt(original.id, time(8))
    assert sent.id == original.id
    assert sent.payload == original.payload
    refute Repo.exists?(MonitoringNoticeMember)
  end
end
