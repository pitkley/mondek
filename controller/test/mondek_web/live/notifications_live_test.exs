# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.NotificationsLiveTest do
  use Mondek.DataCase, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint MondekWeb.Endpoint

  defp notice do
    connect()
    ingest(measurement("CRIT"))
    occurrence = Repo.one!(Occurrence)
    Repo.update_all(Oban.Job, set: [state: "discarded"])
    Monitoring.change(occurrence, %{status: "exhausted"})
  end

  test "same persisted notification has the complete shared body in panel and full page" do
    occurrence = notice()

    for {suffix, surface} <- [{"", "#overview-panel"}, {"/full", "#notification-page"}] do
      {:ok, view, _} = live(build_conn(), "/notifications/#{occurrence.id}#{suffix}")

      for heading <- [
            "Delivery status",
            "Delivery attempts",
            "Retry delivery",
            "Recorded notification"
          ] do
        assert has_element?(
                 view,
                 surface <> if(suffix == "/full", do: " h2", else: " h3"),
                 heading
               )
      end

      assert has_element?(view, surface <> " [data-notification-body]")
      refute has_element?(view, surface <> " [data-batch-size-warning]")
      assert has_element?(view, surface <> " #retry-notification-#{occurrence.id}")
      assert has_element?(view, surface <> " a", "View health incident")
      assert has_element?(view, surface <> " a", "View current result")
      assert has_element?(view, surface <> " td", "Webhook receiver · address hidden")
    end
  end

  test "oversized Routine messages explain individual delivery in both detail surfaces" do
    occurrence = notice()

    Repo.query!(
      """
      INSERT INTO notification_window_members
        (occurrence_id,obligation_id,incident_id,recipient,endpoint,attention_revision,version,
         epoch,partition_key,definition,job_id,first_at,deadline,estimated_bytes,state,oversized)
      SELECT id,obligation_id,incident_id,'ops','sink',attention_revision,message_version,
             1,'key','{}',1,now(),now(),262145,'direct',true
      FROM occurrences WHERE id=$1
      """,
      [Ecto.UUID.dump!(occurrence.id)]
    )

    for {suffix, surface} <- [{"", "#overview-panel"}, {"/full", "#notification-page"}] do
      {:ok, view, _} = live(build_conn(), "/notifications/#{occurrence.id}#{suffix}")
      body = surface <> " [data-notification-body]"
      warning = body <> " [data-batch-size-warning]"
      assert has_element?(view, warning, "destination’s size limit for Routine summaries")
      assert has_element?(view, warning, "Mondek selected individual delivery.")
      assert has_element?(view, body <> " #retry-notification-#{occurrence.id}")
      assert has_element?(view, body <> " a", "View health incident")
    end
  end

  @tag :tmp_dir
  test "mixed destination outcomes agree across panels, pages and the outstanding list", %{
    tmp_dir: dir
  } do
    pid =
      start_supervised!(
        {Bandit, plug: {Mondek.NotificationFanout, self()}, port: 0, ip: {127, 0, 0, 1}}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    Mondek.NotificationFanout.configure(dir, "http://127.0.0.1:#{port}")
    connect()
    Mondek.NotificationComparisonFixture.install!()
    ingest(measurement("CRIT"))
    Mondek.NotificationComparisonFixture.compare!()

    [accepted, retrying] = Repo.all(from o in Occurrence, order_by: o.destination)

    job = fn notice ->
      Repo.one!(from j in Oban.Job, where: fragment("?->>'occurrence_id'", j.args) == ^notice.id)
    end

    assert :ok = Mondek.NotificationWorker.perform(job.(accepted))
    assert {:error, _} = Mondek.NotificationWorker.perform(job.(retrying))

    summary = "1 of 2 delivered · 1 retrying"
    {:ok, listing, _} = live(build_conn(), "/notifications")
    row = "#notification-row-#{retrying.id}"
    assert has_element?(listing, row <> " [data-delivery-summary]", summary)
    assert has_element?(listing, row <> " [data-receiver-id]", "b")
    assert_routes(listing, row)
    assert has_element?(listing, row <> " [data-routing-comparison]", "Preview only.")

    stream = Repo.get_by!(Mondek.ResultStream, result_key: "capacity")

    for suffix <- ["", "/full"] do
      {:ok, view, html} = live(build_conn(), "/notifications/#{retrying.id}#{suffix}")
      refute html =~ "127.0.0.1"
      scope = if suffix == "", do: "#overview-panel", else: "#notification-page"
      event = scope <> " [data-notification-body] [data-delivery-event]"
      assert has_element?(view, event <> " [data-delivery-summary]", summary)
      assert_routes(view, event)
      a = event <> " [data-delivery-destination=a]"
      b = event <> " [data-delivery-destination=b]"
      assert has_element?(view, a <> " summary", "Receiver accepted")
      assert has_element?(view, a <> " a", String.slice(accepted.id, 0, 8))
      assert has_element?(view, b <> " summary", "Retrying")
      assert has_element?(view, b <> " p", "Unused attempt budget")
      assert has_element?(view, b <> " p", "Retry delivery")
      assert has_element?(view, b <> " li", "Direct")

      view |> element(a <> " a") |> render_click()

      assert has_element?(
               view,
               "#overview-panel [data-delivery-destination=a] strong",
               "This notification"
             )

      id = retrying.condition_incident_id || retrying.incident_id
      {:ok, incident, _} = live(build_conn(), "/incidents/health/#{id}#{suffix}")
      scope = if suffix == "", do: "#overview-panel", else: "#incident-page"
      delivery = scope <> " [aria-label='Delivery details']"
      assert has_element?(incident, delivery <> " [data-delivery-summary]", summary)
      assert has_element?(incident, delivery <> " a", "View notification · b")
      assert_routes(incident, delivery)

      assert has_element?(
               incident,
               scope <> " #preview-incident-ack-form input[value=until_incident_ends][checked]"
             )

      {:ok, result, _} = live(build_conn(), "/results/#{stream.id}#{suffix}")
      scope = if suffix == "", do: "#overview-panel", else: "#preview-result-page"
      assert_routes(result, scope <> " [data-result-timeline]")
      assert_routes(result, scope <> " [data-result-notifications]")

      assert has_element?(
               result,
               scope <> " [data-result-timeline] [data-delivery-summary]",
               summary
             )

      assert has_element?(
               result,
               scope <> " [data-result-notifications] [data-delivery-summary]",
               summary
             )
    end

    set_notification_adapter(:off)
    {:ok, paused, _} = live(build_conn(), "/notifications/#{retrying.id}")

    assert has_element?(
             paused,
             "#overview-panel [data-delivery-summary]",
             "1 of 2 delivered · 1 paused"
           )

    set_notification_adapter(:webhook)
    {:ok, resumed, _} = live(build_conn(), "/notifications/#{retrying.id}")
    assert has_element?(resumed, "#overview-panel [data-delivery-summary]", summary)
  end

  @tag :tmp_dir
  test "live routing counts named receipts separately from recovery in both detail surfaces", %{
    tmp_dir: dir
  } do
    alias Mondek.{
      NotificationPolicy,
      NotificationComparisonFixture,
      NotificationProjectPreview,
      NotificationStagingWorker,
      RoutedNotificationWorker,
      NotificationTransactions
    }

    pid =
      start_supervised!(
        {Bandit, plug: {Mondek.NotificationFanout, self()}, port: 0, ip: {127, 0, 0, 1}}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    Mondek.NotificationFanout.configure(dir, "http://127.0.0.1:#{port}")
    connect()
    NotificationComparisonFixture.install!()

    on_exit(fn ->
      NotificationTransactions.reserve(false)
    end)

    manifest = NotificationPolicy.snapshot!(1).manifest
    {:ok, preview} = NotificationProjectPreview.review(%{"manifest" => manifest})
    {:ok, 2} = NotificationPolicy.install(manifest, preview.review_token, 1, "tester", live: true)
    ingest(measurement("CRIT"))

    stage = fn ->
      Repo.all(from j in Oban.Job, where: j.worker == "Mondek.NotificationStagingWorker")
      |> Enum.each(&NotificationStagingWorker.perform/1)
    end

    stage.()
    NotificationComparisonFixture.compare!()
    [accepted, retrying] = Repo.all(from o in Occurrence, order_by: o.destination)

    job = fn row ->
      Repo.one!(
        from j in Oban.Job,
          where:
            j.worker == "Mondek.RoutedNotificationWorker" and
              fragment("?->>'occurrence_id'", j.args) == ^row.id
      )
    end

    assert :ok = RoutedNotificationWorker.perform(job.(accepted))
    assert {:snooze, _} = RoutedNotificationWorker.perform(job.(retrying))
    {:ok, list, _} = live(build_conn(), "/notifications")
    assert has_element?(list, "#notification-routing-health", "Recipient routing active")

    assert has_element?(
             list,
             "#notification-row-#{retrying.id} [data-delivery-summary]",
             "1 of 2 delivered · 1 retrying"
           )

    for {suffix, scope} <- [{"", "#overview-panel"}, {"/full", "#notification-page"}] do
      {:ok, view, html} = live(build_conn(), "/notifications/#{retrying.id}#{suffix}")
      refute html =~ "Preview only."

      assert has_element?(
               view,
               scope <> " [data-routing-comparison] summary",
               "Recipient routing · 2 recipients"
             )

      assert has_element?(
               view,
               scope <> " [data-delivery-summary]",
               "1 of 2 delivered · 1 retrying"
             )

      assert has_element?(view, scope <> " [data-delivery-destination=a] li", "Direct")
      assert has_element?(view, scope <> " [data-delivery-destination=b] summary", "Retrying")
    end

    ingest(measurement("OK", 2))
    stage.()
    recovery = Repo.get_by!(Occurrence, kind: "resolved", destination: "webhook:a")
    {:ok, view, _} = live(build_conn(), "/notifications/#{recovery.id}/full")

    assert has_element?(
             view,
             "#notification-page [data-delivery-summary]",
             "0 of 2 delivered · 2 pending"
           )

    refute has_element?(view, "#notification-page [data-delivery-destination=a] li")
    response = get(build_conn(), "/api/v1/notifications/#{recovery.id}")
    OpenApiSpex.TestAssertions.assert_operation_response(response)

    assert [%{"comparison" => %{"live" => true}, "total" => 2, "delivered" => 0}] =
             json_response(response, 200)["data"]["occurrence"]["delivery_events"]
  end

  @tag :tmp_dir
  test "delivery explains which urgency won over check and output preferences", %{tmp_dir: dir} do
    alias Mondek.{NotificationComparisonFixture, NotificationPolicy, NotificationProjectPreview}

    Mondek.NotificationFanout.configure(dir, "http://127.0.0.1:4567")
    connect()
    NotificationComparisonFixture.install!()
    on_exit(fn -> Mondek.NotificationTransactions.reserve(false) end)

    id = report()["assignment_id"]
    config = Repo.get_by!(Mondek.Configuration, assignment_id: id, generation: 1)

    definition =
      config.definition
      |> Map.put("urgency_admitted", true)
      |> Map.put("urgency", %{"crit" => "immediate"})
      |> put_in(["outputs", Access.at(0), "urgency"], %{"crit" => "routine"})

    Monitoring.change(config, %{definition: definition})

    override = %{
      "id" => "page-disk",
      "source_id" => "controller-fixture-source",
      "check_key" => id,
      "priority" => 10,
      "crit" => "immediate"
    }

    manifest = Map.put(NotificationPolicy.snapshot!(1).manifest, "overrides", [override])
    {:ok, preview} = NotificationProjectPreview.review(%{"manifest" => manifest})
    {:ok, 2} = NotificationPolicy.install(manifest, preview.review_token, 1, "tester", live: true)
    ingest(measurement("CRIT"))

    Repo.all(from j in Oban.Job, where: j.worker == "Mondek.NotificationStagingWorker")
    |> Enum.each(&Mondek.NotificationStagingWorker.perform/1)

    NotificationComparisonFixture.compare!()
    notice = Repo.get_by!(Occurrence, destination: "webhook:a")

    for {suffix, scope} <- [{"", "#overview-panel"}, {"/full", "#notification-page"}] do
      {:ok, view, _} = live(build_conn(), "/notifications/#{notice.id}#{suffix}")

      assert has_element?(
               view,
               scope <> " [data-routing-recipient=ops]",
               "Immediate · Controller override · page-disk · Check requested Immediate · Output requested Routine"
             )
    end

    response = get(build_conn(), "/api/v1/notifications/#{notice.id}")
    OpenApiSpex.TestAssertions.assert_operation_response(response)

    assert [
             %{
               "comparison" => %{
                 "recipients" => [%{"groups" => [%{"choice" => choice, "result" => result}]} | _]
               }
             }
           ] =
             json_response(response, 200)["data"]["occurrence"]["delivery_events"]

    for route <- [choice, result] do
      assert %{
               "origin" => "controller_override",
               "override_id" => "page-disk",
               "urgency" => "immediate",
               "source_check" => "immediate",
               "source_output" => "routine"
             } = route
    end
  end

  defp assert_routes(view, scope) do
    for {recipient, id} <- [{"ops", "a"}, {"support", "b"}] do
      node = scope <> " [data-routing-recipient=#{recipient}]"

      assert has_element?(
               view,
               node,
               "Original choice · Immediate · Installation default · Rule #{recipient}-page · #{id}"
             )

      assert has_element?(view, node, "Latest result · Direct")
    end
  end

  test "a missing transport explains the hold in the panel and full page" do
    smtp = Application.get_env(:mondek, :smtp)

    on_exit(fn ->
      if smtp,
        do: Application.put_env(:mondek, :smtp, smtp),
        else: Application.delete_env(:mondek, :smtp)
    end)

    set_notification_adapter(:smtp)
    Application.put_env(:mondek, :smtp, from: "from@example.invalid", to: "to@example.invalid")
    connect()
    ingest(measurement("CRIT"))
    notice = Repo.one!(Occurrence)

    Application.put_env(:mondek, :notification_adapter, :webhook)
    Application.delete_env(:mondek, :smtp)
    assert {:snooze, 30} = Mondek.NotificationWorker.perform(Repo.one!(Oban.Job))

    for {suffix, surface} <- [{"", "#overview-panel"}, {"/full", "#notification-page"}] do
      {:ok, view, _} = live(build_conn(), "/notifications/#{notice.id}#{suffix}")
      assert has_element?(view, surface <> " td", "Restore its configuration to resume delivery")

      assert has_element?(
               view,
               surface <> " [data-delivery-summary]",
               "0 of 1 delivered · 1 blocked"
             )

      assert has_element?(view, surface <> " [data-delivery-destination]", "Delivery deadline")
      refute has_element?(view, surface <> " td", "Acknowledgement has no scheduled expiry")
    end

    deadline = Repo.reload!(notice).transport_expires_at

    assert {:ok, :expired} =
             Mondek.NotificationWorker.begin_attempt(notice.id, deadline, Repo.one!(Oban.Job))

    {:ok, outstanding, _} = live(build_conn(), "/notifications")
    assert has_element?(outstanding, "#notification-row-#{notice.id}", "Expired")
    assert Monitoring.delivery_inspection(%{}, deadline)["notification_backlog"]["total"] == 1
    snapshot = Monitoring.snapshot(deadline)
    assert snapshot["notification_backlog"]["total"] == 1
    assert Enum.count(snapshot["occurrences"], &(&1["id"] == notice.id)) == 1
    {:ok, history, _} = live(build_conn(), "/notifications?notification_status=expired")
    assert has_element?(history, "#notification-row-#{notice.id}", "Expired")

    for {suffix, surface} <- [{"", "#overview-panel"}, {"/full", "#notification-page"}] do
      {:ok, view, _} = live(build_conn(), "/notifications/#{notice.id}#{suffix}")

      assert has_element?(
               view,
               surface <> " td",
               "The original destination was unavailable past the delivery deadline"
             )

      assert has_element?(
               view,
               surface <> " [data-delivery-summary]",
               "0 of 1 delivered · 1 expired"
             )

      refute has_element?(view, surface <> " #retry-notification-#{notice.id}")
    end

    ingest(measurement("OK", 2))
    {:ok, closed, _} = live(build_conn(), "/notifications")
    refute has_element?(closed, "#notification-row-#{notice.id}")
    assert Repo.reload!(notice).status == "expired"
  end

  test "delivery off keeps history visible and hides retry in both detail routes" do
    occurrence = notice()
    set_notification_adapter(:off)

    {:ok, list, _} = live(build_conn(), "/notifications")
    assert has_element?(list, "#notification-delivery-off", "Notification delivery is off")
    assert has_element?(list, "#notification-row-#{occurrence.id}")

    for {suffix, surface} <- [{"", "#overview-panel"}, {"/full", "#notification-page"}] do
      {:ok, view, _} = live(build_conn(), "/notifications/#{occurrence.id}#{suffix}")
      assert has_element?(view, surface <> " [data-notification-delivery-off]")
      refute has_element?(view, surface <> " #retry-notification-#{occurrence.id}")
    end

    conn =
      build_conn()
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> post("/api/v1/notifications/#{occurrence.id}/retry", Jason.encode!(%{reason: "Retry"}))

    assert json_response(conn, 409)["error"]["code"] == "delivery_disabled"
    response = get(build_conn(), "/api/v1/notifications/#{occurrence.id}") |> json_response(200)
    assert %{"delivery_enabled" => false, "can_retry" => false} = response["data"]["occurrence"]
  end

  test "retry draft survives related result, page presentation and return; inactive action is rejected" do
    occurrence = notice()
    {:ok, view, _} = live(build_conn(), "/notifications/#{occurrence.id}")
    form_id = "#retry-notification-#{occurrence.id}"
    input = "#retry-reason-#{occurrence.id}"
    view |> form(form_id, reason: "Receiver repaired") |> render_change()
    root = live_path(view, "#overview-panel a", "Open as page")
    render_patch(view, root)
    assert has_element?(view, "#notification-page #{input}[value='Receiver repaired']")
    related = live_path(view, "#notification-page a", "View current result")
    render_patch(view, related)
    assert has_element?(view, "#overview-panel #preview-result-collection")

    view
    |> with_target("#investigation-stack")
    |> render_hook("retry_notification", %{
      "entity" => "notification:#{occurrence.id}",
      "_id" => occurrence.id,
      "reason" => "Forged inactive action"
    })

    assert Repo.get!(Occurrence, occurrence.id).status == "exhausted"
    back = live_path(view, "#overview-panel a[data-overview-close]", "Back one level")
    render_patch(view, back)
    send(view.pid, :tick)
    assert has_element?(view, input <> "[value='Receiver repaired']")
    view |> form(form_id, reason: "Receiver repaired") |> render_submit()
    assert Repo.get!(Occurrence, occurrence.id).status == "pending"
    assert has_element?(view, "#notification-delivery [role='status']", "requested")
  end

  test "outstanding is a visible removable chip and free text combines with delivery filters" do
    occurrence = notice()
    {:ok, view, _} = live(build_conn(), "/notifications")
    assert has_element?(view, "#preview-chip-notification_status", "Outstanding")
    assert has_element?(view, "#notification-row-#{occurrence.id}")
    view |> element("a[aria-label='Remove Status filter']") |> render_click()
    assert_patch(view, "/notifications?notification_status=all")
    refute has_element?(view, "#preview-chip-notification_status")
    view |> form("#overview-search", search: "not-a-notification") |> render_submit()
    assert_patch(view, "/notifications?notification_status=all&search=not-a-notification")
    assert has_element?(view, "#notification-empty")
    refute has_element?(view, "#notification-row-#{occurrence.id}")
    assert has_element?(view, "#overview-filter-notification_channel", "Channel")
    assert has_element?(view, "#overview-filter-notification_event", "Event")
  end

  test "receiver credentials never appear in list, detail, or original payload disclosure" do
    occurrence = notice()
    secret = "https://hooks.example.invalid/secret-webhook-token"

    occurrence =
      Repo.insert!(%Occurrence{
        incident_id: occurrence.incident_id,
        attention_revision: occurrence.attention_revision + 1,
        kind: "resolved",
        status: "exhausted",
        inserted_at: Monitoring.now(),
        destination: secret,
        payload: Map.put(occurrence.payload, "webhook_delivery", %{"url" => secret})
      })

    for path <- [
          "/notifications",
          "/notifications/#{occurrence.id}",
          "/notifications/#{occurrence.id}/full"
        ] do
      {:ok, view, _} = live(build_conn(), path)
      refute render(view) =~ "secret-webhook-token"
    end
  end

  test "malformed presentation and unknown identity keep a useful view" do
    notice()
    {:ok, view, _} = live(build_conn(), "/notifications?surface=page&page_entity[]=bad")
    assert has_element?(view, "#notifications-heading")
    {:ok, missing, _} = live(build_conn(), "/notifications/#{Ecto.UUID.generate()}/full")
    assert has_element?(missing, "h1", "Notification not found")
  end

  test "notification identity, receiver and longer attempt history remain complete in both surfaces" do
    base = notice()

    for {receiver, label, n} <- [
          {"mailto:operator@example.invalid", "operator@example.invalid", 1},
          {"webhook:teams-ops", "Webhook · teams-ops", 2},
          {"webhook:teams-backup", "Webhook · teams-backup", 3}
        ] do
      item =
        Repo.insert!(%Occurrence{
          incident_id: base.incident_id,
          kind: "update",
          attention_revision: base.attention_revision + n,
          payload:
            base.payload
            |> Map.put("result_key", "result-#{n}")
            |> Map.put("target", %{
              "kind" => "volume",
              "key" => "volume-#{n}",
              "label" => "Volume #{n}"
            }),
          destination: receiver,
          status: "exhausted",
          inserted_at: Monitoring.now()
        })

      for offset <- 1..7 do
        Repo.insert!(%Attempt{
          occurrence_id: item.id,
          status: "failed_or_ambiguous",
          http_status: 503,
          started_at: DateTime.add(Monitoring.now(), -offset),
          finished_at: Monitoring.now()
        })
      end

      for suffix <- ["", "/full"] do
        {:ok, view, _} = live(build_conn(), "/notifications/#{item.id}#{suffix}")
        assert has_element?(view, "[data-notification-body] td", label)
        refute has_element?(view, "[data-notification-body] [data-delivery-summary]")
        assert has_element?(view, "[data-notification-body]", "Failure update")
        assert has_element?(view, "[data-notification-body]", "Volume #{n}")
        assert has_element?(view, "[data-notification-body]", "result-#{n}")

        rows =
          view
          |> render()
          |> LazyHTML.from_document()
          |> LazyHTML.query("[data-notification-body] .notification-attempt-table tbody tr")
          |> Enum.count()

        assert rows == 7
        if suffix == "", do: assert(has_element?(view, "details", "Earlier attempts (2)"))
      end
    end

    {:ok, view, _} = live(build_conn(), "/notifications?notification_event=update")
    assert has_element?(view, ".notification-matching-count", "3 matching notifications")
    for n <- 1..3, do: assert(has_element?(view, ".notification-table", "Volume #{n}"))
  end

  test "inactive signed retry recovery preserves values but cannot revive remote eligibility" do
    item = notice()
    path = "/notifications/#{item.id}"
    {:ok, view, _} = live(build_conn(), path)
    view |> form("#retry-notification-#{item.id}", reason: "Keep my reason") |> render_change()
    related = live_path(view, "#overview-panel a", "View current result")
    render_patch(view, related)

    snapshot =
      view
      |> element("#investigation-stack-recovery input[name=snapshot]")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("input")
      |> LazyHTML.attribute("value")
      |> hd()

    Monitoring.change(item, %{status: "delivered"})
    {:ok, recovered, _} = live(build_conn(), related)

    recovered
    |> with_target("#investigation-stack")
    |> render_hook("recover_investigation", %{"snapshot" => snapshot})

    recovered |> element("#overview-panel a[data-overview-close]") |> render_click()
    assert has_element?(recovered, "[data-notification-body]", "Receiver accepted")
    refute has_element?(recovered, "#retry-notification-#{item.id}")

    signed =
      recovered
      |> element("#investigation-stack-recovery input[name=snapshot]")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("input")
      |> LazyHTML.attribute("value")
      |> hd()

    assert {:ok, %{states: states}} =
             Phoenix.Token.verify(@endpoint, "investigation-drafts-v1", signed, max_age: 86_400)

    assert states[{"notification", item.id}].retry_drafts[item.id] == "Keep my reason"

    recovered
    |> with_target("#investigation-stack")
    |> render_hook("retry_notification", %{
      "entity" => "notification:#{item.id}",
      "_id" => item.id,
      "reason" => "Forged stale retry"
    })

    assert Repo.get!(Occurrence, item.id).status == "delivered"
    assert has_element?(recovered, "[role=alert]", "no longer eligible")
  end

  test "an exhausted occurrence with active delivery work has no retry action in either surface" do
    item = notice()
    Monitoring.enqueue_notification!(item)

    for suffix <- ["", "/full"] do
      {:ok, view, _} = live(build_conn(), "/notifications/#{item.id}#{suffix}")
      assert has_element?(view, "[data-notification-body]", "Retries exhausted")
      refute has_element?(view, "#retry-notification-#{item.id}")
    end
  end

  test "recovered retry text is bounded and scoped to eligible notifications" do
    alias MondekWeb.NotificationRetry
    id = Ecto.UUID.generate()
    visible = [%{"id" => id, "can_retry" => true}]

    assert NotificationRetry.keep_draft(%{}, visible, id, "Investigating") == %{
             id => "Investigating"
           }

    assert NotificationRetry.keep_draft(%{}, visible, Ecto.UUID.generate(), "Other") == %{}
    assert NotificationRetry.keep_draft(%{}, visible, id, String.duplicate("x", 2_001)) == %{}
    assert NotificationRetry.keep_draft(%{}, visible, id, <<255>>) == %{}

    assert NotificationRetry.keep_draft(%{}, [%{"id" => id, "can_retry" => false}], id, "Other") ==
             %{}
  end

  defp live_path(view, selector, label) do
    view
    |> element(selector, label)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("a")
    |> LazyHTML.attribute("href")
    |> hd()
  end
end
