# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.NotificationEventAPITest do
  use Mondek.DataCase, async: false
  import Phoenix.ConnTest
  import OpenApiSpex.TestAssertions
  @endpoint MondekWeb.Endpoint

  @tag :tmp_dir
  test "notification detail expands the same intent as list and incident summaries", %{
    tmp_dir: dir
  } do
    pid =
      start_supervised!(
        {Bandit, plug: {Mondek.NotificationFanout, self()}, port: 0, ip: {127, 0, 0, 1}}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    Mondek.NotificationFanout.configure(dir, "http://127.0.0.1:#{port}")
    connect()
    ingest(measurement("CRIT"))
    Enum.each(Repo.all(Oban.Job), &Mondek.NotificationWorker.perform/1)
    [first, second] = Repo.all(from o in Occurrence, order_by: o.destination)
    occurrence = read("/notifications/#{second.id}")["occurrence"]
    assert occurrence["obligation_id"] == second.obligation_id
    assert occurrence["message_version"] == second.message_version
    assert Map.fetch!(occurrence, "attention_revision") == second.attention_revision
    assert occurrence["destination_id"] == "b"
    assert [event] = occurrence["delivery_events"]
    refute Map.has_key?(event, "comparison")
    assert %{"total" => 2, "delivered" => 1, "summary" => "1 of 2 delivered · 1 retrying"} = event

    assert [
             %{
               "id" => "a",
               "status" => "delivered",
               "messages" => [%{"attempts" => [%{"status" => "accepted"}]}]
             },
             %{
               "id" => "b",
               "status" => "retrying",
               "messages" => [%{"attempts" => [%{"status" => "failed_or_ambiguous"}]}]
             }
           ] = event["destinations"]

    summary = Map.delete(event, "destinations")

    for path <- [
          "/notifications?notification_status=all",
          "/incidents/health/#{first.condition_incident_id || first.incident_id}"
        ] do
      rows = read(path)["occurrences"]
      assert length(rows) == 2
      for row <- rows, do: assert(row["delivery_events"] == [summary])
    end
  end

  @tag :tmp_dir
  test "operator comparison separates choices from grants, holds and actual receipts", %{
    tmp_dir: dir
  } do
    Mondek.NotificationFanout.configure(dir)
    connect()
    Mondek.NotificationComparisonFixture.install!()
    ingest(measurement("CRIT"))
    notice = Repo.get_by!(Occurrence, destination: "webhook:a")
    path = "/notifications/#{notice.id}"

    assert [%{"comparison" => %{"status" => "pending", "recipients" => []}}] =
             read(path)["occurrence"]["delivery_events"]

    Mondek.NotificationComparisonFixture.compare!()
    [event] = read(path)["occurrence"]["delivery_events"]

    assert %{
             "total" => 2,
             "delivered" => 0,
             "comparison" => %{
               "policy_revision" => 1,
               "checked_revision" => 1,
               "status" => "compared",
               "recipients" => [ops, support]
             }
           } = event

    assert %{
             "recipient" => "ops",
             "groups" => [
               %{"fact_count" => 1, "choice" => choice, "result" => %{"status" => "direct"}}
             ]
           } = ops

    assert %{
             "urgency" => "immediate",
             "origin" => "installation_default",
             "rule_id" => "ops-page",
             "destinations" => ["a"]
           } = choice

    assert %{"recipient" => "support", "groups" => [%{"choice" => %{"destinations" => ["b"]}}]} =
             support

    assert {:ok, "pending"} =
             Mondek.NotificationRestrictions.deny(Ecto.UUID.generate(), "ops", "*", "operator")

    assert {:ok, _} =
             reviewed_acknowledgement_fixture(notice.incident_id, 600, "Hold", DateTime.utc_now())

    Mondek.NotificationComparisonFixture.compare!()
    [after_hold] = read(path)["occurrence"]["delivery_events"]

    assert %{
             "total" => 2,
             "delivered" => 0,
             "comparison" => %{
               "recipients" => [
                 %{
                   "recipient" => "ops",
                   "groups" => [
                     %{
                       "choice" => ^choice,
                       "result" => %{"status" => "blocked", "reason" => "no_current_grant"}
                     }
                   ]
                 },
                 %{
                   "recipient" => "support",
                   "gates" => ["acknowledgement"],
                   "groups" => [%{"result" => %{"status" => "held", "destinations" => []}}]
                 }
               ]
             }
           } = after_hold

    for path <- [
          "/notifications?notification_status=all",
          "/results/#{notice.payload["stream_id"]}/inspection",
          "/incidents/health/#{notice.incident_id}"
        ],
        row <- read(path)["occurrences"] do
      assert row["delivery_events"] == [Map.delete(after_hold, "destinations")]
    end
  end

  @tag :tmp_dir
  test "recovery events carry a typed native outcome without inventing a route", %{tmp_dir: dir} do
    Mondek.NotificationFanout.configure(dir)
    connect()
    Mondek.NotificationComparisonFixture.install!()
    ingest(measurement("CRIT"))

    for notice <- Repo.all(Occurrence),
        do: Mondek.NotificationWorker.begin_attempt(notice.id, at())

    ingest(measurement("OK", 2))
    Mondek.NotificationComparisonFixture.compare!()
    recovery = Repo.get_by!(Occurrence, destination: "webhook:a", kind: "resolved")

    assert [%{"comparison" => %{"status" => "not_compared", "recipients" => recipients}}] =
             read("/notifications/#{recovery.id}")["occurrence"]["delivery_events"]

    assert length(recipients) == 2

    for row <- recipients,
        do:
          assert(
            [%{"choice" => nil, "result" => %{"status" => "not_compared", "destinations" => []}}] =
              row["groups"]
          )
  end

  defp read(path) do
    conn = get(build_conn(), "/api/v1" <> path)
    data = json_response(conn, 200)["data"]
    assert_operation_response(conn)
    refute conn.resp_body =~ "127.0.0.1"
    data
  end
end
