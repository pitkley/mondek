# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.LegacyRecoveryTest do
  use Mondek.DataCase, async: false
  import Phoenix.ConnTest
  import Plug.Conn
  import OpenApiSpex.TestAssertions

  alias Mondek.{
    CorrelationCredit,
    LegacyRecovery,
    NotificationAdoption,
    NotificationComparisonFixture,
    NotificationFanout,
    NotificationPolicy,
    NotificationProjectPreview,
    NotificationRestrictions,
    NotificationTransactions,
    NotificationWorker,
    ResultStream
  }

  @endpoint MondekWeb.Endpoint
  @moduletag :tmp_dir

  def init(owner), do: owner

  def call(conn, owner) do
    {:ok, bytes, conn} = read_body(conn)
    [id] = get_req_header(conn, "x-mondek-occurrence")
    send(owner, {:delivery, conn.request_path, id, Jason.decode!(bytes)})
    send_resp(conn, 204, "")
  end

  setup %{tmp_dir: dir} do
    pid = start_supervised!({Bandit, plug: {__MODULE__, self()}, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    NotificationFanout.configure(dir, "http://127.0.0.1:#{port}")
    NotificationFanout.select(["a"])
    connect()
    NotificationComparisonFixture.install!()

    saved =
      for key <- [:routed_notifications, :monitoring_loss_grace_seconds],
          do: {key, Application.fetch_env(:mondek, key)}

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          :error -> Application.delete_env(:mondek, key)
          {:ok, v} -> Application.put_env(:mondek, key, v)
        end
      end

      NotificationTransactions.reserve(false)
    end)

    Application.put_env(:mondek, :routed_notifications, true)
    Application.put_env(:mondek, :monitoring_loss_grace_seconds, 5)
    :ok
  end

  defp review do
    manifest = NotificationPolicy.snapshot!(1).manifest

    assert {:ok, %{valid: true} = result} =
             NotificationProjectPreview.review(%{"manifest" => manifest})

    result
  end

  defp activate(preview) do
    NotificationPolicy.install(
      NotificationPolicy.snapshot!(1).manifest,
      preview.review_token,
      1,
      "ops",
      live: true
    )
  end

  defp job(row) do
    Repo.one!(
      from j in Oban.Job,
        where:
          j.worker == "Mondek.NotificationWorker" and
            fragment("?->>'occurrence_id'=?", j.args, ^row.id)
    )
  end

  defp command(step, row, action, token \\ nil, status \\ 200) do
    request = %{"id" => row.id, "action" => action}
    request = if token, do: Map.put(request, "review_token", token), else: request

    conn =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> post(
        "/api/v1/notification-project/" <> step <> "-legacy-recovery",
        Jason.encode!(request)
      )

    result = json_response(conn, status)
    assert_operation_response(conn)
    result
  end

  defp legacy_recovery do
    ingest(measurement("WARN"))
    open = Repo.one!(Occurrence)
    assert :ok = NotificationWorker.perform(job(open))
    owner = open.condition_incident_id || open.incident_id
    assert_receive {:delivery, "/a", _, %{"incident" => %{"id" => ^owner}}}
    assert {:ok, 2} = activate(review())
    ingest(measurement("OK", 2))
    close = Repo.one!(from o in Occurrence, where: o.kind == "resolved")
    assert {:snooze, 30} = NotificationWorker.perform(job(close))
    assert NotificationAdoption.outstanding?()
    close
  end

  test "reviewed recovery preserves the legacy identity, credits and original receiver without replaying legacy bytes" do
    close = legacy_recovery()
    id = close.id

    assert %{
             "recipient" => "ops",
             "destination" => "a",
             "contributors" => 1,
             "review_token" => token
           } = command("review", close, "recover")

    assert {:snooze, 30} = NotificationWorker.perform(job(close))

    assert {:error, :stale_review} =
             LegacyRecovery.resolve(id, "recover", token, "different actor")

    command("resolve", close, "abandon", token, 409)
    assert %{"status" => "pending"} = command("resolve", close, "recover", token)
    command("resolve", close, "recover", token, 409)
    {:ok, removal} = NotificationPolicy.review_removal()

    assert {:error, :outstanding_endpoint} =
             NotificationPolicy.remove(removal.review_token, 2, "ops", live: true)

    assert :ok = NotificationWorker.perform(job(close))

    assert_receive {:delivery, "/a", ^id,
                    %{"kind" => "resolved", "contributors" => [%{"output_key" => "capacity"}]} =
                      body}

    assert body["incident"] == %{"id" => close.incident_id}
    assert body["fact_id"] == close.id
    refute Map.has_key?(body, "incident_id")
    refute Map.has_key?(body, "observation_id")
    assert Repo.reload!(close).payload == close.payload
    assert %{epoch: 1, spent: 1} = Repo.get!(CorrelationCredit, id)
    refute NotificationAdoption.outstanding?()
    assert :ok = NotificationWorker.perform(job(close))
    refute_receive {:delivery, _, _, _}
  end

  test "a template that hid the incident ID does not authorize disclosing it at cutover" do
    config = Application.fetch_env!(:mondek, :notification_destinations)
    template = %{"alert" => "alarm"}
    hidden = put_in(config.webhook.destinations["a"].template, template)
    Application.put_env(:mondek, :notification_destinations, hidden)
    Application.put_env(:mondek, :webhook, hidden.webhook)
    ingest(measurement("WARN"))
    open = Repo.one!(Occurrence)
    assert :ok = NotificationWorker.perform(job(open))
    assert_receive {:delivery, "/a", _, ^template}

    Application.put_env(:mondek, :notification_destinations, config)
    Application.put_env(:mondek, :webhook, config.webhook)
    assert {:ok, 2} = activate(review())
    ingest(measurement("OK", 2))
    close = Repo.one!(from o in Occurrence, where: o.kind == "resolved")
    token = command("review", close, "recover")["review_token"]
    command("resolve", close, "recover", token)
    assert :ok = NotificationWorker.perform(job(close))
    assert_receive {:delivery, "/a", _, %{"kind" => "resolved"} = body}
    refute Map.has_key?(body, "incident")
    refute inspect(body) =~ open.incident_id
  end

  test "revocation after recovery approval blocks admission until audited abandonment" do
    close = legacy_recovery()
    token = command("review", close, "recover")["review_token"]
    command("resolve", close, "recover", token)
    stream = Repo.get_by!(ResultStream, result_key: "capacity")

    assert {:ok, "pending"} =
             NotificationRestrictions.deny(
               Ecto.UUID.generate(),
               "ops",
               "output:" <> stream.id,
               "ops"
             )

    assert {:snooze, 30} = NotificationWorker.perform(job(close))
    assert %{spent: 0} = Repo.get!(CorrelationCredit, close.id)
    token = command("review", close, "abandon")["review_token"]
    assert %{"status" => "abandoned"} = command("resolve", close, "abandon", token)
    assert :ok = NotificationWorker.perform(job(close))
    refute_receive {:delivery, _, _, _}
    refute NotificationAdoption.outstanding?()

    assert [["abandon", "Local operator"], ["recover", "Local operator"]] ==
             Repo.query!(
               "SELECT action,actor FROM notification_legacy_recoveries ORDER BY action"
             ).rows
  end

  test "lost authority between review and confirmation never permits legacy disclosure" do
    close = legacy_recovery()
    token = command("review", close, "recover")["review_token"]

    assert {:ok, "pending"} =
             NotificationRestrictions.deny(Ecto.UUID.generate(), "ops", "*", "ops")

    command("resolve", close, "recover", token, 409)
    assert {:snooze, 30} = NotificationWorker.perform(job(close))
    assert [] == Repo.query!("SELECT FROM notification_legacy_recoveries").rows
  end

  defp shared do
    stream = Repo.get_by!(ResultStream, result_key: "capacity")

    condition = %{"namespace" => "test", "key" => "shared", "label" => "Private title"}
    Monitoring.change(stream, %{condition: condition})
    config = Repo.get_by!(Mondek.Configuration, assignment_id: stream.assignment_id)
    definition = put_in(config.definition, ["outputs", Access.at(0), "condition"], condition)
    Monitoring.change(config, %{definition: definition})
  end

  test "shared unsent work blocks activation and each blocker appears before adoption" do
    shared()
    earlier = review()
    ingest(measurement("WARN"))
    preview = review()
    assert preview.legacy_work.blocks_activation
    assert preview.legacy_work.guidance =~ "Acknowledgement or maintenance"

    assert [%{owner_kind: "condition", blocks_activation: true, id: id}] =
             preview.legacy_work.items

    assert Repo.get!(Occurrence, id).condition_incident_id
    assert {:error, :unsent_legacy_work} = activate(earlier)
    refute NotificationPolicy.live?()
  end

  test "an attempted shared recovery projects only its authorized contributor" do
    shared()
    close = legacy_recovery()
    assert close.condition_incident_id
    token = command("review", close, "recover")["review_token"]
    command("resolve", close, "recover", token)
    assert :ok = NotificationWorker.perform(job(close))
    assert_receive {:delivery, "/a", _, %{"kind" => "resolved", "count" => 1} = body}
    assert body["incident"] == %{"id" => close.condition_incident_id}
    refute inspect(body) =~ "Private title"
    refute NotificationAdoption.outstanding?()
  end

  defp sample_all(health, sequence) do
    now = if health == "OK", do: DateTime.add(at(), 8), else: at()
    timestamp = Monitoring.iso(now)

    for a <- Repo.all(Assignment) do
      r =
        measurement(health, sequence, %{
          "assignment_id" => a.id,
          "evaluated_at" => timestamp,
          "started_at" => timestamp
        })
        |> put_in(["results", Access.at(0), "key"], hd(a.expected_keys))
        |> put_in(["results", Access.at(0), "source_at"], timestamp)

      assert disposition(ingest(r, now)) == "current"
    end
  end

  test "a monitoring recovery exposes its granted runner without the legacy outage snapshot" do
    sample_all("UNKNOWN", 1)
    assert {:ok, _} = Mondek.MonitoringLoss.reconcile(DateTime.add(at(), 6))
    opening = Repo.one!(Occurrence)
    now = DateTime.add(at(), 6)
    assert {:ok, {_, attempt}} = NotificationWorker.begin_attempt(opening.id, now)
    Monitoring.change(attempt, %{status: "accepted", finished_at: now})
    Monitoring.change(Repo.reload!(opening), %{status: "delivered", delivered_at: now})
    assert {:ok, 2} = activate(review())
    sample_all("OK", 2)
    close = Repo.one!(from o in Occurrence, where: o.kind == "resolved")
    token = command("review", close, "recover")["review_token"]
    command("resolve", close, "recover", token)
    assert :ok = NotificationWorker.perform(job(close))

    assert_receive {:delivery, "/a", _,
                    %{"kind" => "monitoring_restored", "contributors" => [%{"kind" => "runner"}]} =
                      body}

    assert body["incident"] == %{"id" => opening.monitoring_incident_id}
    refute Map.has_key?(body, "member_snapshot")
    refute NotificationAdoption.outstanding?()
  end

  test "concurrent confirmations can consume a legacy recovery review only once" do
    close = legacy_recovery()
    {:ok, review} = LegacyRecovery.review(close.id, "recover", "ops")

    tasks =
      for _ <- 1..2,
          do:
            Task.async(fn ->
              LegacyRecovery.resolve(close.id, "recover", review.review_token, "ops")
            end)

    results = Task.await_many(tasks)
    assert Enum.count(results, &match?({:ok, %{status: "pending"}}, &1)) == 1
    assert {:error, :not_recoverable} in results
    assert :ok = NotificationWorker.perform(job(close))
    assert_receive {:delivery, "/a", _, _}
    assert :ok = NotificationWorker.perform(job(close))
    refute_receive {:delivery, _, _, _}
  end

  test "an unsent monitoring outage also blocks activation" do
    earlier = review()
    sample_all("UNKNOWN", 1)
    assert {:ok, _} = Mondek.MonitoringLoss.reconcile(DateTime.add(at(), 6))
    preview = review()
    assert preview.legacy_work.blocks_activation
    assert preview.legacy_work.guidance =~ "Acknowledgement or maintenance"
    assert [%{owner_kind: "monitoring", blocks_activation: true}] = preview.legacy_work.items
    assert {:error, :unsent_legacy_work} = activate(earlier)
    refute NotificationPolicy.live?()
  end
end
