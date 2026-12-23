# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationNativeQualificationTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    MonitoringGap,
    MonitoringIncident,
    MonitoringLoss,
    NotificationFanout,
    NotificationPolicy,
    NotificationPolicyFixture,
    NotificationProjectPreview
  }

  alias Mondek.NotificationQualification, as: Qualification

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    NotificationFanout.configure(dir, "https://example.invalid", ~w(a b c d))
    NotificationPolicyFixture.reset!()
    on_exit(&NotificationPolicyFixture.reset!/0)
    connect()
    runner = control()["installation_id"]

    health = %{
      "kind" => "health",
      "runner_id" => runner,
      "source_id" => "controller-fixture-source"
    }

    manifest = %{
      "version" => 1,
      "operator" => %{"recipient" => "ops", "destination" => "c"},
      "recipients" => [
        %{"id" => "ops", "destinations" => ["c"], "fallback" => "c"},
        %{"id" => "support", "destinations" => ["d"], "fallback" => "d"}
      ],
      "mappings" => [
        %{"id" => "health", "recipient" => "ops", "match" => health},
        %{"id" => "support", "recipient" => "support", "match" => health},
        %{
          "id" => "runner",
          "recipient" => "ops",
          "match" => %{"kind" => "runner", "runner_id" => runner}
        }
      ],
      "routes" => []
    }

    assert {:ok, %{valid: true} = preview} =
             NotificationProjectPreview.review(%{"manifest" => manifest})

    assert {:ok, 1} = NotificationPolicy.install(manifest, preview.review_token, 0, "operator")
    :ok
  end

  defp sample(h, t, output \\ "capacity", impacts \\ []) do
    now = DateTime.add(at(), t)
    time = Monitoring.iso(now)

    id =
      case output do
        "capacity" -> "10000000-0000-4000-8000-000000000001"
        "readiness" -> "10000000-0000-4000-8000-000000000002"
        "backlog" -> "10000000-0000-4000-8000-000000000003"
      end

    r =
      measurement(h, t + 1, %{"evaluated_at" => time, "started_at" => time, "assignment_id" => id})
      |> put_in(["results", Access.at(0), "source_at"], time)
      |> put_in(["results", Access.at(0), "key"], output)

    r = if impacts == [], do: r, else: put_in(r, ["results", Access.at(0), "impacts"], impacts)
    assert disposition(ingest(r, now)) == "current"
    r["id"]
  end

  defp event(replay) do
    [[id]] =
      Repo.query!(
        "SELECT id::text FROM notification_events WHERE replay_key=$1 AND kind='individual'",
        [replay]
      ).rows

    id
  end

  defp stage(event) do
    assert {:ok, rows} = Qualification.stage(event)
    Enum.sort_by(rows, & &1.destination)
  end

  defp deliver(row, result) do
    assert {:ok, {_, attempt, body}} = Qualification.admit(row.id)
    assert {:ok, _} = Qualification.finish(attempt.id, result)
    Jason.decode!(body)
  end

  test "a named attempt cannot create legacy closure or a legacy retry" do
    open = event(sample("CRIT", 0))
    [first, other] = stage(open)
    assert {:ok, {_, attempt, _}} = Qualification.admit(first.id)
    assert {:error, :not_found} = Monitoring.retry_notification(first.id, "Reopen")

    assert {:error, :named_admission_required} =
             Mondek.NotificationWorker.begin_attempt(first.id, at())

    sample("OK", 1)
    refute Repo.exists?(from o in Occurrence, where: o.kind == "resolved")
    assert {:ok, :ended} = Qualification.admit(other.id)
    [closure] = stage(open)
    assert closure.destination == first.destination
    assert closure.kind == "resolved"
    assert {:ok, _} = Qualification.finish(attempt.id, :accepted)
    assert [^closure] = stage(open)
    assert deliver(closure, :accepted)["kind"] == "resolved"
  end

  test "flapping keeps accepted and failed receivers separate and preserves the final recovery" do
    for {h, t} <- Enum.with_index(~w(WARN OK WARN OK)), do: sample(h, t)
    open = event(sample("WARN", 4))
    [a, b] = stage(open)
    assert deliver(a, :accepted)["flap_event"] == "started"
    assert deliver(b, :failed)["flap_event"] == "started"
    assert stage(event(sample("OK", 5))) == []
    [retry] = stage(event(sample("WARN", 6)))
    assert retry.destination == b.destination
    assert deliver(retry, :accepted)["flap_event"] == "started"
    [higher_a, higher_b] = stage(event(sample("CRIT", 7)))
    assert higher_a.destination == a.destination
    assert higher_b.destination == b.destination
    sample("OK", 8)
    sample("OK", 3609)
    sample("OK", 3610)
    [end_a, end_b] = stage(open)
    assert end_a.kind == "resolved" and end_b.kind == "resolved"
    assert [end_a.destination, end_b.destination] == [a.destination, b.destination]

    refute Repo.exists?(
             from o in Occurrence,
               where: is_nil(o.projection) and o.destination in ["webhook:c", "webhook:d"]
           )
  end

  test "the severity ceiling and the latest accepted impacts advance independently" do
    for {h, t} <- Enum.with_index(~w(WARN OK WARN OK)), do: sample(h, t)
    [first, second] = stage(event(sample("CRIT", 4)))
    assert {:ok, {_, late, _}} = Qualification.admit(first.id)
    deliver(second, :accepted)
    writes = [%{"key" => "writes", "label" => "Writes blocked"}]
    reads = [%{"key" => "reads", "label" => "Reads blocked"}]
    for row <- stage(event(sample("WARN", 5, "capacity", writes))), do: deliver(row, :accepted)
    assert {:ok, _} = Qualification.finish(late.id, :accepted)
    assert stage(event(sample("CRIT", 6, "capacity", writes))) == []
    [left, right] = stage(event(sample("WARN", 7, "capacity", reads)))
    deliver(left, :accepted)
    deliver(right, :failed)
    [changed] = stage(event(sample("WARN", 8, "capacity", writes)))
    assert changed.destination == left.destination
    assert deliver(changed, :accepted)["impacts"] == [%{"key" => "writes"}]
  end

  test "a delayed temporary recovery expires on a fresh failure without settling the final closure" do
    :ok = Mondek.FlappingPolicy.save("observe", 0)
    for {h, t} <- Enum.with_index(~w(WARN OK WARN OK)), do: sample(h, t)
    open = event(sample("WARN", 4))
    [first, _] = stage(open)
    deliver(first, :accepted)
    # Only one legacy endpoint attempted this failure. Its mixed recovery
    # cannot decide whether a named receiver has its own recovery debt.
    legacy = Repo.get_by!(Occurrence, incident_id: first.incident_id, destination: "webhook:a")

    assert {:ok, {_, _}} =
             Mondek.NotificationWorker.begin_attempt(legacy.id, DateTime.add(at(), 4))

    id = event(sample("OK", 5))

    assert [["native_only"]] =
             Repo.query!(
               "SELECT evidence->>'outcome' FROM notification_decision_work WHERE event_id=$1",
               [Ecto.UUID.dump!(id)]
             ).rows

    [recovery] = stage(id)
    assert recovery.destination == first.destination
    assert recovery.kind == "flapping_recovery"
    sample("WARN", 6)
    assert {:ok, :ended} = Qualification.admit(recovery.id)
    sample("OK", 7)
    sample("OK", 3609)
    sample("OK", 3610)
    [closure] = stage(open)
    assert closure.destination == first.destination
    assert closure.kind == "resolved"
  end

  defp outage do
    previous = Application.get_env(:mondek, :monitoring_loss_grace_seconds)
    Application.put_env(:mondek, :monitoring_loss_grace_seconds, 5)
    on_exit(fn -> Application.put_env(:mondek, :monitoring_loss_grace_seconds, previous) end)
    for output <- ~w(capacity readiness backlog), do: sample("UNKNOWN", 1, output)
    assert {:ok, _} = MonitoringLoss.reconcile(DateTime.add(at(), 6))
    loss = Repo.one!(MonitoringIncident)

    [[event]] =
      Repo.query!("SELECT id::text FROM notification_events WHERE kind='monitoring'").rows

    rows = stage(event)
    assert length(rows) == 3

    gap =
      Repo.one!(
        from g in MonitoringGap,
          where:
            fragment("?->>'assignment_id'=?", g.details, "10000000-0000-4000-8000-000000000001")
      )

    free = Enum.find(rows, &(&1.projection["fact"] == gap.identity))
    {loss, event, free, rows -- [free]}
  end

  for ending <- [:manual, :timed, :automatic] do
    @ending ending
    test "a selected interruption after #{ending} acknowledgement end keeps its own identity" do
      {loss, event, chosen, _} = outage()

      opts = %{
        "revision" => 0,
        "attention_revision" => loss.attention_revision,
        "scope" => "selected",
        "gap_ids" => [chosen.projection["fact"]],
        "mode" => "until_incident_ends"
      }

      opts =
        if @ending == :timed,
          do: Map.merge(opts, %{"mode" => "duration", "seconds" => 30}),
          else: opts

      assert {:ok, _} =
               MonitoringLoss.acknowledge(loss.id, opts, "Only one", DateTime.add(at(), 7))

      if @ending == :timed do
        assert Monitoring.acknowledgement_active?(Repo.reload!(loss), DateTime.add(at(), 36))
        refute Monitoring.acknowledgement_active?(Repo.reload!(loss), DateTime.add(at(), 37))
      else
        assert {:ok, :held} = Qualification.admit(chosen.id)
      end

      case @ending do
        :manual ->
          assert {:ok, _} =
                   reviewed_monitoring_acknowledgement_fixture(
                     loss.id,
                     0,
                     "Resume",
                     DateTime.add(at(), 8)
                   )

        :automatic ->
          sample("OK", 8)

        :timed ->
          :ok
      end

      refute Monitoring.acknowledgement_active?(Repo.reload!(loss), DateTime.add(at(), 37))

      if @ending == :automatic do
        assert {:ok, :ended} = Qualification.admit(chosen.id)
        sample("UNKNOWN", 9)
        assert {:ok, _} = MonitoringLoss.reconcile(DateTime.add(at(), 14))

        [[added]] =
          Repo.query!(
            "SELECT id::text FROM notification_events WHERE kind='monitoring' AND id<>$1",
            [Ecto.UUID.dump!(event)]
          ).rows

        [fresh] = stage(added)
        refute fresh.projection["fact"] == chosen.projection["fact"]
        assert deliver(fresh, :accepted)["fact_id"] == fresh.projection["fact"]
      else
        assert Enum.any?(stage(event), &(&1.id == chosen.id))
        assert deliver(chosen, :accepted)["fact_id"] == chosen.projection["fact"]
      end
    end
  end

  test "withdrawn interruptions never borrow another member's restoration evidence" do
    {_, event, chosen, others} = outage()
    for row <- [chosen | others], do: deliver(row, :accepted)

    withdraw_source_fixture(
      "10000000-0000-4000-8000-000000000001",
      "Removed",
      DateTime.add(at(), 7)
    )

    sample("OK", 8, "readiness")
    sample("OK", 8, "backlog")
    closures = stage(event)
    assert length(closures) == 3

    for row <- closures do
      body = deliver(row, :accepted)

      if row.projection["fact"] == chosen.projection["fact"] do
        assert body["kind"] == "withdrawal"
      else
        assert body["kind"] == "monitoring_restored"
      end
    end
  end

  test "large interruptions replay and coalesce across staging pages with exact terminal scope" do
    template = Repo.one!(from s in Mondek.ResultStream, order_by: s.id, limit: 1)

    for i <- 1..36 do
      Repo.insert!(%Mondek.ResultStream{
        assignment_id: template.assignment_id,
        result_key: "extra-#{i}",
        label: "Extra #{i}",
        target: template.target,
        environment: template.environment
      })
    end

    assert {:ok, _} = MonitoringLoss.reconcile(at())
    assert {:ok, _} = MonitoringLoss.reconcile(DateTime.add(at(), 86_400))

    [[event]] =
      Repo.query!("SELECT id::text FROM notification_events WHERE kind='monitoring'").rows

    assert_raise ArgumentError, ~r/independent transactions/, fn ->
      Repo.transaction(fn -> Qualification.stage(event) end)
    end

    rows = stage(event)
    assert length(rows) == 39
    assert MapSet.size(MapSet.new(rows, & &1.projection["fact"])) == 39
    assert Enum.map(stage(event), & &1.id) == Enum.map(rows, & &1.id)

    pair = [hd(rows), List.last(rows)]
    assert {:ok, envelope} = Qualification.admit_group(Enum.map(pair, & &1.id))
    assert {:ok, :ok} = Qualification.finish_group(envelope.id, :accepted)
    Repo.update_all(Mondek.ResultStream, set: [retired_at: DateTime.add(at(), 86_401)])
    assert {:ok, _} = MonitoringLoss.reconcile(DateTime.add(at(), 86_402))

    closures = stage(event)
    assert length(closures) == 2

    assert MapSet.new(closures, & &1.projection["fact"]) ==
             MapSet.new(pair, & &1.projection["fact"])

    assert Enum.all?(closures, &(&1.projection["boundary"] == "withdrawal"))
    assert MapSet.new(stage(event), & &1.id) == MapSet.new(closures, & &1.id)
  end

  test "an acknowledgement splits coalesced attempts and the terminal scope remains exact" do
    {loss, event, held, [left, right]} = outage()

    opts = %{
      "revision" => 0,
      "attention_revision" => loss.attention_revision,
      "scope" => "selected",
      "gap_ids" => [held.projection["fact"]],
      "mode" => "until_incident_ends"
    }

    assert {:ok, _} =
             MonitoringLoss.acknowledge(loss.id, opts, "Investigating", DateTime.add(at(), 7))

    assert {:error, :held} = Qualification.admit_group([left.id, right.id, held.id])

    for row <- [held, left, right] do
      assert Repo.get!(Mondek.CorrelationCredit, row.id).spent == 0
      refute Repo.exists?(from a in Attempt, where: a.occurrence_id == ^row.id)
    end

    assert {:ok, envelope} = Qualification.admit_group([right.id, left.id])

    assert %{"kind" => "interruptions", "count" => 2, "members" => members} =
             Jason.decode!(envelope.body)

    expected = MapSet.new([left, right], & &1.projection["fact"])
    assert MapSet.new(members, & &1["fact_id"]) == expected
    digest = :crypto.hash(:sha256, envelope.body)

    assert [[^digest, 2]] =
             Repo.query!(
               "SELECT digest,count(*) FROM notification_envelope_members WHERE envelope_id=$1 GROUP BY digest",
               [Ecto.UUID.dump!(envelope.id)]
             ).rows

    receipt = Repo.get_by!(Attempt, occurrence_id: left.id)
    assert {:error, :envelope_receipt_required} = Qualification.finish(receipt.id, :accepted)
    for output <- ~w(capacity readiness backlog), do: sample("OK", 8, output)
    closures = stage(event)
    assert length(closures) == 2
    assert MapSet.new(closures, & &1.projection["fact"]) == expected
    assert {:ok, :ok} = Qualification.finish_group(envelope.id, :accepted)

    for row <- [left, right] do
      assert Repo.reload!(row).status == "delivered"
      assert Repo.get!(Mondek.CorrelationCredit, row.id).spent == 1
    end

    assert {:ok, :ended} = Qualification.admit(held.id)
    assert MapSet.new(stage(event), & &1.id) == MapSet.new(closures, & &1.id)

    assert {:ok, "pending"} =
             Mondek.NotificationRestrictions.deny(Ecto.UUID.generate(), "ops", "*", "operator")

    for row <- closures, do: assert({:ok, :blocked} = Qualification.admit(row.id))
    assert MapSet.new(Qualification.issues(), & &1.id) == MapSet.new(closures, & &1.id)
  end

  test "a selected interruption stays held and only an attempted member earns restoration" do
    {loss, event, free, [held, unattempted]} = outage()
    fact = free.projection["fact"]

    opts = %{
      "revision" => 0,
      "attention_revision" => loss.attention_revision,
      "scope" => "selected",
      "gap_ids" => [held.projection["fact"]],
      "mode" => "until_incident_ends"
    }

    assert {:ok, _} =
             MonitoringLoss.acknowledge(loss.id, opts, "Only one", DateTime.add(at(), 7))

    assert {:ok, :held} = Qualification.admit(held.id)
    assert deliver(free, :failed)["fact_id"] == fact
    sample("OK", 8)
    [restored] = Enum.filter(stage(event), &(&1.kind == "resolved"))
    assert restored.projection["fact"] == fact
    assert deliver(restored, :accepted)["kind"] == "monitoring_restored"
    sample("OK", 9, "readiness")
    sample("OK", 9, "backlog")
    assert {:ok, :ended} = Qualification.admit(unattempted.id)
    assert {:ok, :ended} = Qualification.admit(held.id)
    assert [restored.id] == Enum.map(stage(event), & &1.id)
  end
end
