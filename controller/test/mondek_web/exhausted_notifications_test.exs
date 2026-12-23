# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.ExhaustedNotificationsTest do
  use Mondek.DataCase, async: false
  import Phoenix.ConnTest
  import Plug.Conn
  import OpenApiSpex.TestAssertions

  alias Mondek.{
    CorrelationCredit,
    ExhaustedNotifications,
    NotificationComparisonFixture,
    NotificationFanout,
    NotificationPolicy,
    NotificationProjectPreview,
    NotificationQualification,
    NotificationRestrictions,
    NotificationTransactions
  }

  @endpoint MondekWeb.Endpoint
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    NotificationFanout.configure(dir)
    connect()
    NotificationComparisonFixture.install!()

    saved =
      for key <- [:routed_notifications, :notification_max_attempts],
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
    Application.put_env(:mondek, :notification_max_attempts, 1)
    project = NotificationPolicy.snapshot!(1).manifest
    assert {:ok, 2} = install(project)
    assert disposition(ingest(measurement("CRIT"))) == "current"
    [[event]] = Repo.query!("SELECT event_id::text FROM notification_decision_work").rows
    assert {:ok, [a, b]} = NotificationQualification.stage(event)
    %{a: a, b: b, event: event, project: project}
  end

  defp install(project) do
    assert {:ok, %{valid: true} = review} =
             NotificationProjectPreview.review(%{"manifest" => project})

    NotificationPolicy.install(project, review.review_token, review.revision, "ops", live: true)
  end

  defp send_attempt(row, result) do
    assert {:ok, {_, attempt, bytes}} = NotificationQualification.admit_routed(row.id)
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, result)
    bytes
  end

  defp exhaust(row) do
    bytes = send_attempt(row, :failed)
    assert {:ok, :exhausted} = NotificationQualification.admit_routed(row.id)
    bytes
  end

  defp command(step, row, action, token \\ nil, status \\ 200) do
    request = %{"id" => row.id, "action" => action}
    request = if token, do: Map.put(request, "review_token", token), else: request

    conn =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> post("/api/v1/notification-project/" <> step <> "-exhausted", Jason.encode!(request))

    result = json_response(conn, status)
    assert_operation_response(conn)
    refute conn.resp_body =~ "example.invalid"
    result
  end

  test "retry requires a fresh review for each epoch and keeps the original message", %{a: a} do
    original = exhaust(a)
    assert [%{id: id, status: "exhausted", deadline: nil}] = NotificationQualification.issues()
    assert id == a.id

    assert %{"new_budget" => 1, "epoch" => 1, "spent" => 1, "review_token" => token} =
             command("review", a, "retry")

    command("resolve", a, "abandon", token, 409)

    assert {:error, :stale_review} =
             ExhaustedNotifications.resolve(id, "retry", token, "someone else")

    assert %{"id" => ^id, "status" => "pending"} = command("resolve", a, "retry", token)
    assert %{epoch: 2, limit: 1, spent: 0} = Repo.get!(CorrelationCredit, id)

    assert [%{queue: queue}] =
             Repo.all(
               from j in Oban.Job,
                 where: j.state == "available" and fragment("?->>'occurrence_id'=?", j.args, ^id)
             )

    assert queue =~ "notification_immediate"
    assert exhaust(a) == original
    command("resolve", a, "retry", token, 409)
    assert %{epoch: 2, spent: 1} = Repo.get!(CorrelationCredit, id)

    assert [["retry", "Local operator", 1, 1, 1]] =
             Repo.query!(
               "SELECT action,actor,epoch,spent,new_budget FROM notification_exhaustion_actions"
             ).rows
  end

  test "a denial after review prevents retry but permits audited abandonment", %{a: a} do
    exhaust(a)
    token = command("review", a, "retry")["review_token"]

    assert {:ok, "pending"} =
             NotificationRestrictions.deny(
               Ecto.UUID.generate(),
               a.projection["recipient"],
               "*",
               "ops"
             )

    command("resolve", a, "retry", token, 409)
    command("review", a, "retry", nil, 409)
    assert %{epoch: 1, spent: 1} = Repo.get!(CorrelationCredit, a.id)
    token = command("review", a, "abandon")["review_token"]
    assert %{"status" => "abandoned"} = command("resolve", a, "abandon", token)
    assert {:ok, :ended} = NotificationQualification.admit_routed(a.id)
  end

  test "only an audited terminal abandonment settles the debt, with one recovery per attempted receiver",
       %{a: a, b: b, event: event, project: project} do
    exhaust(a)
    token = command("review", a, "abandon")["review_token"]
    command("resolve", a, "abandon", token)
    send_attempt(b, :accepted)
    ingest(measurement("OK", 2))
    assert {:ok, [first, second]} = NotificationQualification.stage(event)

    assert MapSet.new([first.destination, second.destination]) ==
             MapSet.new([a.destination, b.destination])

    assert first.kind == "resolved" and second.kind == "resolved"
    exhaust(first)
    exhaust(second)
    assert length(NotificationQualification.issues()) == 2

    moved =
      project |> Jason.encode!() |> String.replace(~s("ops"), ~s("others")) |> Jason.decode!()

    assert {:error, :outstanding_endpoint} = install(moved)
    assert {:ok, review} = NotificationPolicy.review_removal()
    remove = fn -> NotificationPolicy.remove(review.review_token, 2, "ops", live: true) end
    assert {:error, :outstanding_endpoint} = remove.()
    token = command("review", first, "abandon")["review_token"]
    command("resolve", first, "abandon", token)
    assert {:error, :outstanding_endpoint} = remove.()
    token = command("review", second, "retry")["review_token"]
    command("resolve", second, "retry", token)
    send_attempt(second, :accepted)
    assert [] == NotificationQualification.issues()
    assert {:ok, 3} = remove.()
    assert {:ok, 4} = install(moved)
    assert Repo.aggregate(Occurrence, :count) == 4

    assert [[2]] ==
             Repo.query!(
               "SELECT count(*) FROM notification_exhaustion_actions WHERE action='abandon' AND actor='Local operator'"
             ).rows
  end

  test "a late acceptance invalidates a reviewed abandonment", %{a: a} do
    assert {:ok, {_, first, _}} = NotificationQualification.admit_routed(a.id)
    Monitoring.change(first, %{started_at: DateTime.add(first.started_at, -61)})
    assert {:ok, :exhausted} = NotificationQualification.admit_routed(a.id)
    assert {:ok, %{review_token: token}} = ExhaustedNotifications.review(a.id, "abandon", "ops")
    assert {:ok, :ok} = NotificationQualification.finish(first.id, :accepted)

    assert {:error, :not_exhausted} =
             ExhaustedNotifications.resolve(a.id, "abandon", token, "ops")

    assert Repo.get!(Occurrence, a.id).status == "delivered"
    assert [] == Repo.query!("SELECT FROM notification_exhaustion_actions").rows
  end

  test "a pending receipt cannot be cancelled by retry confirmation", %{a: a} do
    exhaust(a)
    assert {:ok, %{review_token: token}} = ExhaustedNotifications.review(a.id, "retry", "ops")
    job = Repo.one!(from j in Oban.Job, where: fragment("?->>'occurrence_id'=?", j.args, ^a.id))
    args = Map.put(job.args, "receipt", %{"accepted" => true})
    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [args: args])

    assert {:error, :delivery_in_progress} =
             ExhaustedNotifications.resolve(a.id, "retry", token, "ops")

    assert %{epoch: 1, spent: 1} = Repo.get!(CorrelationCredit, a.id)
    assert Repo.get!(Oban.Job, job.id).state == "available"
    assert [] == Repo.query!("SELECT FROM notification_exhaustion_actions").rows
  end

  test "concurrent confirmations can consume a review only once", %{a: a} do
    exhaust(a)
    assert {:ok, %{review_token: token}} = ExhaustedNotifications.review(a.id, "retry", "ops")

    tasks =
      for _ <- 1..2,
          do: Task.async(fn -> ExhaustedNotifications.resolve(a.id, "retry", token, "ops") end)

    results = Task.await_many(tasks)
    assert Enum.count(results, &match?({:ok, %{status: "pending"}}, &1)) == 1
    assert {:error, :not_exhausted} in results
    assert %{epoch: 2, spent: 0} = Repo.get!(CorrelationCredit, a.id)
  end
end
