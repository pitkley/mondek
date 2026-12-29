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

  @condition %{"namespace" => "backup", "key" => "restore", "label" => "Restore"}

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

  test "two scans racing shared acknowledgement preserve the control and consume expiry once" do
    group = shared(500)
    stream = Repo.one!(from s in ResultStream, where: not is_nil(s.condition), limit: 1)

    output = %{
      "key" => stream.result_key,
      "target" => stream.target,
      "condition" => @condition,
      "context" => %{
        "copy" => %{"values" => ["verified"], "max_age_seconds" => 300, "transitions" => []}
      }
    }

    Repo.insert!(%Mondek.Configuration{
      assignment_id: stream.assignment_id,
      generation: 1,
      params: %{},
      definition: %{"outputs" => [output], "context_admitted" => true},
      saved_at: at()
    })

    now = NotificationScheduler.now()
    time = Monitoring.iso(now)

    report =
      measurement("CRIT", 1000, %{
        "assignment_id" => stream.assignment_id,
        "started_at" => time,
        "evaluated_at" => time
      })
      |> update_in(
        ["results", Access.at(0)],
        &Map.merge(&1, %{
          "key" => stream.result_key,
          "source_at" => time,
          "context" => %{
            "copy" => %{
              "value" => "verified",
              "valid_until" => Monitoring.iso(DateTime.add(now, 60))
            }
          }
        })
      )

    admission = Task.async(fn -> Monitoring.ingest(envelope([report]), now, :context_v1) end)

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

  defp evidence(stream, observation, expires) do
    %{
      stream_id: stream,
      generation: 1,
      sequence: 1,
      version: 1,
      key: "copy",
      value: "verified",
      material_revision: 1,
      schema_fingerprint: "pin",
      observation_id: observation,
      source_at: DateTime.add(expires, -30),
      expires_at: expires
    }
  end

  # Bulk seed one already captured shared episode to measure the scan alone.
  defp shared(count) do
    group =
      Repo.insert!(%ConditionIncident{
        namespace: @condition["namespace"],
        key: @condition["key"],
        label: @condition["label"],
        health: "CRIT",
        opened_at: at()
      })

    template =
      Repo.one!(from a in Assignment, limit: 1) |> Map.take(Assignment.__schema__(:fields))

    runner = control()

    members =
      for seq <- 1..count,
          do: %{
            a: Ecto.UUID.generate(),
            s: Ecto.UUID.generate(),
            o: Ecto.UUID.generate(),
            i: Ecto.UUID.generate(),
            seq: seq
          }

    Repo.insert_all(
      Assignment,
      for m <- members do
        %{template | id: m.a, source_key: m.a, authorized_generation: 1, context_admitted: true}
      end
    )

    Repo.insert_all(
      ResultStream,
      for m <- members do
        %{
          id: m.s,
          assignment_id: m.a,
          result_key: "health",
          label: "health",
          target: %{"kind" => "host", "key" => m.a, "label" => "host"},
          condition: @condition
        }
      end
    )

    Repo.insert_all(
      Observation,
      for m <- members do
        %{
          id: m.o,
          assignment_id: m.a,
          installation_id: runner["installation_id"],
          session_id: runner["session_id"],
          sequence: m.seq,
          generation: 1,
          started_at: at(),
          evaluated_at: at(),
          received_at: at(),
          payload: %{},
          disposition: "current"
        }
      end
    )

    Repo.insert_all(
      Incident,
      for m <- members do
        %{
          id: m.i,
          stream_id: m.s,
          assignment_id: m.a,
          condition_incident_id: group.id,
          health: "CRIT",
          opened_at: at(),
          opening_generation: 1,
          opening_observation_id: m.o,
          latest_observation_id: m.o,
          latest_failure_observation_id: m.o,
          result_key: "health",
          status: "open"
        }
      end
    )

    Repo.insert_all(ContextEvidence, Enum.map(members, &evidence(&1.s, &1.o, at())))

    supporters =
      for m <- members do
        %{
          id: "output:" <> m.s,
          incident_id: m.i,
          context_generation: 1,
          context_fingerprint: "pin"
        }
      end

    first = hd(members)

    fact =
      Repo.insert!(%Mondek.ConditionFact{
        condition_incident_id: group.id,
        kind: "severity",
        key: "CRIT",
        label: "Critical",
        opened_at: at(),
        opening_observation_id: first.o,
        opening_incident_id: first.i
      })

    event = Ecto.UUID.bingenerate()
    owner = Ecto.UUID.dump!(group.id)

    Repo.query!(
      "INSERT INTO notification_events(id,kind,owner_id,replay_key,generation,inserted_at) VALUES ($1,'condition',$2,'opening',1,$3)",
      [event, owner, at()]
    )

    Repo.query!(
      "INSERT INTO notification_decision_work(event_id,kind,owner_id,policy_revision,evidence) VALUES ($1,'condition',$2,0,$3)",
      [
        event,
        owner,
        %{
          facts: [%{id: fact.id, supporters: supporters}],
          context_grants: Map.new(supporters, &{&1.id, ["ops"]})
        }
      ]
    )

    Repo.query!(
      "INSERT INTO context_reassessments(kind,episode_id,event_id,scope) VALUES ('condition',$1,$2,$3)",
      [owner, event, fact.id]
    )

    group
  end
end
