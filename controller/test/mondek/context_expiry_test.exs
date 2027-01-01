# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.ContextExpiryTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    ConditionIncident,
    Conditions,
    ContextEvidence,
    ContextExpiry,
    NotificationScheduler,
    ResultStream
  }

  alias Mondek.ContextEvidence.Transition

  import Mondek.ContextExpiryFixtures

  test "startup catches missed expiry without a delivery or measurement and restart is idempotent" do
    stream = Repo.one!(from s in ResultStream, limit: 1)
    expires = NotificationScheduler.now()
    Repo.insert_all(ContextEvidence, [evidence(stream.id, Ecto.UUID.generate(), expires)])
    pid = start_supervised!(ContextExpiry)
    :sys.get_state(pid)
    transition = Repo.one!(Transition)
    assert transition.kind == "expired"
    assert transition.effective_at == expires
    assert DateTime.compare(transition.recorded_at, expires) != :lt
    stop_supervised!(ContextExpiry)
    start_supervised!(ContextExpiry) |> :sys.get_state()
    assert Repo.aggregate(Transition, :count) == 1
    refute Repo.exists?(Occurrence)
    refute Repo.exists?(Observation)
  end

  test "a locked assignment does not block peers or allow a stale timer to consume a refresh" do
    [a, b | _] = Repo.all(ResultStream)
    rows = for s <- [a, b], do: evidence(s.id, Ecto.UUID.generate(), at())
    Repo.insert_all(ContextEvidence, rows)
    assert {:ok, 0} = ContextExpiry.tick(DateTime.add(at(), -1, :microsecond))

    Repo.transaction(fn ->
      Monitoring.lock_assignment(a.assignment_id)
      assert {:ok, 1} = Task.async(fn -> ContextExpiry.tick(at()) end) |> Task.await()
      assert Repo.one!(Transition).stream_id == b.id

      Repo.update_all(from(e in ContextEvidence, where: e.stream_id == ^a.id),
        set: [version: 2, expires_at: DateTime.add(at(), 1)]
      )
    end)

    assert {:ok, 0} = ContextExpiry.tick(at())
    assert {:ok, 1} = ContextExpiry.tick(DateTime.add(at(), 1))
    assert Repo.one!(from t in Transition, where: t.stream_id == ^a.id).version == 2
  end

  test "a fully locked page cannot starve the next independent expiry" do
    shared(512)
    peer = Repo.one!(from s in ResultStream, where: is_nil(s.condition), limit: 1)

    Repo.insert_all(ContextEvidence, [
      evidence(peer.id, Ecto.UUID.generate(), DateTime.add(at(), 1))
    ])

    Repo.transaction(fn ->
      Repo.all(
        from a in Assignment,
          join: s in ResultStream,
          on: a.id == s.assignment_id,
          where: not is_nil(s.condition),
          select: a.id,
          lock: "FOR UPDATE"
      )

      pid = start_supervised!(ContextExpiry)
      :sys.get_state(pid)
      send(pid, :scan)
      :sys.get_state(pid)
      assert Repo.one!(Transition).stream_id == peer.id
      stop_supervised!(ContextExpiry)
    end)
  end

  test "a locked condition stripe does not postpone an unrelated expiry" do
    group = shared(1)
    peer = Repo.one!(from s in ResultStream, where: is_nil(s.condition), limit: 1)
    Repo.insert_all(ContextEvidence, [evidence(peer.id, Ecto.UUID.generate(), at())])

    Repo.transaction(fn ->
      Conditions.lock_keys!([group])
      assert {:ok, 1} = Task.async(fn -> ContextExpiry.tick(at()) end) |> Task.await()
      assert Repo.one!(Transition).stream_id == peer.id
    end)

    assert {:ok, 1} = ContextExpiry.tick(at())
  end

  test "500 contributors expire in one bounded shared reassessment" do
    group = shared(500)
    key = make_ref()
    counter = :counters.new(1, [])
    :ok = :telemetry.attach(key, [:mondek, :repo, :query], &__MODULE__.count/4, {self(), counter})

    try do
      assert {:ok, 500} = ContextExpiry.tick(at())
      assert :counters.get(counter, 1) < 30
    after
      :telemetry.detach(key)
    end

    assert [[1]] =
             Repo.query!("SELECT revision FROM context_reassessments WHERE episode_id=$1", [
               Ecto.UUID.dump!(group.id)
             ]).rows

    assert Repo.aggregate(Transition, :count) == 500
    assert Repo.get!(ConditionIncident, group.id).attention_revision == 1
    refute Repo.exists?(Occurrence)
  end

  test "one expiry page respects each episode's own grants and pinned generation" do
    [granted, denied, stale] = for batch <- 1..3, do: shared(3, batch)

    for {group, change} <- [
          {denied, &Map.put(&1, "context_grants", %{})},
          {stale,
           &update_in(
             &1,
             ["facts", Access.all(), "supporters", Access.all(), "context_generation"],
             fn _ -> 2 end
           )}
        ] do
      [[event, evidence]] =
        Repo.query!(
          "SELECT event_id,evidence FROM notification_decision_work WHERE owner_id=$1",
          [Ecto.UUID.dump!(group.id)]
        ).rows

      Repo.query!("UPDATE notification_decision_work SET evidence=$2 WHERE event_id=$1", [
        event,
        change.(evidence)
      ])
    end

    assert {:ok, 9} = ContextExpiry.tick(at())
    transitions = Repo.all(Transition)
    assert length(transitions) == 9
    assert :ok = Mondek.ContextReassessment.record!(Enum.reverse(transitions), at())
    assert {:ok, 0} = ContextExpiry.tick(at())
    revisions = Repo.query!("SELECT episode_id::text,revision FROM context_reassessments").rows
    assert Enum.sort(revisions) == Enum.sort([[granted.id, 1], [denied.id, 0], [stale.id, 0]])
  end

  test "one stream retains every new boundary but ignores stale generations and replayed IDs" do
    shared(1)
    stream = Repo.one!(from s in ResultStream, where: not is_nil(s.condition))

    change = %{
      stream_id: stream.id,
      key: "copy",
      generation: 1,
      id: 2,
      value: "verified",
      effective_at: at()
    }

    assert :ok = Mondek.ContextReassessment.record!([change], at())
    unknown = %{change | id: 3, value: nil, effective_at: DateTime.add(at(), 123, :microsecond)}

    batch = [
      %{change | id: 5},
      %{unknown | id: 1, effective_at: at()},
      unknown,
      %{unknown | id: 6, generation: 2, effective_at: at()},
      %{unknown | id: 4, effective_at: DateTime.add(at(), 1)}
    ]

    assert :ok = Mondek.ContextReassessment.record!(batch, at())
    assert :ok = Mondek.ContextReassessment.record!(Enum.reverse(batch), at())

    assert [[2, 5, DateTime.to_naive(unknown.effective_at)]] ==
             Repo.query!(
               "SELECT revision,last_transition_id,unknown_at FROM context_reassessments"
             ).rows
  end

  test "two scans racing shared acknowledgement preserve the control and consume expiry once" do
    group = shared(500)
    {stream, payload, now} = refresh()
    admission = Task.async(fn -> Monitoring.ingest(payload, now, :context_v1) end)

    ack =
      Task.async(fn ->
        Conditions.acknowledge(
          group.id,
          %{"mode" => "until_incident_ends", "revision" => 0, "attention_revision" => 1},
          "Investigating",
          at()
        )
      end)

    tasks = for _ <- 1..2, do: Task.async(fn -> ContextExpiry.tick(at()) end)
    assert {:ok, _} = Task.await(ack)
    assert disposition(Task.await(admission)) == "current"
    assert Enum.all?(Task.await_many(tasks), &match?({:ok, _}, &1))
    assert {:ok, _} = ContextExpiry.tick(at())
    assert {:ok, 0} = ContextExpiry.tick(at())
    assert Repo.get!(ConditionIncident, group.id).acknowledgement_revision == 1
    assert Repo.aggregate(from(t in Transition, where: t.kind == "expired"), :count) == 500

    assert Repo.one!(from e in ContextEvidence, where: e.stream_id == ^stream.id).value ==
             "verified"

    [[revision]] =
      Repo.query!("SELECT revision FROM context_reassessments WHERE episode_id=$1", [
        Ecto.UUID.dump!(group.id)
      ]).rows

    assert revision in 1..2
  end

  def count(_, _, _, {owner, counter}) when owner == self(), do: :counters.add(counter, 1, 1)
  def count(_, _, _, _), do: :ok
end
