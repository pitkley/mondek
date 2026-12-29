# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.UrgencyRolloutTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    ConditionIncident,
    Conditions,
    Inventory,
    NotificationComparisonFixture,
    NotificationFanout,
    NotificationPolicy,
    NotificationProjectPreview,
    ResultStream
  }

  alias Mondek.CoverageFixtures, as: F

  @moduletag tmp_dir: true, empty_source_fixture: true

  setup %{tmp_dir: dir} do
    NotificationFanout.configure(dir, "http://127.0.0.1:1")
    :ok
  end

  defp publish(checks) do
    p =
      F.publication(
        [],
        Map.merge(Map.take(control(), ~w(installation_id session_id boot)), %{
          "source_id" => "controller-fixture-source",
          "checks" => checks
        })
      )
      |> Map.delete("coverage")

    assert {:ok, _} = Monitoring.inventory(p, at())
    assert {:ok, _} = F.activate(p)
    NotificationComparisonFixture.install!()
    p
  end

  # The runner binds every definition revision to the same executable snapshot.
  defp edit(p, t) do
    checks =
      p["checks"]
      |> Enum.map(&Map.put(&1, "definition_revision", String.duplicate("d", 64)))
      |> List.update_at(0, &Map.put(&1, "urgency", %{"warn" => "immediate"}))

    p = %{
      p
      | "checks" => checks,
        "source_revision" => String.duplicate("c", 64),
        "inventory_revision" => 2
    }

    assert {:ok, _} = Inventory.reconcile(p, DateTime.add(at(), t), :urgency_v1)
    assert {:ok, _} = F.activate(p, DateTime.add(at(), t))

    for a <- F.assignments(p) do
      assert a.desired_generation == 2 and a.authorized_generation == 2
      refute Monitoring.same_recovery_contract?(a.id, 1, 2)
      a
    end
  end

  defp sample(a, h, t) do
    time = Monitoring.iso(DateTime.add(at(), t))

    report =
      measurement(h, t + 1, %{
        "assignment_id" => a.id,
        "generation" => a.authorized_generation,
        "started_at" => time,
        "evaluated_at" => time
      })
      |> put_in(["results", Access.at(0), "key"], "health")
      |> put_in(["results", Access.at(0), "source_at"], time)

    assert disposition(ingest(report, DateTime.add(at(), t))) == "current"
    report["id"]
  end

  defp shared(key),
    do:
      put_in(F.check(key), ["outputs", Access.at(0), "condition"], %{
        "namespace" => "shared.storage",
        "key" => "orders.disk",
        "label" => "Orders"
      })

  defp sustained(check), do: put_in(check, ["outputs", Access.at(0), "sustain_seconds"], 5)
  defp stream(a), do: Repo.get_by!(ResultStream, assignment_id: a.id)

  test "OK after a source edit closes acknowledged incidents even on a flapping sibling" do
    p = publish([F.check("disk"), F.check("peer")])

    for a <- F.assignments(p) do
      for {h, t} <- Enum.with_index(~w(WARN OK WARN OK WARN)), do: sample(a, h, t)
      assert stream(a).flapping["active"]
      i = Repo.get_by!(Incident, assignment_id: a.id, status: "open")

      assert {:ok, _} =
               reviewed_acknowledgement_fixture(i.id, 3600, "Checking", DateTime.add(at(), 4))
    end

    for a <- edit(p, 5) do
      i = Repo.get_by!(Incident, assignment_id: a.id, status: "open")
      assert Monitoring.acknowledgement_active?(i, DateTime.add(at(), 5))
      sample(a, "OK", 6)
      assert %{"active" => true, "samples" => ["OK"]} = stream(a).flapping

      assert %{
               status: "closed",
               closure_reason: "configuration_changed",
               acknowledgement_mode: nil
             } = Repo.reload!(i)
    end
  end

  test "a shared acknowledgement lasts until the final changed contribution closes" do
    p = publish([shared("disk"), shared("peer")])
    for a <- F.assignments(p), do: sample(a, "WARN", 0)
    group = Repo.one!(ConditionIncident)

    assert {:ok, _} =
             Conditions.acknowledge(
               group.id,
               %{
                 "mode" => "until_incident_ends",
                 "revision" => group.acknowledgement_revision,
                 "attention_revision" => group.attention_revision
               },
               "Checking",
               DateTime.add(at(), 1)
             )

    [disk, peer] = edit(p, 2)
    sample(disk, "OK", 3)
    assert Monitoring.acknowledgement_active?(Repo.reload!(group), DateTime.add(at(), 3))
    sample(peer, "OK", 4)

    assert %{status: "closed", closure_reason: "configuration_changed", acknowledgement_mode: nil} =
             Repo.reload!(group)

    assert Enum.all?(Repo.all(Incident), &(&1.closure_reason == "configuration_changed"))
  end

  test "a controller override preserves pending sustain but a bundle revision restarts it" do
    p = publish([sustained(F.check("disk")), sustained(F.check("peer"))])
    [disk, peer] = F.assignments(p)
    sample(disk, "WARN", 0)
    sample(peer, "WARN", 0)
    prior = stream(disk).sustain
    assignments = F.assignments(p)

    rule = %{
      "id" => "urgent",
      "source_id" => disk.source_id,
      "check_key" => disk.source_key,
      "priority" => 1,
      "warn" => "immediate"
    }

    manifest = Map.put(NotificationPolicy.snapshot!(1).manifest, "overrides", [rule])

    assert {:ok, %{valid: true} = review} =
             NotificationProjectPreview.review(%{"manifest" => manifest})

    on_exit(fn -> Mondek.NotificationTransactions.reserve(false) end)

    assert {:ok, 2} =
             NotificationPolicy.install(manifest, review.review_token, 1, "operator", live: true)

    assert F.assignments(p) == assignments
    assert stream(disk).sustain == prior
    sample(disk, "WARN", 5)
    assert Repo.one!(Incident).assignment_id == disk.id
    [_, updated] = edit(p, 6)
    id = sample(updated, "WARN", 7)
    assert stream(updated).sustain["warn"]["observation_id"] == id
    refute Repo.get_by(Incident, assignment_id: peer.id)
    sample(updated, "WARN", 12)
    assert Repo.get_by!(Incident, assignment_id: peer.id).opening_generation == 2
  end

  test "a pending CRIT cannot lend new urgency to a retained pre-upgrade shared WARN" do
    p = publish([sustained(shared("disk")), shared("peer")])
    [disk, _] = F.assignments(p)
    sample(disk, "WARN", 0)
    old = sample(disk, "WARN", 5)
    [updated, peer] = edit(p, 6)
    sample(updated, "CRIT", 7)
    s = stream(updated)
    assert s.current["confirmed_generation"] == 2
    assert s.sustain["effective_observation_id"] == old
    sample(peer, "WARN", 8)

    [[evidence]] =
      Repo.query!(
        "SELECT evidence FROM notification_condition_heads JOIN notification_decision_work USING(event_id)"
      ).rows

    supporters = Enum.flat_map(evidence["facts"], & &1["supporters"])

    assert Enum.any?(
             supporters,
             &(&1["id"] == "output:" <> s.id and &1["severity"] == "WARN" and
                 &1["declarations"] == %{})
           )
  end
end
