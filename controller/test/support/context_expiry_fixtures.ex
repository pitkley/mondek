# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.ContextExpiryFixtures do
  import Ecto.Query
  import Mondek.Fixtures

  alias Mondek.{
    Assignment,
    ConditionIncident,
    ContextEvidence,
    Incident,
    Monitoring,
    NotificationScheduler,
    Observation,
    Repo,
    ResultStream
  }

  @condition %{"namespace" => "backup", "key" => "restore", "label" => "Restore"}

  def refresh do
    stream =
      Repo.one!(from s in ResultStream, where: not is_nil(s.condition), order_by: s.id, limit: 1)

    output = %{
      "key" => stream.result_key,
      "target" => stream.target,
      "condition" => stream.condition,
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

    {stream, envelope([report]), now}
  end

  def evidence(stream, observation, expires) do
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
  def shared(count, batch \\ 0) do
    condition =
      if batch == 0, do: @condition, else: Map.put(@condition, "key", "restore-#{batch}")

    group =
      Repo.insert!(%ConditionIncident{
        namespace: @condition["namespace"],
        key: condition["key"],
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
            seq: batch * count + seq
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
          condition: condition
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
