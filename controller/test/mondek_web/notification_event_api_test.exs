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

  defp read(path) do
    conn = get(build_conn(), "/api/v1" <> path)
    data = json_response(conn, 200)["data"]
    assert_operation_response(conn)
    refute conn.resp_body =~ "127.0.0.1"
    data
  end
end
