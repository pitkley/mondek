# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationSourceUrgencyTest do
  use Mondek.DataCase, async: false
  alias Mondek.{Inventory, NotificationComparisonFixture, NotificationFanout}
  alias Mondek.CoverageFixtures, as: F
  alias Mondek.NotificationQualification, as: Q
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

    assert {:ok, _} = Inventory.reconcile(p, at(), :urgency_v1)
    assert {:ok, _} = F.activate(p)
    NotificationComparisonFixture.install!()
    p
  end

  defp sample(a, health, seq) do
    measurement(health, seq, %{"assignment_id" => a.id, "generation" => a.desired_generation})
    |> put_in(["results", Access.at(0), "key"], "health")
  end

  defp work do
    Repo.query!(
      "SELECT event_id::text,evidence FROM notification_decision_work WHERE kind != 'monitoring'"
    ).rows
  end

  test "output exception is frozen before staging and never disclosed in retries" do
    check =
      F.check()
      |> Map.put("urgency", %{"warn" => "immediate", "crit" => "immediate"})
      |> put_in(["outputs", Access.at(0), "urgency"], %{"crit" => "routine"})

    p = publish([check])
    [a] = F.assignments(p)
    report = sample(a, "CRIT", 1)
    assert disposition(ingest(report)) == "current"
    [[event, evidence]] = work()

    assert get_in(evidence, [
             "facts",
             Access.at(0),
             "supporters",
             Access.at(0),
             "declarations",
             "output",
             "crit"
           ]) == "routine"

    removed = %{p | "inventory_revision" => 2, "checks" => [F.check()]}
    assert {:ok, _} = Monitoring.inventory(removed, at())
    assert disposition(ingest(report)) == "duplicate"
    assert [[^event, ^evidence]] = work()
    assert {:ok, [first, _]} = Q.stage(event)
    assert first.projection["delivery_class"] == "routine"
    assert {:ok, {_, attempt, bytes}} = Q.admit(first.id)
    assert Jason.decode!(bytes)["urgency"] == "routine"
    refute bytes =~ "declarations"
    refute bytes =~ "source_output"
    refute bytes =~ "immediate"
    assert {:ok, :ok} = Q.finish(attempt.id, :failed)
    assert {:ok, {_, _, ^bytes}} = Q.admit(first.id)
  end

  test "a shared failure follows current support in both directions without editing its opening" do
    checks =
      for level <- ~w(routine immediate) do
        F.check(level)
        |> Map.put("urgency", %{"crit" => level})
        |> put_in(["outputs", Access.at(0), "condition"], %{
          "namespace" => "shared.storage",
          "key" => "orders.disk",
          "label" => "Orders"
        })
      end

    p = publish(checks)
    [fast, slow] = F.assignments(p)
    assert disposition(ingest(sample(slow, "CRIT", 1))) == "current"
    [[event, original]] = work()
    assert {:ok, [first | _]} = Q.stage(event)
    assert first.projection["delivery_class"] == "routine"
    assert disposition(ingest(sample(fast, "CRIT", 1))) == "current"
    assert {:ok, :held} = Q.admit(first.id)
    assert {:ok, rows} = Q.stage(head())
    urgent = Enum.find(rows, &(&1.projection["delivery_class"] == "immediate"))
    assert urgent
    assert disposition(ingest(sample(fast, "OK", 2))) == "current"
    assert {:ok, :held} = Q.admit(urgent.id)
    assert {:ok, {_, _, bytes}} = Q.admit(first.id)
    assert Jason.decode!(bytes)["urgency"] == "routine"
    assert [event, original] in work()
  end

  defp head do
    [[id]] = Repo.query!("SELECT event_id::text FROM notification_condition_heads").rows
    id
  end
end
