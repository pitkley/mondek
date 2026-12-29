# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.ContextEvaluationTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    ContextEvaluation,
    ContextEvidence,
    Inventory,
    NotificationComparisonFixture,
    NotificationFanout,
    NotificationRestrictions
  }

  alias Mondek.CoverageFixtures, as: F

  @moduletag tmp_dir: true, empty_source_fixture: true
  @schema %{
    "copy" => %{
      "values" => ~w(verified unavailable),
      "max_age_seconds" => 300,
      "transitions" => [["verified", "unavailable"]]
    }
  }

  setup %{tmp_dir: dir} do
    NotificationFanout.configure(dir, "http://127.0.0.1:1")
    %{now: DateTime.utc_now()}
  end

  defp publish(names, shared?, now, install \\ true) do
    checks =
      for name <- names do
        check =
          F.check(name)
          |> Map.put("freshness_seconds", 300)
          |> put_in(["outputs", Access.at(0), "context"], @schema)

        if shared? do
          put_in(check, ["outputs", Access.at(0), "condition"], %{
            "namespace" => "backup",
            "key" => "copy",
            "label" => "Backup"
          })
        else
          check
        end
      end

    publication =
      F.publication(
        [],
        Map.merge(Map.take(control(), ~w(installation_id session_id boot)), %{
          "source_id" => "controller-fixture-source",
          "checks" => checks
        })
      )
      |> Map.delete("coverage")

    assert {:ok, _} = Inventory.reconcile(publication, now, :context_v1)
    assignments = F.assignments(publication)
    prepared = Map.new(assignments, &{&1.id, 1})

    assert {:ok, %{"authorized" => ^prepared}} =
             Monitoring.control(
               control(%{"prepared" => prepared, "features" => ["notification_context_v1"]}),
               now
             )

    if install, do: NotificationComparisonFixture.install!()
    assignments
  end

  defp sample(a, seq, health, value, now, seconds \\ 100, impacts \\ []) do
    time = Monitoring.iso(now)
    entry = %{"value" => value, "valid_until" => Monitoring.iso(DateTime.add(now, seconds))}

    report =
      measurement(health, seq, %{
        "assignment_id" => a.id,
        "generation" => a.desired_generation,
        "started_at" => time,
        "evaluated_at" => time
      })
      |> update_in(
        ["results", Access.at(0)],
        &Map.merge(&1, %{
          "key" => "health",
          "source_at" => time,
          "context" => %{"copy" => entry},
          "impacts" => impacts
        })
      )

    assert disposition(Monitoring.ingest(envelope([report]), now, :context_v1)) == "current"
  end

  defp preview(event, now), do: ContextEvaluation.preview(event, ["ops"], ["copy"], [], now)

  test "individual pins are read-only and cannot bypass revoked grants or late timers", %{
    now: now
  } do
    [a] = publish(["primary"], false, now)
    sample(a, 1, "WARN", "verified", now)

    [[event, evidence]] =
      Repo.query!("SELECT event_id::text, evidence FROM notification_decision_work").rows

    [%{"supporters" => [pin]}] = evidence["facts"]
    assert pin["context_generation"] == 1
    assert pin["context_fingerprint"] == ContextEvidence.fingerprint(@schema)
    before = Repo.all(Occurrence)

    assert [%{status: :ready, values: %{"copy" => %{value: "verified", expires_at: until}}}] =
             preview(event, now)

    assert DateTime.diff(until, now) == 100
    assert [%{status: :fallback, values: %{}}] = preview(event, until)

    assert [%{status: :ready, values: %{}}] =
             ContextEvaluation.preview(event, ["ops"], [], ["copy"], until)

    assert [%{status: :unauthorized}] =
             ContextEvaluation.preview(event, ["ops", "unknown"], ["copy"], [], now)

    assert Repo.all(Occurrence) == before

    assert {:ok, "pending"} =
             NotificationRestrictions.deny(Ecto.UUID.generate(), "ops", pin["id"], "operator")

    assert [%{status: :unauthorized}] = preview(event, now)

    assert [%{status: :ready}] =
             ContextEvaluation.preview(event, ["support"], ["copy"], [], now)
  end

  test "same-value refresh preserves the missed deadline on the original failure", %{now: now} do
    [a] = publish(["primary"], false, now)
    sample(a, 1, "CRIT", "verified", now)

    [[event, 0, nil]] =
      Repo.query!("SELECT event_id::text,revision,unknown_at FROM context_reassessments").rows

    before = Repo.all(Occurrence)
    # Represent a paused scanner with an overdue timer before the next admission.
    deadline = DateTime.add(now, -1)

    Repo.update_all(ContextEvidence,
      set: [source_at: DateTime.add(now, -10), expires_at: deadline]
    )

    sample(a, 2, "CRIT", "verified", now)
    assert [%{status: :ready}] = preview(event, now)
    assert {:ok, 0} = Mondek.ContextExpiry.tick(now)
    missed = DateTime.to_naive(deadline)

    assert [[^event, 1, ^missed]] =
             Repo.query!("SELECT event_id::text,revision,unknown_at FROM context_reassessments").rows

    assert Repo.all(Occurrence) == before
  end

  test "cutover and retirement wake the original shared failure without admitting replacement evidence",
       %{now: now} do
    [a, b] = publish(~w(a b), true, now, false)
    sample(a, 1, "WARN", "verified", now)
    NotificationComparisonFixture.install!()
    sample(b, 1, "WARN", "verified", now)

    cursor = fn ->
      Repo.query!("SELECT event_id::text,revision,unknown_at FROM context_reassessments").rows
    end

    [[event, 0, nil]] = cursor.()
    assert [%{status: :ready}] = preview(event, now)

    prior = Repo.get_by!(Mondek.Configuration, assignment_id: a.id, generation: 1)

    Repo.insert!(%Mondek.Configuration{
      assignment_id: a.id,
      generation: 2,
      params: prior.params,
      definition: prior.definition,
      saved_at: now
    })

    a = Monitoring.change(Repo.get!(Assignment, a.id), %{desired_generation: 2})
    assert [[^event, 0, nil]] = cursor.()

    assert {:ok, _} =
             Monitoring.control(
               control(%{"prepared" => %{a.id => 2}, "features" => ["notification_context_v1"]}),
               now
             )

    assert [[^event, 1, unknown]] = cursor.()
    refute is_nil(unknown)
    assert [%{status: :fallback}] = preview(event, now)
    sample(a, 2, "WARN", "verified", now)
    assert [[^event, 1, ^unknown]] = cursor.()
    assert [%{status: :fallback}] = preview(event, now)

    Repo.transaction(fn ->
      Monitoring.lock_assignment(b.id)

      Monitoring.retire_source_stream!(
        Repo.get_by!(Mondek.ResultStream, assignment_id: b.id),
        b,
        "Removed",
        now
      )
    end)

    assert [[^event, revision, ^unknown]] = cursor.()
    assert revision > 1
    assert [%{status: :fallback}] = preview(event, now)
  end

  test "restoring grants never expands an existing event's evidence", %{now: now} do
    [a] = publish(["primary"], false, now)
    request = Ecto.UUID.generate()
    assert {:ok, "pending"} = NotificationRestrictions.deny(request, "ops", "*", "operator")
    sample(a, 1, "WARN", "verified", now)
    [[event]] = Repo.query!("SELECT event_id::text FROM notification_decision_work").rows
    assert {:ok, restore} = NotificationRestrictions.review_restore(request)

    assert {:ok, "cancelled"} =
             NotificationRestrictions.cancel(request, restore.review_token, "operator")

    assert [%{status: :unauthorized}] = preview(event, now)
    assert [%{status: :ready}] = ContextEvaluation.preview(event, ["support"], ["copy"], [], now)
  end

  test "shared reduction freezes contributions, drops measured OK and never adopts joiners", %{
    now: now
  } do
    [a, b, c] = publish(~w(a b c), true, now)
    sample(a, 1, "WARN", "verified", now)
    sample(b, 1, "WARN", "verified", now, 80)
    [[event]] = Repo.query!("SELECT event_id::text FROM notification_condition_heads").rows
    assert [%{status: :ready, values: %{"copy" => %{expires_at: until}}}] = preview(event, now)
    assert DateTime.diff(until, now) == 80
    sample(c, 1, "WARN", "unavailable", now)
    assert [%{status: :ready}] = preview(event, now)
    sample(b, 2, "WARN", "unavailable", now)
    assert [%{status: :fallback}] = preview(event, now)
    sample(b, 3, "OK", "verified", now)
    assert [%{status: :ready}] = preview(event, now)
    sample(b, 4, "WARN", "unavailable", now)
    assert [%{status: :ready}] = preview(event, now)
    sample(a, 2, "OK", "verified", now)
    assert [%{status: :fallback}] = preview(event, now)
    sample(b, 5, "OK", "verified", now)
    sample(c, 2, "OK", "verified", now)
    assert [%{status: :closed}] = preview(event, now)
  end

  test "an open contributor withdrawing from a shared fact makes its evidence unknown", %{
    now: now
  } do
    [a, b] = publish(~w(a b), true, now)
    sample(a, 1, "CRIT", "verified", now)
    sample(b, 1, "CRIT", "verified", now)
    [[event]] = Repo.query!("SELECT event_id::text FROM notification_condition_heads").rows
    crit = Repo.get_by!(Mondek.ConditionFact, kind: "severity", key: "CRIT")
    result = fn -> Enum.find(preview(event, now), &(&1.fact_id == crit.id)) end
    assert %{status: :ready} = result.()
    sample(a, 2, "WARN", "verified", now)
    assert %{status: :fallback} = result.()
  end

  test "restoring the same contribution wakes severity and impact while ended facts stay quiet",
       %{now: now} do
    [a, b] = publish(~w(a b), true, now)
    impact = [%{"key" => "writes", "label" => "Blocked writes"}]
    sample(a, 1, "CRIT", "verified", now, 100, impact)
    sample(b, 1, "CRIT", "verified", now, 100, impact)

    revisions = fn ->
      Repo.query!(
        "SELECT f.key,r.revision FROM context_reassessments r JOIN condition_facts f ON r.scope=f.id::text ORDER BY f.key"
      ).rows
    end

    assert [["CRIT", 0], ["writes", 0]] = revisions.()
    sample(a, 2, "WARN", "verified", now)
    assert [["CRIT", 1], ["WARN", 0], ["writes", 1]] = revisions.()
    sample(a, 3, "CRIT", "verified", now, 100, impact)
    assert [["CRIT", 2], ["WARN", 1], ["writes", 2]] = revisions.()
    sample(b, 2, "WARN", "verified", now)
    sample(a, 4, "WARN", "verified", now)
    assert [["CRIT", 3], ["WARN", 2], ["writes", 3]] = revisions.()
    sample(a, 5, "WARN", "unavailable", now)
    assert {:ok, 2} = Mondek.ContextExpiry.tick(DateTime.add(now, 101))
    assert [["CRIT", 3], ["WARN", 4], ["writes", 3]] = revisions.()
  end

  test "reassessment follows the original contribution through holds and equivalent joins", %{
    now: now
  } do
    [a, b] = publish(~w(a b), true, now)
    sample(a, 1, "WARN", "verified", now)

    cursor = fn ->
      Repo.query!("SELECT event_id::text,revision FROM context_reassessments").rows
    end

    [[event, 0]] = cursor.()
    sample(b, 1, "WARN", "verified", now)
    sample(b, 2, "WARN", "unavailable", now)
    assert [[^event, 0]] = cursor.()
    assert [%{status: :ready}] = preview(event, now)

    group = Repo.one!(Mondek.ConditionIncident)

    assert {:ok, _} =
             Mondek.Conditions.acknowledge(
               group.id,
               %{
                 "mode" => "until_incident_ends",
                 "revision" => group.acknowledgement_revision,
                 "attention_revision" => group.attention_revision
               },
               "Checking",
               now
             )

    sample(a, 2, "WARN", "unavailable", now)
    assert [[^event, 1]] = cursor.()
    assert [%{status: :ready, values: %{"copy" => %{value: "unavailable"}}}] = preview(event, now)
    sample(a, 3, "WARN", "unavailable", now)
    assert [[^event, 1]] = cursor.()
    sample(a, 4, "OK", "unavailable", now)
    assert [[^event, 2]] = cursor.()
    assert [%{status: :fallback}] = preview(event, now)
  end

  test "new critical scope preserves a superseded warning event and wakes each scope separately",
       %{now: now} do
    [a, b] = publish(~w(a b), true, now)

    head = fn ->
      [[event]] = Repo.query!("SELECT event_id::text FROM notification_condition_heads").rows
      event
    end

    cursors = fn ->
      Repo.query!("""
      SELECT f.key, r.event_id::text, r.revision
      FROM context_reassessments r JOIN condition_facts f ON r.scope=f.id::text
      ORDER BY f.key
      """).rows
    end

    sample(a, 1, "WARN", "verified", now)
    warning = head.()
    sample(b, 1, "CRIT", "verified", now)
    critical = head.()
    refute critical == warning
    assert [["CRIT", ^critical, 0], ["WARN", ^warning, 0]] = cursors.()

    # Remove ordinary delivery and pending-comparison retention reasons.
    Repo.query!("DELETE FROM notification_event_messages")
    Repo.query!("UPDATE notification_decision_work SET due_at=NULL")
    cutoff = DateTime.add(now, 90, :day)
    assert Mondek.NotificationEvent.prune!(cutoff, 100) == 0
    assert [%{status: :ready}] = preview(warning, now)

    sample(b, 2, "CRIT", "unavailable", now)
    assert [["CRIT", ^critical, 1], ["WARN", ^warning, 0]] = cursors.()
    sample(a, 2, "WARN", "unavailable", now)
    assert [["CRIT", ^critical, 1], ["WARN", ^warning, 1]] = cursors.()

    sample(b, 3, "OK", "unavailable", now)
    sample(a, 3, "OK", "unavailable", now)
    assert Mondek.NotificationEvent.prune!(cutoff, 100) >= 2
    assert preview(warning, now) == []
    assert preview(critical, now) == []
  end

  test "a shared key requires every still-pinned generation and schema", %{now: now} do
    pins =
      for id <- 1..500 do
        %{
          "id" => "output:#{id}",
          "incident_id" => id,
          "context_generation" => id,
          "context_fingerprint" => "schema"
        }
      end

    contributions =
      Map.new(1..500, fn id ->
        {id, %{generation: id, stream_id: to_string(id), retired: false, status: "open"}}
      end)

    rows =
      Map.new(1..500, fn id ->
        {{to_string(id), "copy"},
         %{
           generation: id,
           schema_fingerprint: "schema",
           value: "verified",
           expires_at: DateTime.add(now, id)
         }}
      end)

    evaluate = fn states, values ->
      ContextEvaluation.evaluate(pins, states, values, ["copy"], [], now)
    end

    assert %{status: :ready, values: %{"copy" => %{expires_at: until}}} =
             evaluate.(contributions, rows)

    assert DateTime.diff(until, now) == 1

    for changes <- [
          %{generation: 10},
          %{retired: true},
          %{status: "closed", closure_reason: "configuration_changed"}
        ] do
      assert %{status: :fallback} =
               evaluate.(Map.update!(contributions, 500, &Map.merge(&1, changes)), rows)
    end

    assert %{status: :fallback} =
             evaluate.(contributions, put_in(rows, [{"500", "copy"}, :schema_fingerprint], "new"))

    assert %{status: :fallback} = evaluate.(contributions, Map.delete(rows, {"500", "copy"}))
  end
end
