# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.NotificationDecisionsTest do
  use Mondek.DataCase, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Plug.Conn
  import OpenApiSpex.TestAssertions
  alias Mondek.{ChoiceFixture, NotificationSelection}
  @endpoint MondekWeb.Endpoint
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    receiver =
      start_supervised!(
        {Bandit, plug: {Mondek.NotificationFanout, self()}, ip: {127, 0, 0, 1}, port: 0}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(receiver)
    c = ChoiceFixture.setup_choice(dir, "http://127.0.0.1:#{port}")

    assert {:ok, [_]} =
             Mondek.ChoiceSource.stage_choices(c.event, [ChoiceFixture.group()], 0, 1)

    [[generation]] = Repo.query!("SELECT id FROM notification_selections").rows

    assert {:ok, :ok} =
             Repo.transaction(fn -> NotificationSelection.choose!(generation, "silent") end)

    [[id]] = Repo.query!("SELECT id FROM notification_omissions").rows
    Map.put(c, :omission, id)
  end

  defp api(action, params, status \\ 200) do
    conn =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> post("/api/v1/notification-project/" <> action, Jason.encode!(params))

    body = json_response(conn, status)
    assert_operation_response(conn)
    refute conn.resp_body =~ "grants"
    refute conn.resp_body =~ "127.0.0.1"
    body
  end

  test "silent choice, actor-bound review, one audit and one real receiver", c do
    assert %{"items" => [%{"destination" => "a", "status" => "skipped", "delivery" => nil}]} =
             api("decisions", %{"filter" => "skipped"})

    body = %{"omission" => c.omission}
    review = api("review-send-now", body)
    assert review["maximum"] == 1
    token = review["review_token"]

    assert {:error, :stale} =
             Mondek.NotificationDecisions.apply_review(c.omission, token, "Other")

    apply = Map.put(body, "review_token", token)
    assert %{"status" => "reserved", "reserved" => 1} = api("send-now", apply)
    api("send-now", apply, 409)
    assert [["Local operator"]] = Repo.query!("SELECT actor FROM notification_rescues").rows
    deliver()

    assert %{"items" => [%{"destination" => "a", "delivery" => "delivered"}]} =
             api("decisions", %{"filter" => "delivered"})
  end

  test "ending a hold does not revive an earlier review", c do
    body = %{"omission" => c.omission}
    review = api("review-send-now", body)

    for mode <- ["until_incident_ends", "end"] do
      i = Repo.one!(Incident)

      assert {:ok, _} =
               Monitoring.acknowledge(
                 i.id,
                 %{
                   "mode" => mode,
                   "revision" => i.acknowledgement_revision,
                   "attention_revision" => i.attention_revision
                 },
                 "Checking",
                 at()
               )
    end

    api("send-now", Map.put(body, "review_token", review["review_token"]), 409)
    assert [] = Repo.query!("SELECT FROM notification_rescues").rows
  end

  test "automatic fallback invalidates a reviewed rescue without a second decision", c do
    body = %{"omission" => c.omission}
    review = api("review-send-now", body)

    assert {:ok, sends} =
             Mondek.ChoiceSource.stage_choices(c.event, [ChoiceFixture.group()], 1, 1)

    assert Enum.count(sends, &(&1.destination == "webhook:a")) == 1
    assert [[1]] = Repo.query!("SELECT count(*) FROM notification_selections").rows

    api("send-now", Map.put(body, "review_token", review["review_token"]), 409)
    assert [] = Repo.query!("SELECT FROM notification_rescues").rows
  end

  test "a silence without an occurrence can be reviewed and reserved from Notifications" do
    {:ok, view, html} = live(build_conn(), "/notifications/decisions?filter=skipped")
    assert html =~ "No automatic reminder"

    assert view |> element("button", "Review send-now") |> render_click() =~
             "Reserve up to 1 immediate delivery"

    assert view |> element("button", "Send now") |> render_click() =~ "Delivery reserved"
    deliver()
  end

  defp deliver do
    row = Repo.one!(from o in Occurrence, where: o.destination == "webhook:a")

    job =
      Repo.one!(
        from j in Oban.Job,
          where:
            j.worker == "Mondek.RoutedNotificationWorker" and
              fragment("?->>'occurrence_id'=?", j.args, ^row.id)
      )

    Mondek.RoutedNotificationWorker.perform(job)
    assert_receive {:received, "/a", _}
    refute_receive {:received, "/a", _}
  end
end
