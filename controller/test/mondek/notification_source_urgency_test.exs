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

  test "a replacement target has no authorization from the previous stream" do
    p = publish([put_in(F.check(), ["outputs", Access.at(0), "urgency"], %{"crit" => "routine"})])

    check =
      Map.put(F.check("service", "production", "replacement"), "urgency", %{"crit" => "immediate"})

    assert {:ok, _} =
             Inventory.reconcile(
               %{p | "inventory_revision" => 2, "checks" => [check]},
               at(),
               :urgency_v1
             )

    assert [%{authorized_generation: 1, desired_generation: 2}] = F.assignments(p)
    manifest = Mondek.NotificationPolicy.snapshot!(1).manifest
    assert {:ok, review} = Mondek.NotificationProjectPreview.review(%{"manifest" => manifest})
    row = Enum.find(review.rows, &(&1.selector["kind"] == "health"))

    assert %{
             pending: true,
             authorized_generation: nil,
             current: %{"check" => %{"crit" => "immediate"}}
           } = row.source_urgency

    assert Enum.any?(row.warnings, &String.contains?(&1, "first authorization"))
  end

  test "live queue and batch eligibility follow the admitted check and a new impact override" do
    p = publish([Map.put(F.check(), "urgency", %{"crit" => "routine", "warn" => "immediate"})])
    [a] = F.assignments(p)

    route = %{
      "id" => "collect",
      "recipient" => "ops",
      "priority" => 2,
      "match" => %{"kind" => "health", "urgency" => "routine"},
      "batch" => %{},
      "destinations" => ["a"]
    }

    rule = %{
      "id" => "writes",
      "source_id" => a.source_id,
      "check_key" => a.source_key,
      "output_key" => "health",
      "impact_key" => "writes",
      "priority" => 1,
      "crit" => "immediate"
    }

    host = %{
      "host" => "web",
      "environment" => "production",
      "target_kind" => "service",
      "target_key" => "service"
    }

    manifest =
      Mondek.NotificationPolicy.snapshot!(1).manifest
      |> Map.put("batch_hosts", [host])
      |> Map.put("overrides", [rule])
      |> Map.update!("routes", &[route | &1])

    assert {:ok, %{valid: true} = review} =
             Mondek.NotificationProjectPreview.review(%{"manifest" => manifest})

    on_exit(fn -> Mondek.NotificationTransactions.reserve(false) end)

    assert {:ok, 2} =
             Mondek.NotificationPolicy.install(manifest, review.review_token, 1, "operator",
               live: true
             )

    assert disposition(ingest(sample(a, "CRIT", 1))) == "current"
    [[event, _]] = work()
    assert queue(event) == "notification_staging"
    assert {:ok, rows} = Q.stage(event)
    assert Enum.find(rows, &(&1.destination == "webhook:a")).projection["batch"]
    refute Enum.find(rows, &(&1.destination == "webhook:b")).projection["batch"]

    report =
      sample(a, "CRIT", 2)
      |> put_in(["results", Access.at(0), "impacts"], [
        %{"key" => "writes", "label" => "Writes blocked"}
      ])

    assert disposition(ingest(report)) == "current"
    [[next, _]] = Enum.reject(work(), &(hd(&1) == event))
    assert queue(next) == "notification_staging_immediate"
    assert {:ok, [_, _] = pages} = Q.stage(next)

    for page <- pages do
      assert page.projection["delivery_class"] == "immediate"
      refute page.projection["batch"]
      refute page.projection["exact_case_eligible"]
    end
  end

  defp queue(event) do
    [[queue]] =
      Repo.query!(
        "SELECT j.queue FROM notification_decision_work w JOIN oban_jobs j ON j.id=w.staging_job WHERE event_id=$1",
        [Ecto.UUID.dump!(event)]
      ).rows

    queue
  end

  defp head do
    [[id]] = Repo.query!("SELECT event_id::text FROM notification_condition_heads").rows
    id
  end
end
