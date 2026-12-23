# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationComparisonTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    NotificationComparison,
    NotificationFanout,
    NotificationPolicy,
    NotificationPolicyFixture,
    NotificationProjectPreview,
    NotificationRestrictions,
    NotificationObligation
  }

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    NotificationFanout.configure(dir)
    NotificationPolicyFixture.reset!()
    on_exit(&NotificationPolicyFixture.reset!/0)
    connect()
    :ok
  end

  defp project do
    runner = control()["installation_id"]

    %{
      "version" => 1,
      "operator" => %{"recipient" => "ops", "destination" => "a"},
      "recipients" => [
        %{
          "id" => "ops",
          "destinations" => ~w(a b c),
          "fallback" => "a",
          "interrupting" => ~w(b c)
        }
      ],
      "defaults" => %{"warn" => "routine", "crit" => "immediate"},
      "mappings" => [
        %{
          "id" => "health",
          "recipient" => "ops",
          "match" => %{
            "kind" => "health",
            "runner_id" => runner,
            "source_id" => "controller-fixture-source"
          }
        },
        %{
          "id" => "runner",
          "recipient" => "ops",
          "match" => %{"kind" => "runner", "runner_id" => runner}
        }
      ],
      "routes" => [
        %{
          "id" => "urgent",
          "recipient" => "ops",
          "priority" => 1,
          "match" => %{"kind" => "health", "urgency" => "immediate"},
          "destinations" => ["c"]
        }
      ]
    }
  end

  defp install(manifest) do
    assert {:ok, %{valid: true} = preview} =
             NotificationProjectPreview.review(%{"manifest" => manifest})

    assert {:ok, revision} =
             NotificationPolicy.install(
               manifest,
               preview.review_token,
               preview.revision,
               "operator"
             )

    revision
  end

  defp jobs do
    Repo.all(
      from j in Oban.Job, where: j.worker == "Mondek.NotificationComparison", order_by: j.id
    )
  end

  defp run do
    assert {:ok, n} = NotificationComparison.tick()

    for job <- jobs() |> Enum.reverse() |> Enum.take(n),
        do: assert(:ok == NotificationComparison.perform(job))

    n
  end

  defp only_event do
    [[id]] = Repo.query!("SELECT event_id::text FROM notification_decision_work").rows
    id
  end

  defp delivery do
    {Repo.all(from o in Occurrence, order_by: o.id),
     Repo.all(from o in NotificationObligation, order_by: o.id), Repo.all(Attempt)}
  end

  test "frozen route survives later policy, lost job, duplicate workers and replay without new credit" do
    assert install(project()) == 1
    sample = measurement("CRIT")
    assert disposition(ingest(sample)) == "current"
    id = only_event()
    original = delivery()
    ingest(sample)
    assert only_event() == id
    assert {:ok, 1} = NotificationComparison.tick()
    [lost] = jobs()
    assert {:ok, 0} = NotificationComparison.tick()
    Repo.query!("UPDATE notification_decision_work SET due_at=clock_timestamp()")
    assert {:ok, 0} = NotificationComparison.tick()
    Repo.delete!(lost)
    assert {:ok, 1} = NotificationComparison.tick()
    assert :ok = NotificationComparison.perform(lost)
    assert NotificationComparison.report(id).comparison == []
    assert install(put_in(project(), ["routes", Access.at(0), "destinations"], ["b"])) == 2
    job = List.last(jobs())
    workers = for _ <- 1..3, do: Task.async(fn -> NotificationComparison.perform(job) end)
    assert Task.await_many(workers) == [:ok, :ok, :ok]

    assert %{
             legacy: [_, _],
             comparison: [
               %{
                 selected_revision: 1,
                 checked_revision: 2,
                 generation: 1,
                 actions: [
                   %{"destinations" => ["c"], "preference" => %{"urgency" => "immediate"}}
                 ]
               }
             ]
           } = NotificationComparison.report(id)

    assert run() == 1
    assert [[1]] = Repo.query!("SELECT count(*) FROM notification_decisions").rows
    assert [[1]] = Repo.query!("SELECT count(*) FROM notification_intentions").rows
    assert [[1]] = Repo.query!("SELECT count(*) FROM notification_decisions WHERE active").rows

    assert [[2]] =
             Repo.query!(
               "SELECT count(*) FROM notification_decision_facts f JOIN notification_decisions d ON d.id=f.decision_id WHERE active"
             ).rows

    assert delivery() == original

    assert {:ok, "pending"} =
             NotificationRestrictions.deny(Ecto.UUID.generate(), "ops", "*", "operator")

    assert run() == 1
    assert [%{recipient: nil, actions: []}] = NotificationComparison.report(id).comparison
    assert delivery() == original
  end

  test "holds invalidate work, closure stops repair, and rollback loses event and work together" do
    install(project())

    assert {:error, :abort} =
             Repo.transaction(fn ->
               ingest(measurement("WARN"))
               only_event()
               Repo.rollback(:abort)
             end)

    assert Repo.query!("SELECT * FROM notification_decision_work").rows == []
    ingest(measurement("WARN"))
    id = only_event()
    assert run() == 1
    i = Repo.one!(Incident)

    assert {:ok, _} =
             Monitoring.acknowledge(
               i.id,
               %{
                 "mode" => "until_incident_ends",
                 "revision" => i.acknowledgement_revision,
                 "attention_revision" => i.attention_revision
               },
               "hold",
               at()
             )

    assert run() == 1

    assert [%{actions: [%{"status" => "held"}], gates: [%{"reason" => "acknowledgement"}]}] =
             NotificationComparison.report(id).comparison

    ingest(measurement("OK", 2))
    assert run() == 1
    assert [%{next_due_at: nil}] = NotificationComparison.report(id).comparison
    assert run() == 0
  end

  # Synchronize on the actual PostgreSQL operation, without sleeps or hooks
  # in production. A blocked connection rolls back when its owner dies.
  def pause_query(_, _, %{query: query}, parent) do
    if marker = Process.get(:pause_sql) do
      if String.contains?(query, marker) do
        Process.delete(:pause_sql)
        send(parent, {:paused, self()})

        receive do
          :continue -> :ok
        after
          5000 -> exit(:test_timeout)
        end
      end
    end
  end

  defp watch_queries do
    :ok =
      :telemetry.attach(__MODULE__, [:mondek, :repo, :query], &__MODULE__.pause_query/4, self())

    on_exit(fn -> :telemetry.detach(__MODULE__) end)
  end

  @tag capture_log: true
  test "worker death before commit rolls back links and after commit replay cannot duplicate a decision" do
    install(project())
    ingest(measurement("CRIT"))
    original = delivery()
    assert {:ok, 1} = NotificationComparison.tick()
    [job] = jobs()
    watch_queries()

    for marker <- ["INSERT INTO notification_intentions", "commit"] do
      {pid, ref} =
        spawn_monitor(fn ->
          Process.put(:pause_sql, marker)
          NotificationComparison.perform(job)
        end)

      assert_receive {:paused, ^pid}, 2000
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 2000
      expected = if marker == "commit", do: 1, else: 0
      assert [[^expected]] = Repo.query!("SELECT count(*) FROM notification_decisions").rows
    end

    assert :ok = NotificationComparison.perform(job)
    assert [[1]] = Repo.query!("SELECT count(*) FROM notification_intentions").rows
    assert delivery() == original
  end

  test "ingestion and policy installation serialize either side of the revision pointer" do
    install(project())
    watch_queries()

    first =
      Task.async(fn ->
        Process.put(:pause_sql, "INSERT INTO notification_decision_work")
        ingest(measurement("WARN"))
      end)

    one = first.pid
    assert_receive {:paused, ^one}, 2000

    second =
      Task.async(fn ->
        Process.put(:pause_sql, "UPDATE notification_policy_pointer")
        install(put_in(project(), ["routes", Access.at(0), "destinations"], ["b"]))
      end)

    send(one, :continue)
    assert disposition(Task.await(first)) == "current"
    two = second.pid
    assert_receive {:paused, ^two}, 2000
    third = Task.async(fn -> ingest(measurement("CRIT", 2)) end)
    send(two, :continue)
    assert Task.await(second) == 2
    assert disposition(Task.await(third)) == "current"

    assert [[1], [2]] =
             Repo.query!(
               "SELECT policy_revision FROM notification_decision_work ORDER BY policy_revision"
             ).rows

    assert run() == 2

    assert [[2, "b"]] =
             Repo.query!(
               "SELECT w.policy_revision,d.actions->0->'destinations'->>0 FROM notification_decision_work w JOIN notification_decisions d USING(event_id) WHERE d.actions->0->>'status'='direct'"
             ).rows
  end

  defp original_page(id) do
    report = NotificationComparison.report(id)

    assert %{
             "status" => "compared",
             "actions" => [
               %{
                 "recipient" => "ops",
                 "preference" => %{"urgency" => "immediate", "origin" => "installation_default"},
                 "rule_id" => "urgent",
                 "intended_destinations" => ["c"]
               }
             ]
           } = report.policy_choices

    assert [[1]] =
             Repo.query!("SELECT count(*) FROM notification_intentions WHERE event_id=$1", [
               Ecto.UUID.dump!(id)
             ]).rows

    report
  end

  test "a page remains visible after closure and a later policy edit" do
    install(project())
    ingest(measurement("CRIT"))
    id = only_event()
    assert run() == 1
    initial = original_page(id)
    assert [%{actions: [%{"status" => "direct", "destinations" => ["c"]}]}] = initial.comparison
    install(put_in(project(), ["routes", Access.at(0), "destinations"], ["b"]))
    ingest(measurement("OK", 2))
    assert run() == 1
    closed = original_page(id)
    assert closed.policy_choices == initial.policy_choices
    assert [%{actions: [%{"status" => "ended", "destinations" => []}]}] = closed.comparison
  end

  test "recovery before first evaluation still records the original page" do
    install(project())
    ingest(measurement("CRIT"))
    id = only_event()
    ingest(measurement("OK", 2))
    assert run() == 1

    assert [%{actions: [%{"status" => "ended", "reason" => "native_evidence_ended"}]}] =
             original_page(id).comparison

    assert Repo.aggregate(Attempt, :count) == 0
  end

  test "acknowledgement before evaluation holds the original page and revocation hides recipient evidence" do
    install(project())
    ingest(measurement("CRIT"))
    id = only_event()
    i = Repo.one!(Incident)

    assert {:ok, _} =
             Monitoring.acknowledge(
               i.id,
               %{
                 "mode" => "until_incident_ends",
                 "revision" => i.acknowledgement_revision,
                 "attention_revision" => i.attention_revision
               },
               "hold",
               at()
             )

    assert run() == 1
    initial = original_page(id)

    assert [
             %{
               actions: [
                 %{"status" => "held", "destinations" => [], "reason" => "acknowledgement"}
               ]
             }
           ] = initial.comparison

    assert {:ok, "pending"} =
             NotificationRestrictions.deny(Ecto.UUID.generate(), "ops", "*", "operator")

    assert run() == 1
    revoked = original_page(id)
    assert revoked.policy_choices == initial.policy_choices

    assert [%{recipient: nil, actions: [], gates: [%{"reason" => "no_current_grant"}]}] =
             revoked.comparison
  end

  test "a second recipient retaining access cannot hide a revocation" do
    m = project()
    [ops] = m["recipients"]
    [health, runner] = m["mappings"]

    second = %{
      "id" => "second",
      "destinations" => ["b"],
      "fallback" => "b",
      "interrupting" => ["b"]
    }

    install(%{
      m
      | "recipients" => [%{ops | "destinations" => ~w(a c), "interrupting" => ["c"]}, second],
        "routes" =>
          m["routes"] ++
            [
              %{
                hd(m["routes"])
                | "id" => "second-page",
                  "recipient" => "second",
                  "destinations" => ["b"]
              }
            ],
        "mappings" => [health, runner, %{health | "id" => "other", "recipient" => "second"}]
    })

    ingest(measurement("CRIT"))
    id = only_event()
    assert run() == 1
    original = NotificationComparison.report(id)
    assert original.blocked == []

    assert {:ok, "pending"} =
             NotificationRestrictions.deny(Ecto.UUID.generate(), "ops", "*", "operator")

    assert run() == 1
    report = NotificationComparison.report(id)
    assert original.policy_choices == report.policy_choices

    assert [
             %{
               "recipient" => "ops",
               "status" => "blocked",
               "reason" => "no_current_grant",
               "fact_id" => fact
             }
           ] = report.blocked

    assert [%{recipient: "second", actions: [%{"fact_id" => ^fact, "destinations" => ["b"]}]}] =
             report.comparison
  end

  defp sample(h, t) do
    now = DateTime.add(at(), t)
    time = Monitoring.iso(now)

    r =
      measurement(h, t + 1, %{"evaluated_at" => time, "started_at" => time})
      |> put_in(["results", Access.at(0), "source_at"], time)

    assert disposition(ingest(r, now)) == "current"
    now
  end

  test "a temporary flap recovery remains a native boundary" do
    install(project())
    :ok = Mondek.FlappingPolicy.save("observe", 0)

    for {h, t} <- Enum.with_index(~w(WARN OK WARN OK WARN OK)) do
      now = sample(h, t)

      if t == 4 do
        for o <- Repo.all(from o in Occurrence, where: o.inserted_at == ^now) do
          Mondek.NotificationWorker.begin_attempt(o.id, now)
        end
      end
    end

    assert run() > 0

    [[id]] =
      Repo.query!(
        "SELECT event_id::text FROM notification_decision_work WHERE evidence->>'purpose'='flapping_recovery'"
      ).rows

    assert %{
             policy_choices: %{"status" => "not_compared", "reason" => "flapping_recovery"},
             comparison: [
               %{actions: [%{"status" => "not_compared", "reason" => "flapping_recovery"}]}
             ]
           } = NotificationComparison.report(id)
  end

  test "native transitions survive skipped recoveries and temporary OK never closes a named debt" do
    install(project())
    :ok = Mondek.FlappingPolicy.save("observe", 0)
    for {h, t} <- Enum.with_index(~w(WARN OK WARN OK WARN OK)), do: sample(h, t)

    [[owner, opening, recovery]] =
      Repo.query!("""
      SELECT a.owner_id::text,a.evidence,b.evidence
      FROM notification_decision_work a JOIN notification_decision_work b USING(owner_id)
      WHERE a.evidence#>>'{boundary,flap_event}'='started'
      AND b.evidence#>>'{boundary,kind}'='flapping_recovery'
      """).rows

    assert %{"episode_id" => episode, "kind" => "firing", "flap_mode" => "observe"} =
             opening["boundary"]

    assert is_binary(episode)
    assert %{"episode_id" => ^episode, "flap_event" => "active"} = recovery["boundary"]
    assert recovery["outcome"] == "skipped"
    assert recovery["incident_id"] == opening["incident_id"]
    assert [%{"severity" => "OK"}] = recovery["facts"]

    alias Mondek.NotificationDecisionControls, as: Controls

    assert {:ok, :checked} =
             Repo.transaction(fn ->
               context = Controls.lock("individual", owner, opening)
               refute Controls.terminal?(context, opening)

               assert {_, _, true} =
                        Controls.qualification(context, opening, DateTime.add(at(), 5), %{})

               :checked
             end)

    withdraw_source_fixture(opening["assignment_id"], "Removed", DateTime.add(at(), 6))

    assert {:ok, true} =
             Repo.transaction(fn ->
               context = Controls.lock("individual", owner, opening)
               Controls.terminal?(context, opening)
             end)
  end

  test "legacy suppression cannot decide a separate recipient's admission" do
    install(project())
    sample("CRIT", 0)

    [[owner, evidence]] =
      Repo.query!("SELECT owner_id::text,evidence FROM notification_decision_work").rows

    alias Mondek.NotificationDecisionControls, as: Controls

    assert {:ok, :checked} =
             Repo.transaction(fn ->
               context = Controls.lock("individual", owner, evidence)

               for outcome <- ~w(native_only suppressed) do
                 legacy = Map.put(evidence, "outcome", outcome)
                 assert {_, _, true} = Controls.evaluate(context, legacy, at(), %{})

                 assert {[%{"supporters" => [%{"eligible" => true, "denied" => ["ops"]}]}], [],
                         false} =
                          Controls.qualification(context, legacy, at(), %{"*" => ["ops"]})
               end

               :checked
             end)

    [o | _] = Repo.all(Occurrence)

    refute Map.has_key?(
             Monitoring.public(Map.put(o, :projection, %{"private" => true})),
             "projection"
           )
  end

  test "no project creates no comparison work" do
    ingest(measurement("CRIT"))
    assert Repo.aggregate(Occurrence, :count) == 2
    assert run() == 0
    assert jobs() == []
  end

  for scope <- ~w(selected episode) do
    test "monitoring holds round-trip for #{scope} coverage without repeating the reason" do
      install(project())
      now = DateTime.add(at(), 172_800)
      assert {:ok, _} = Mondek.MonitoringLoss.reconcile(DateTime.add(at(), 86400))
      assert {:ok, _} = Mondek.MonitoringLoss.reconcile(now)
      loss = Repo.one!(Mondek.MonitoringIncident)
      [a, b, _] = loss.active_gap_ids

      opts = %{
        "scope" => unquote(scope),
        "mode" => "until_incident_ends",
        "revision" => loss.acknowledgement_revision,
        "attention_revision" => loss.attention_revision
      }

      {opts, held} =
        if opts["scope"] == "selected",
          do: {Map.put(opts, "gap_ids", [a, b]), [a, b]},
          else: {opts, loss.active_gap_ids}

      assert {:ok, _} = Mondek.MonitoringLoss.acknowledge(loss.id, opts, "Hold", now)
      assert run() == 1

      assert [[1]] =
               Repo.query!(
                 "SELECT jsonb_array_length(gates) FROM notification_decisions WHERE active"
               ).rows

      assert [%{actions: actions, gates: gates}] =
               NotificationComparison.report(only_event()).comparison

      assert Enum.sort(held) ==
               Enum.sort(
                 for %{"reason" => "acknowledgement", "fact" => id, "until" => nil} <- gates,
                     do: id
               )

      assert Enum.sort(held) ==
               Enum.sort(for %{"status" => "held", "fact_id" => id} <- actions, do: id)
    end
  end

  test "monitoring loss uses distinct native interruption identities" do
    install(project())
    assert {:ok, _} = Mondek.MonitoringLoss.reconcile(DateTime.add(at(), 86400))
    assert {:ok, _} = Mondek.MonitoringLoss.reconcile(DateTime.add(at(), 172_800))
    assert run() > 0
    assert [%{actions: actions}] = NotificationComparison.report(only_event()).comparison
    assert length(actions) == 3

    assert [[1, 3]] =
             Repo.query!(
               "SELECT jsonb_array_length(actions), jsonb_array_length(actions->0->'fact_ids') FROM notification_decisions WHERE active"
             ).rows

    assert [[6, 3]] =
             Repo.query!(
               "SELECT count(*),count(DISTINCT f.native_id) FROM notification_decision_facts l JOIN notification_event_facts f ON f.id=l.fact_id"
             ).rows

    assert Enum.all?(actions, &(&1["destinations"] == ["a"]))

    assert Enum.sort(Enum.map(actions, & &1["fact_id"])) ==
             Enum.sort(Repo.one!(Mondek.MonitoringIncident).active_gap_ids)
  end
end
