# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationBehaviorTest do
  use Mondek.DataCase, async: false
  alias Mondek.{NotificationBehavior, ResultStream}

  setup do
    connect()
    %{stream: Repo.get_by!(ResultStream, result_key: "capacity")}
  end

  defp behavior(stream) do
    [row] =
      NotificationBehavior.for_result(Monitoring.stream_inspection(stream.id, at()), at()).recipients

    row
  end

  test "an exhausted delivery cannot become the explanation for a later unrelated failure", %{
    stream: stream
  } do
    ingest(measurement("CRIT"))
    notice = Repo.one!(Occurrence)
    Monitoring.change(notice, %{status: "exhausted"})
    assert behavior(stream).headline == "Delivery attempts exhausted"

    # Frozen terminal work can outlive the incident. Opening another one
    # while delivery is disabled must not attach old history to the new work.
    Repo.insert!(%Attempt{
      occurrence_id: notice.id,
      status: "failed_or_ambiguous",
      started_at: at(),
      finished_at: at()
    })

    ingest(measurement("OK", 2))
    resolved = Repo.get_by!(Occurrence, kind: "resolved")
    Monitoring.change(resolved, %{status: "exhausted"})
    set_notification_adapter(:off)
    ingest(measurement("WARN", 3))
    Application.put_env(:mondek, :notification_adapter, :webhook)
    row = behavior(stream)
    assert row.headline == "Incident open"
    assert row.latest.id == resolved.id
    assert row.latest.status == "exhausted"
    refute row.incident_id == notice.incident_id
    refute row.accepted
  end

  test "maintenance can hold failures without claiming to hold a recovery", %{stream: stream} do
    ingest(measurement("CRIT"))
    notice = Repo.one!(Occurrence)
    assert {:ok, {_, _}} = Mondek.NotificationWorker.begin_attempt(notice.id, at())
    {:ok, seed} = Mondek.Maintenance.seed(stream.assignment_id, nil, at())
    proposal = Map.put(seed["proposal"], "reason", "Scheduled work")
    {:ok, review} = Mondek.Maintenance.preview(proposal, 1, at())
    {:ok, _} = Mondek.Maintenance.apply(review["review_token"], proposal, at())
    ingest(measurement("OK", 2))
    row = behavior(stream)
    assert row.headline == "Notification queued"
    assert Enum.any?(row.reasons, &String.contains?(&1, "Maintenance is active"))
    assert Enum.any?(row.reasons, &String.contains?(&1, "do not delay"))
    assert {:ok, {_, _}} = Mondek.NotificationWorker.begin_attempt(row.latest.id, at())
  end

  test "only an accepted failure establishes coverage even after many transitions", %{
    stream: stream
  } do
    reports =
      for i <- 1..18 do
        time = Monitoring.iso(DateTime.add(at(), i - 19))

        measurement(if(rem(i, 2) == 1, do: "WARN", else: "CRIT"), i, %{
          "evaluated_at" => time,
          "started_at" => time
        })
        |> put_in(["results", Access.at(0), "source_at"], time)
      end

    assert {:ok, _} = Monitoring.ingest(envelope(reports), at())
    current = Repo.one!(from o in Occurrence, where: o.status == "pending")
    row = behavior(stream)
    assert row.latest.id == current.id
    assert row.flap.critical =~ "allows"
    assert row.flap.suppressed == 0
    refute row.accepted
    refute Repo.exists?(Attempt)
  end
end
