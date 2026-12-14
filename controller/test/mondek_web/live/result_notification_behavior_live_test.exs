# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.ResultNotificationBehaviorLiveTest do
  use Mondek.DataCase, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias Mondek.{CoverageFixtures, Maintenance, NotificationWorker, ResultStream}
  @endpoint MondekWeb.Endpoint
  @moduletag :empty_source_fixture

  setup do
    start = DateTime.add(Monitoring.now(), -7)

    publication =
      CoverageFixtures.publication([CoverageFixtures.candidate(CoverageFixtures.check())])

    assert {:ok, _} = Monitoring.inventory(publication, start)
    assert {:ok, _} = CoverageFixtures.activate(publication, start)

    sample = fn health, seq ->
      assert disposition(
               CoverageFixtures.sample(publication, health, seq, DateTime.add(start, seq))
             ) == "current"
    end

    %{sample: sample, stream: Repo.one!(ResultStream)}
  end

  defp surfaces(id, verify) do
    for {path, body} <- [
          {"/checks?inspect=result%3A#{id}", "#overview-panel"},
          {"/results/#{id}/full", "#preview-result-page"}
        ] do
      {:ok, view, _} = live(build_conn(), path)
      assert has_element?(view, body <> " a[href*='stream_id=#{id}']", "Schedule maintenance")
      scope = body <> " [data-result-notifications]"
      assert has_element?(view, scope, "Notification behavior")
      verify.(view, scope)
    end
  end

  test "a healthy result shows accepted severity and the exact suppressed recovery on both surfaces",
       %{sample: sample, stream: stream} do
    pid =
      start_supervised!(
        {Bandit,
         plug: {Mondek.TestWebhook, [owner: self(), status: 204]}, port: 0, ip: {127, 0, 0, 1}}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    previous = Application.fetch_env!(:mondek, :webhook_url)
    Application.put_env(:mondek, :webhook_url, "http://127.0.0.1:#{port}/webhook")
    on_exit(fn -> Application.put_env(:mondek, :webhook_url, previous) end)

    for {health, seq} <- Enum.with_index(~w(WARN OK WARN OK WARN), 1), do: sample.(health, seq)
    firing = Repo.one!(from o in Occurrence, where: o.kind == "firing" and o.status == "pending")

    job =
      Repo.one!(from j in Oban.Job, where: fragment("?->>'occurrence_id'", j.args) == ^firing.id)

    assert :ok = NotificationWorker.perform(job)
    assert_receive {:webhook, _, true}
    sample.("OK", 6)

    suppressed =
      Repo.get_by!(Occurrence, kind: "flapping_recovery", incident_id: firing.incident_id)

    surfaces(stream.id, fn view, scope ->
      assert has_element?(view, scope, "Repeated notifications suppressed")
      assert has_element?(view, scope, "Flapping since")
      assert has_element?(view, scope, "1 in this episode")
      assert has_element?(view, scope, "If Critical")
      assert has_element?(view, scope <> " a[href*='#{firing.id}']", "Warning")

      assert has_element?(
               view,
               scope <> " a[href*='#{suppressed.id}']",
               "View latest suppression"
             )

      refute render(element(view, scope)) =~ "127.0.0.1"
      view |> element(scope <> " a", "View latest suppression") |> render_click()
      assert has_element?(view, "#overview-panel [data-notification-body]", "Suppressed")
    end)
  end

  test "ending maintenance leaves the independent acknowledgement visible", %{
    sample: sample,
    stream: stream
  } do
    sample.("WARN", 7)
    now = Monitoring.now()
    incident = Repo.one!(Incident)
    assert {:ok, _} = reviewed_acknowledgement_fixture(incident.id, 600, "Investigating", now)
    assert {:ok, seed} = Maintenance.seed(stream.assignment_id, stream.id, now)
    proposal = Map.put(seed["proposal"], "reason", "Scheduled work")
    assert {:ok, review} = Maintenance.preview(proposal, 1, now)
    assert {:ok, window} = Maintenance.apply(review["review_token"], proposal, now)

    surfaces(stream.id, fn view, scope ->
      assert has_element?(view, scope, "Failure delivery on hold")
      assert has_element?(view, scope, "Maintenance is active until")
      assert has_element?(view, scope, "Acknowledgement is active until")
    end)

    assert {:ok, _} = Maintenance.cancel(window["id"], window["revision"], "Completed")

    surfaces(stream.id, fn view, scope ->
      assert has_element?(view, scope, "Failure delivery on hold")
      refute has_element?(view, scope, "Maintenance is active until")
      assert has_element?(view, scope, "Acknowledgement is active until")
    end)
  end

  test "an installation-wide pause keeps the incident and its controls visible", %{
    sample: sample,
    stream: stream
  } do
    set_notification_adapter(:off)
    sample.("CRIT", 7)
    incident = Repo.one!(Incident)

    surfaces(stream.id, fn view, scope ->
      assert has_element?(view, scope, "Delivery is off")
      assert has_element?(view, scope <> " a[href*='#{incident.id}']", "View related incident")
      refute has_element?(view, scope, "Last accepted failure")
    end)
  end
end
