# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationQualificationTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    NotificationFanout,
    NotificationComparisonFixture,
    NotificationQualification,
    NotificationRestrictions,
    NotificationObligation,
    CorrelationCredit
  }

  alias Mondek.NotificationQualification, as: Q
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    pid = start_supervised!({Bandit, plug: {__MODULE__, self()}, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    base = "http://127.0.0.1:#{port}"
    NotificationFanout.configure(dir, base)
    connect()
    NotificationComparisonFixture.install!()
    assert disposition(ingest(measurement("CRIT"))) == "current"
    [[event]] = Repo.query!("SELECT event_id::text FROM notification_decision_work").rows
    {:ok, [a, b]} = Q.stage(event)
    %{a: a, b: b, event: event, base: base}
  end

  def init(owner), do: owner

  def call(conn, owner) do
    {:ok, bytes, conn} = Plug.Conn.read_body(conn)
    send(owner, {:received, conn.request_path, bytes, Repo.aggregate(Attempt, :count)})
    Plug.Conn.send_resp(conn, 204, "")
  end

  test "two receivers, one independent receipt and only attempted closure", %{
    a: a,
    b: b,
    event: event,
    base: base
  } do
    assert a.destination == "webhook:a"
    assert b.destination == "webhook:b"
    assert Repo.get!(NotificationObligation, a.id).recipient == "ops"
    refute Map.has_key?(Monitoring.public(a), "projection")

    assert {:error, :named_admission_required} =
             Mondek.NotificationWorker.begin_attempt(a.id, at())

    assert {:ok, [^a, ^b]} = Q.stage(event)
    assert {:ok, {message, attempt, bytes}} = Q.admit(a.id)
    file = Application.fetch_env!(:mondek, :notification_destinations)
    url = Map.fetch!(file.destinations, message.projection["destination"]).url
    assert url == base <> "/a"

    assert {:ok, {{_, 204, _}, _, _}} =
             :httpc.request(
               :post,
               {String.to_charlist(url), [], ~c"application/json", bytes},
               [],
               []
             )

    assert_receive {:received, "/a", ^bytes, 1}
    assert Jason.decode!(bytes)["health"] == "CRIT"
    assert {:ok, :ok} = Q.finish(attempt.id, :accepted)
    assert {:ok, :delivered} = Q.admit(a.id)
    ingest(measurement("OK", 2))
    assert {:ok, :ended} = Q.admit(b.id)
    assert {:ok, [terminal]} = Q.stage(event)
    assert terminal.destination == a.destination
    assert {:ok, {_, _, recovery}} = Q.admit(terminal.id)
    assert Jason.decode!(recovery)["kind"] == "resolved"
    assert {:ok, [same]} = Q.stage(event)
    assert same.id == terminal.id
    assert Repo.aggregate(Attempt, :count) == 2
  end

  test "named history keeps the decision evidence after legacy links and due work disappear", %{
    a: a,
    event: event
  } do
    assert [%{"total" => 2}] =
             Mondek.NotificationEventInspection.for_occurrences([a.id], at())[a.id]

    Repo.query!("DELETE FROM notification_event_messages")
    Repo.query!("UPDATE notification_decision_work SET due_at=NULL")
    assert Mondek.NotificationEvent.prune!(DateTime.add(at(), 86400), 100) == 0
    assert {:ok, {_, attempt, _}} = Q.admit(a.id)
    assert {:ok, _} = Q.finish(attempt.id, :accepted)

    assert Enum.any?(
             Mondek.NotificationComparison.report(event).legacy,
             &(&1["destination_id"] == "a")
           )
  end

  test "a legacy admission keeps its debit and closure when qualification overlaps", %{
    a: a,
    event: event
  } do
    legacy =
      Repo.one!(
        from o in Occurrence, where: is_nil(o.projection) and o.destination == ^a.destination
      )

    assert {:ok, {_, _}} = Mondek.NotificationWorker.begin_attempt(legacy.id, at())
    assert {:ok, :ended} = Q.admit(a.id)
    assert Repo.get!(CorrelationCredit, a.id).spent == 0
    ingest(measurement("OK", 2))
    assert {:ok, []} = Q.stage(event)

    assert Repo.one!(from o in Occurrence, where: o.kind == "resolved").destination ==
             a.destination
  end

  test "a changed URL cannot take over a private recovery and restoration clears the timer while paused",
       %{a: a, event: event} do
    assert {:ok, {_, first, _}} = Q.admit(a.id)
    assert {:ok, :ok} = Q.finish(first.id, :failed)
    ingest(measurement("OK", 2))
    assert {:ok, [terminal]} = Q.stage(event)
    assert Repo.reload!(a).status == "superseded"
    original = Application.fetch_env!(:mondek, :notification_destinations)
    previous = Application.fetch_env!(:mondek, :notification_adapter)
    on_exit(fn -> Application.put_env(:mondek, :notification_adapter, previous) end)
    changed = put_in(original, [:destinations, "a", :url], "http://127.0.0.1:1/unrelated")
    Application.put_env(:mondek, :notification_destinations, changed)
    assert {:ok, :blocked} = Q.admit(terminal.id)
    assert Repo.reload!(terminal).transport_expires_at
    Application.put_env(:mondek, :notification_adapter, :off)
    Application.put_env(:mondek, :notification_destinations, original)
    assert {:ok, :held} = Q.admit(terminal.id)
    refute Repo.reload!(terminal).transport_expires_at
    assert Repo.get!(CorrelationCredit, terminal.id).spent == 0
    Application.put_env(:mondek, :notification_adapter, previous)
    assert {:ok, {delivered, _, _}} = Q.admit(terminal.id)
    assert delivered.destination == a.destination
  end

  test "worker loss keeps the original attempt and late failure cannot free its successor", %{
    a: a
  } do
    assert {:ok, {_, first, bytes}} = Q.admit(a.id)
    Monitoring.change(first, %{started_at: DateTime.add(first.started_at, -61)})
    assert {:ok, {_, second, ^bytes}} = Q.admit(a.id)
    assert {:ok, :ok} = Q.finish(first.id, :failed)
    assert {:ok, :busy} = Q.admit(a.id)
    assert {:ok, :ok} = Q.finish(second.id, :accepted)
    assert {:ok, :delivered} = Q.admit(a.id)
    assert Repo.get!(CorrelationCredit, a.id).spent == 2
  end

  test "parallel admission reserves one debit and retries preserve exact bytes", %{a: a} do
    results = Task.await_many(for _ <- 1..4, do: Task.async(fn -> Q.admit(a.id) end))
    assert Enum.count(results, &(&1 == {:ok, :busy})) == 3
    [{_, attempt, bytes}] = for {:ok, {_, _, _} = result} <- results, do: result
    assert Repo.get!(CorrelationCredit, a.id).spent == 1
    assert {:ok, :ok} = Q.finish(attempt.id, :failed)
    assert {:ok, {_, _, ^bytes}} = Q.admit(a.id)
    assert Repo.get!(CorrelationCredit, a.id).spent == 2
  end

  test "revoked ambiguous opening preserves blocked closure until expiry", %{a: a, event: event} do
    assert {:ok, {_, attempt, _}} = Q.admit(a.id)

    assert {:ok, "pending"} =
             NotificationRestrictions.deny(Ecto.UUID.generate(), "ops", "*", "operator")

    assert {:ok, :blocked} = Q.admit(a.id)
    assert {:ok, :ok} = Q.finish(attempt.id, :failed)
    ingest(measurement("OK", 2))
    assert {:ok, [terminal]} = Q.stage(event)
    assert {:ok, :blocked} = Q.admit(terminal.id)
    assert Enum.any?(NotificationQualification.issues(), &(&1.id == terminal.id))
    assert Repo.get!(CorrelationCredit, terminal.id).spent == 0

    Monitoring.change(Repo.reload!(terminal), %{
      transport_expires_at: DateTime.add(Monitoring.now(), -1)
    })

    assert {:ok, :expired} = Q.admit(terminal.id)
    assert {:ok, [%{status: "expired"}]} = Q.stage(event)
    assert Repo.aggregate(Attempt, :count) == 1
  end
end
