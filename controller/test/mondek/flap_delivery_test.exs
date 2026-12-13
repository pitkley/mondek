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

  defp sample(health, second) do
    now = DateTime.add(at(), second, :second)
    time = Monitoring.iso(now)

    r =
      measurement(health, second + 1, %{"evaluated_at" => time, "started_at" => time})
      |> put_in(["results", Access.at(0), "source_at"], time)

    assert disposition(ingest(r, now)) == "current"
    Repo.one(from o in Occurrence, where: o.inserted_at == ^now and not is_nil(o.incident_id))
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

  test "accepted severity survives recovery, escalates once and reports stable failure" do
    start = start_flapping()
    assert %{"kind" => "firing", "flapping" => %{"event" => "started"}} = deliver(start)
    suppressed(sample("OK", 5))
    suppressed(sample("WARN", 6))
    assert %{"kind" => "update", "health" => "CRIT"} = deliver(sample("CRIT", 7))
    suppressed(sample("OK", 8))
    suppressed(sample("CRIT", 9))
    assert Repo.aggregate(Incident, :count) == 5
    assert is_nil(sample("CRIT", 3700))
    for t <- 3701..3708, do: assert(is_nil(sample("CRIT", t)))

    final =
      sample("CRIT", 3709)

    assert %{"flapping" => %{"event" => "ended", "health" => "CRIT", "suppressed_count" => 4}} =
             deliver(final)

    assert %{"kind" => "resolved"} = deliver(sample("OK", 3710))
  end

  test "stable healthy notification belongs to the last closed incident" do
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

  test "a start follows a new incident when the entire cycle precedes dispatch" do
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

    assert %{"kind" => "resolved", "flapping" => %{"suppressed" => false}} =
             deliver(sample("OK", 5))

    assert :ok = FlappingPolicy.save("observe", 1)
    refute deliver(sample("WARN", 6))["flapping"]
    refute deliver(sample("OK", 7))["flapping"]
  end
end
