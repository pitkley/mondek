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
      for key <- [:notification_max_attempts],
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

  defp destination_command(step, params, status \\ 200) do
    conn =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> post("/api/v1/notification-project/" <> step, Jason.encode!(params))

    result = json_response(conn, status)
    assert_operation_response(conn)
    refute conn.resp_body =~ "example.invalid"
    result
  end

  test "repeated batch timeouts warn locally and only count toward notices after a release",
       %{project: project} do
    import Phoenix.LiveViewTest
    alias Mondek.NotificationRoutingHealth, as: Health
    Repo.query!("UPDATE notification_routing_health SET state='{}'")
    ids = for _ <- 1..3, do: Ecto.UUID.bingenerate()

    on_exit(fn ->
      Repo.query!("UPDATE notification_routing_health SET state='{}'")
    end)

    [first, second, third] = ids

    Repo.query!(
      """
        INSERT INTO notification_windows(id,partition_key,definition,closes_at,state,admission_timeouts)
        SELECT id,'key','{}',now(),'empty',ARRAY[now(),now()-interval '6 minutes']
        FROM unnest($1::uuid[]) id
      """,
      [[first, second]]
    )

    assert :ok = Health.perform(nil)
    assert %{count: 0, admission_timeouts: false} = Health.status()

    Repo.query!(
      """
        INSERT INTO notification_windows(id,partition_key,definition,closes_at,state,admission_timeouts)
        VALUES($1,'key','{}',now(),'empty',ARRAY[now()])
      """,
      [third]
    )

    assert :ok = Health.perform(nil)
    assert %{count: 0, admission_timeouts: true, due: nil, status: "clear"} = Health.status()

    conn =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> post("/api/v1/notification-project/preview", Jason.encode!(%{"manifest" => project}))

    assert %{"routing_health" => %{"admission_timeouts" => true}} = json_response(conn, 200)
    assert_operation_response(conn)

    {:ok, list, _} = live(build_conn(), "/notifications")
    assert has_element?(list, "#notification-admission-timeouts", "Routine batching timed out")

    Repo.query!("UPDATE notification_windows SET admission_timeouts=NULL WHERE id=ANY($1)", [
      [second, third]
    ])

    Repo.query!(
      "UPDATE notification_windows SET admission_timeouts=ARRAY[now(),now(),now()] WHERE id=$1",
      [first]
    )

    assert :ok = Health.perform(nil)
    assert %{count: 0, admission_timeouts: true, due: nil} = Health.status()

    Repo.query!("UPDATE notification_windows SET degraded=true WHERE id=$1", [second])
    assert :ok = Health.perform(nil)
    assert %{count: 0, admission_timeouts: true, due: nil} = Health.status()

    Repo.query!("UPDATE notification_windows SET degraded=true WHERE id=$1", [first])
    assert :ok = Health.perform(nil)
    assert %{count: 1, admission_timeouts: true, due: due} = Health.status()
    assert is_integer(due)
    assert :ok = Health.perform(nil)
    assert %{count: 1, due: ^due} = Health.status()

    Repo.query!(
      "UPDATE notification_windows SET admission_timeouts=ARRAY[now()-interval '5 minutes'] WHERE id=$1",
      [first]
    )

    assert :ok = Health.perform(nil)
    assert %{count: 0, admission_timeouts: false, status: "clear"} = Health.status()
    send(list.pid, :tick)
    refute has_element?(list, "#notification-admission-timeouts")
  end

  test "routing health counts every exhausted message and the filtered list isolates destinations",
       %{a: a, b: b} do
    alias Mondek.NotificationRoutingHealth, as: Health
    Repo.query!("UPDATE notification_routing_health SET state='{}'")
    on_exit(fn -> Repo.query!("UPDATE notification_routing_health SET state='{}'") end)
    exhaust(a)
    exhaust(b)
    assert :ok = Health.perform(nil)
    assert %{count: 2, exhausted: 2, status: "pending"} = Health.status()

    for row <- [a, b] do
      params = %{"destination" => row.projection["destination"]}

      assert %{
               "items" => [%{"id" => id, "epoch" => 1, "spent" => 1}],
               "count" => 1,
               "next_cursor" => nil
             } =
               destination_command("list-exhausted", params)

      assert id == row.id
      params = Map.put(params, "action", "abandon")
      %{"review_token" => token} = destination_command("review-exhausted-destination", params)

      assert %{"items" => [%{"id" => ^id, "status" => "abandoned"}], "next_token" => nil} =
               destination_command(
                 "resolve-exhausted-destination",
                 Map.put(params, "review_token", token)
               )
    end

    assert :ok = Health.perform(nil)
    assert %{count: 0, exhausted: 0, status: "clear"} = Health.status()
  end

  test "destination retry binds actor, action, destination and credit epoch, and rechecks access",
       %{a: a, b: b} do
    exhaust(a)
    exhaust(b)
    dest = a.projection["destination"]
    params = %{"destination" => dest, "action" => "retry"}

    %{"review_token" => token, "count" => 1, "new_budget" => 1} =
      destination_command("review-exhausted-destination", params)

    request = Map.put(params, "review_token", token)

    assert {:error, :stale_review} =
             ExhaustedNotifications.resolve_destination(dest, "retry", token, "someone else")

    destination_command("resolve-exhausted-destination", %{request | "action" => "abandon"}, 409)

    destination_command(
      "resolve-exhausted-destination",
      %{request | "destination" => b.projection["destination"]},
      409
    )

    assert %{"items" => [%{"status" => "pending"}]} =
             destination_command("resolve-exhausted-destination", request)

    exhaust(a)
    destination_command("resolve-exhausted-destination", request, 409)
    %{"review_token" => token} = destination_command("review-exhausted-destination", params)

    assert {:ok, "pending"} =
             NotificationRestrictions.deny(
               Ecto.UUID.generate(),
               a.projection["recipient"],
               "*",
               "ops"
             )

    assert %{"items" => [%{"status" => "skipped", "reason" => "not_retryable"}]} =
             destination_command(
               "resolve-exhausted-destination",
               Map.put(params, "review_token", token)
             )

    assert [["retry", 1]] =
             Repo.query!("SELECT action,epoch FROM notification_exhaustion_actions").rows
  end

  test "a monitoring member checks its shared receipt and leaves the other members scheduled" do
    alias Mondek.MonitoringLoss
    {:ok, _} = MonitoringLoss.reconcile(at())
    {:ok, _} = MonitoringLoss.reconcile(DateTime.add(at(), 86_400))

    [[event]] =
      Repo.query!("SELECT event_id::text FROM notification_decision_work WHERE kind='monitoring'").rows

    {:ok, rows} = NotificationQualification.stage(event)

    job =
      Repo.one!(from j in Oban.Job, where: fragment("?->>'monitoring_event'=?", j.args, ^event))

    peer = Enum.find(rows, &(&1.id != job.args["occurrence_id"]))
    exhaust(peer)
    params = %{"destination" => peer.projection["destination"], "action" => "abandon"}
    %{"review_token" => token} = destination_command("review-exhausted-destination", params)
    args = Map.put(job.args, "receipt", %{"accepted" => true})
    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [args: args])

    assert %{"items" => [%{"status" => "skipped", "reason" => "delivery_in_progress"}]} =
             destination_command(
               "resolve-exhausted-destination",
               Map.put(params, "review_token", token)
             )

    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [args: job.args])
    leader = Enum.find(rows, &(&1.id == job.args["occurrence_id"]))
    exhaust(leader)
    token = command("review", leader, "abandon")["review_token"]
    command("resolve", leader, "abandon", token)
    assert Repo.reload!(job).state == "available"
    assert Repo.reload!(peer).status == "exhausted"
  end

  test "a large outage resolves in signed pages without admitting unreviewed siblings" do
    alias Mondek.{ResultStream, MonitoringLoss}
    sample = Repo.one!(from s in ResultStream, order_by: s.id, limit: 1)

    for i <- 1..50 do
      Repo.insert!(%ResultStream{
        assignment_id: sample.assignment_id,
        result_key: "extra-#{i}",
        label: "Extra #{i}",
        target: sample.target
      })
    end

    {:ok, _} = MonitoringLoss.reconcile(at())
    {:ok, _} = MonitoringLoss.reconcile(DateTime.add(at(), 86_400))

    [[event]] =
      Repo.query!("SELECT event_id::text FROM notification_decision_work WHERE kind='monitoring'").rows

    {:ok, [first | others]} = NotificationQualification.stage(event)
    exhaust(first)
    params = %{"destination" => first.projection["destination"], "action" => "retry"}
    %{"review_token" => old} = destination_command("review-exhausted-destination", params)
    rows = Enum.filter(others, &(&1.destination == first.destination))
    for row <- rows, do: exhaust(row)
    count = length(rows) + 1
    assert count > 50

    destination_command(
      "resolve-exhausted-destination",
      Map.put(params, "review_token", old),
      409
    )

    assert [] == Repo.query!("SELECT FROM notification_exhaustion_actions").rows
    list = Map.delete(params, "action")
    %{"next_cursor" => cursor, "items" => head} = destination_command("list-exhausted", list)

    %{"next_cursor" => nil, "items" => tail} =
      destination_command("list-exhausted", Map.put(list, "cursor", cursor))

    assert length(head) == 50
    assert MapSet.new(head ++ tail, & &1["id"]) == MapSet.new([first | rows], & &1.id)

    %{"review_token" => token, "count" => ^count} =
      destination_command("review-exhausted-destination", params)

    %{"items" => items, "next_token" => next} =
      destination_command("resolve-exhausted-destination", Map.put(params, "review_token", token))

    assert length(items) == 50

    destination_command(
      "resolve-exhausted-destination",
      Map.put(params, "review_token", token),
      409
    )

    %{"next_token" => nil, "remaining" => 0} =
      destination_command("resolve-exhausted-destination", Map.put(params, "review_token", next))

    assert [[^count]] =
             Repo.query!(
               "SELECT count(*) FROM notification_exhaustion_actions WHERE action='retry' AND actor='Local operator'"
             ).rows

    assert [[1, ^count]] =
             Repo.query!(
               """
               SELECT count(DISTINCT j.id), count(*) FROM oban_jobs j
               JOIN occurrences o ON o.monitoring_dispatch_id=j.id
               WHERE j.state='scheduled' AND j.args->>'monitoring_event'=$1
               """,
               [event]
             ).rows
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
    params = %{"destination" => first.projection["destination"], "action" => "abandon"}

    assert %{"review_token" => token, "closures" => 1, "warning" => warning} =
             destination_command("review-exhausted-destination", params)

    assert warning =~ "open alert"

    assert %{"items" => [%{"status" => "abandoned"}]} =
             destination_command(
               "resolve-exhausted-destination",
               Map.put(params, "review_token", token)
             )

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
