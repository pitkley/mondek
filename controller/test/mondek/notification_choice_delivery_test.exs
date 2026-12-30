# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationChoiceDeliveryTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    ChoiceFixture,
    NotificationPolicy,
    NotificationQualification,
    NotificationSelection,
    NotificationStagingWorker
  }

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} = context do
    pid =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit, plug: {Mondek.NotificationFanout, self()}, port: 0, ip: {127, 0, 0, 1}},
          id: :pager
        )
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    Mondek.NotificationFanout.configure(dir, "http://127.0.0.1:#{port}")

    relay =
      if context[:smtp] do
        relay = Mondek.SMTPFixture.receiver()
        config = Keyword.put(Mondek.SMTPFixture.config(relay.smtp_port), :destination_id, "b")
        file = Application.fetch_env!(:mondek, :notification_destinations)
        file = put_in(file.destinations["b"], %{type: :smtp, to: config[:to], label: "Mail"})

        Application.put_env(:mondek, :notification_destinations, %{
          file
          | smtp: %{config[:to] => config}
        })

        relay
      end

    connect()
    Mondek.NotificationComparisonFixture.install!()
    on_exit(fn -> Mondek.NotificationTransactions.reserve(false) end)
    original = NotificationPolicy.snapshot!(1).manifest
    [primary, secondary, runner] = original["mappings"]

    manifest = %{
      original
      | "mappings" => [primary, put_in(secondary, ["match", "source_id"], "other"), runner]
    }

    manifest = put_in(manifest, ["defaults", "warn"], "immediate")
    {:ok, preview} = Mondek.NotificationProjectPreview.review(%{"manifest" => manifest})

    {:ok, 2} =
      NotificationPolicy.install(manifest, preview.review_token, 1, "operator", live: true)

    assert disposition(ingest(measurement(context[:initial] || "CRIT"))) == "current"
    [[event]] = Repo.query!("SELECT event_id::text FROM notification_decision_work").rows

    group = %{
      ChoiceFixture.group()
      | "selectable" => [%{secondary | "id" => "backup"}],
        "alternatives" => [
          %{
            "id" => "email",
            "sends" => [%{"recipient" => "support", "destination" => "b", "urgency" => "routine"}],
            "omissions" => [
              %{"recipient" => "ops", "destination" => "a", "disposition" => "replaced"}
            ]
          }
        ]
    }

    assert {:ok, []} = NotificationStagingWorker.stage_choices(event, [group], 0, 1)
    [[id]] = Repo.query!("SELECT id FROM notification_selections").rows
    %{event: event, group: group, id: id, relay: relay}
  end

  defp select_email(%{event: event, id: id} = c) do
    if c.relay do
      roles = %{
        {"ops", "a", "immediate"} => "page_owner",
        {"support", "b", "routine"} => "email_backup"
      }

      provider = ChoiceFixture.provider(event, [c.group], roles)

      config =
        put_in(
          provider.config,
          [:permissions, :audiences, "support"],
          provider.config.permissions.provider
        )

      Mondek.NotificationDispatch.publish(provider.source, config)
      task = Task.async(fn -> Mondek.NotificationDispatch.run(id, provider.source) end)
      assert_receive {:request, pid, _, _}, 1000
      send(pid, {:reply, 1})
      Task.await(task)
      assert [["email"]] = Repo.query!("SELECT outcome FROM notification_selections").rows
    else
      assert {:ok, :ok} = Repo.transaction(fn -> NotificationSelection.choose!(id, "email") end)
    end

    assert {:ok, [row]} = NotificationQualification.stage(event)
    assert row.projection["destination"] == "b"
    unless c.relay, do: assert(row.destination == "webhook:b")
    assert row.projection["delivery_class"] == "routine"
    refute row.projection["exact_case_eligible"]
    refute row.projection["batch"]
    assert {:ok, [^row]} = NotificationQualification.stage(event)
    row
  end

  test "a replacement owns retries and only the attempted receiver gets recovery", c do
    row = select_email(c)
    assert {:ok, {_, first, bytes}} = NotificationQualification.admit(row.id)
    assert %{"requested_urgency" => "immediate", "urgency" => "routine"} = Jason.decode!(bytes)
    assert {:ok, _} = NotificationQualification.finish(first.id, :failed)
    assert {:ok, {_, second, ^bytes}} = NotificationQualification.admit(row.id)
    assert {:ok, _} = NotificationQualification.finish(second.id, :accepted)
    assert disposition(ingest(measurement("OK", 2))) == "current"

    [[event]] =
      Repo.query!(
        "SELECT event_id::text FROM notification_decision_work WHERE event_id::text<>$1",
        [c.event]
      ).rows

    assert {:ok, [closure]} = NotificationQualification.stage(event)
    assert closure.destination == row.destination
    assert {:ok, {_, _, body}} = NotificationQualification.admit(closure.id)
    assert Jason.decode!(body)["kind"] == "resolved"
    assert Repo.aggregate(Occurrence, :count) == 2
  end

  defp deliver(row) do
    job =
      Repo.one!(
        from j in Oban.Job,
          where:
            j.worker == "Mondek.RoutedNotificationWorker" and
              fragment("?->>'occurrence_id'=?", j.args, ^row.id)
      )

    Mondek.RoutedNotificationWorker.perform(job)
  end

  @tag :smtp
  test "a real SMTP refusal retries only the selected email and closes it", c do
    row = select_email(c)
    Mondek.SMTPFixture.request(c.relay, "/control", %{mode: "refuse"})
    assert {:snooze, _} = deliver(row)
    assert Repo.reload!(row).status == "retrying"
    Mondek.SMTPFixture.request(c.relay, "/control", %{mode: "accept"})
    assert :ok = deliver(row)
    assert disposition(ingest(measurement("OK", 2))) == "current"

    [[event]] =
      Repo.query!(
        "SELECT event_id::text FROM notification_decision_work WHERE event_id::text<>$1",
        [c.event]
      ).rows

    assert {:ok, [closure]} = NotificationQualification.stage(event)
    assert :ok = deliver(closure)
    assert [first, last] = Mondek.SMTPFixture.request(c.relay, "/records")
    assert first["body"] =~ "Immediate requested"
    assert first["body"] =~ "Routine selected"
    assert last["occurrence_id"] == closure.id
    refute_receive {:received, "/a", _}
  end

  test "denial after a failed attempt blocks retry and closure without paging", c do
    row = select_email(c)
    assert {:ok, {_, attempt, _}} = NotificationQualification.admit(row.id)
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :failed)

    assert {:ok, "pending"} =
             Mondek.NotificationRestrictions.deny(
               Ecto.UUID.generate(),
               "support",
               "*",
               "operator"
             )

    assert {:ok, :blocked} = NotificationQualification.admit(row.id)
    assert disposition(ingest(measurement("OK", 2))) == "current"

    [[event]] =
      Repo.query!(
        "SELECT event_id::text FROM notification_decision_work WHERE event_id::text<>$1",
        [c.event]
      ).rows

    assert {:ok, [closure]} = NotificationQualification.stage(event)
    assert {:ok, :blocked} = NotificationQualification.admit(closure.id)
    assert Repo.aggregate(Attempt, :count) == 1
  end

  test "an unattempted replacement has no closure debt", c do
    row = select_email(c)
    assert disposition(ingest(measurement("OK", 2))) == "current"

    [[event]] =
      Repo.query!(
        "SELECT event_id::text FROM notification_decision_work WHERE event_id::text<>$1",
        [c.event]
      ).rows

    assert {:ok, []} = NotificationQualification.stage(event)
    assert Repo.reload!(row).status == "superseded"
    assert Repo.aggregate(Attempt, :count) == 0
  end

  test "ordinary staging keeps a replaced page omitted across attention changes", c do
    row = select_email(c)
    latest = change("WARN")
    assert {:ok, [same]} = NotificationQualification.stage(latest)
    assert same.id == row.id
    assert Repo.aggregate(Occurrence, :count) == 1
  end

  test "an unattempted choice follows a decrease in attention with the same credit", c do
    row = select_email(c)
    assert disposition(ingest(measurement("WARN", 2))) == "current"
    assert {:ok, []} = NotificationQualification.stage(c.event)
    assert Repo.aggregate(Occurrence, :count) == 1
    assert {:ok, {updated, _, bytes}} = NotificationQualification.admit_routed(row.id)
    assert updated.obligation_id == row.obligation_id
    assert updated.destination == row.destination

    assert %{"health" => "WARN", "urgency" => "routine", "requested_urgency" => "immediate"} =
             Jason.decode!(bytes)

    assert Repo.get!(Mondek.CorrelationCredit, updated.id).spent == 1
  end

  test "an expired decision cannot bypass a denial", c do
    Repo.query!("UPDATE notification_selections SET deadline=now()")

    assert {:ok, "pending"} =
             Mondek.NotificationRestrictions.deny(Ecto.UUID.generate(), "ops", "*", "operator")

    assert {:ok, :ok} = Mondek.NotificationDispatch.release(c.id, "timeout", :due)
    assert {:ok, []} = NotificationQualification.stage(c.event)
    assert Repo.aggregate(Occurrence, :count) == 0
  end

  test "a failed replacement refreshes to WARN without resetting its budget", c do
    row = select_email(c)
    assert {:ok, {_, first, bytes}} = NotificationQualification.admit(row.id)
    assert {:ok, :ok} = NotificationQualification.finish(first.id, :failed)
    assert disposition(ingest(measurement("WARN", 2))) == "current"
    assert {:ok, {updated, _, retry}} = NotificationQualification.admit_routed(row.id)
    assert updated.obligation_id == row.obligation_id
    assert Jason.decode!(retry)["health"] == "WARN"
    assert Jason.decode!(bytes) == Repo.reload!(row).projection["body"]
    assert Repo.get!(Mondek.CorrelationCredit, updated.id).spent == 2
  end

  defp change(level) do
    assert disposition(ingest(measurement(level, 2))) == "current"

    [[event]] =
      Repo.query!(
        "SELECT event_id::text FROM notification_decision_work WHERE evidence->>'revision'='2'"
      ).rows

    event
  end

  for order <- [:stage_first, :admit_first] do
    test "an inherited choice owns only one delivery when #{order}", c do
      row = select_email(c)
      latest = change("WARN")

      if unquote(order) == :stage_first do
        assert {:ok, [^row]} = NotificationStagingWorker.stage_choices(latest, [c.group], 0, 1)
      end

      assert {:ok, {updated, attempt, _}} = NotificationQualification.admit_routed(row.id)
      assert updated.projection["event"] == latest
      assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :accepted)
      assert {:ok, [same]} = NotificationStagingWorker.stage_choices(latest, [c.group], 0, 1)
      assert same.id == updated.id
      assert Repo.aggregate(Mondek.CorrelationCredit, :count) == 1
      assert Repo.aggregate(Attempt, :count) == 1
    end
  end

  @tag initial: "WARN"
  test "an escalating event fences an earlier retry through the new decision", c do
    row = select_email(c)
    assert {:ok, {_, first, _}} = NotificationQualification.admit(row.id)
    assert {:ok, :ok} = NotificationQualification.finish(first.id, :failed)
    latest = change("CRIT")
    assert {:ok, :busy} = NotificationQualification.admit(row.id)
    assert {:ok, []} = NotificationStagingWorker.stage_choices(latest, [c.group], 1, 1)
    assert {:ok, :busy} = NotificationQualification.admit(row.id)
    [[id]] = Repo.query!("SELECT id FROM notification_selections WHERE outcome IS NULL").rows
    assert {:ok, :ok} = Repo.transaction(fn -> NotificationSelection.choose!(id, nil) end)
    assert {:ok, :ended} = NotificationQualification.admit(row.id)
    assert {:ok, [page]} = NotificationQualification.stage(latest)
    assert page.destination == "webhook:a"
    assert {:ok, {_, _, _}} = NotificationQualification.admit(page.id)
    assert Repo.aggregate(Attempt, :count) == 2
  end

  test "an install without proof of a selectable grant blocks the retry and closure", c do
    row = select_email(c)
    assert {:ok, {_, first, _}} = NotificationQualification.admit(row.id)
    assert {:ok, :ok} = NotificationQualification.finish(first.id, :failed)

    manifest =
      put_in(NotificationPolicy.snapshot!(2).manifest, ["routes", Access.at(1), "priority"], 2)

    {:ok, preview} = Mondek.NotificationProjectPreview.review(%{"manifest" => manifest})

    assert {:ok, 3} =
             NotificationPolicy.install(manifest, preview.review_token, 2, "operator", live: true)

    assert {:ok, :blocked} = NotificationQualification.admit(row.id)
    latest = change("OK")
    assert {:ok, [closure]} = NotificationQualification.stage(latest)
    assert {:ok, :blocked} = NotificationQualification.admit(closure.id)
  end

  test "a hold arriving during dispatch prevents staging the expired fallback", c do
    i = Repo.one!(Mondek.Incident)

    opts = %{
      "mode" => "until_incident_ends",
      "revision" => i.acknowledgement_revision,
      "attention_revision" => i.attention_revision
    }

    assert {:ok, _} = Mondek.Monitoring.acknowledge(i.id, opts, "hold", at())
    Repo.query!("UPDATE notification_selections SET deadline=now()")
    assert {:ok, :ok} = Mondek.NotificationDispatch.release(c.id, "timeout", :due)
    assert {:ok, []} = NotificationQualification.stage(c.event)
    assert Repo.aggregate(Occurrence, :count) == 0
  end

  defp partially_covered do
    Repo.query!("""
      INSERT INTO notification_choice_claims(event_id,fact,recipient,destination,scope_id)
      SELECT event_id,fact,'peer','covered',scope_id FROM notification_choice_claims
    """)
  end

  test "an incomplete fallback set cannot authorize a replacement", c do
    partially_covered()
    assert {:ok, :ok} = Repo.transaction(fn -> NotificationSelection.choose!(c.id, "email") end)
    assert {:ok, []} = NotificationQualification.stage(c.event)
    assert Repo.aggregate(Occurrence, :count) == 0
  end

  test "endpoint retargeting after selection prevents delivery", c do
    row = select_email(c)
    Mondek.NotificationFanout.configure(c.tmp_dir, "http://127.0.0.1:12345")
    assert {:ok, :blocked} = NotificationQualification.admit(row.id)
    assert Repo.aggregate(Attempt, :count) == 0
  end

  test "a covered peer cannot suppress an eligible fallback", c do
    partially_covered()
    assert {:ok, :ok} = Repo.transaction(fn -> NotificationSelection.choose!(c.id, nil) end)
    assert {:ok, [page]} = NotificationQualification.stage(c.event)
    assert page.destination == "webhook:a"
    assert {:ok, {_, _, _}} = NotificationQualification.admit(page.id)
  end

  test "an expired choice uses the current narrower fact and original action", c do
    latest = change("WARN")
    Repo.query!("UPDATE notification_selections SET deadline=now()")
    assert {:ok, :ok} = Mondek.NotificationDispatch.release(c.id, "timeout", :due)
    assert {:ok, [page]} = NotificationQualification.stage(c.event)
    assert page.destination == "webhook:a"
    assert page.projection["event"] == latest
    assert {:ok, {_, _, bytes}} = NotificationQualification.admit(page.id)
    assert Jason.decode!(bytes)["health"] == "WARN"
    refute page.projection["batch"]
  end

  @tag initial: "WARN"
  test "an ordinary escalation ends the earlier retry once native staging finishes", c do
    row = select_email(c)
    assert {:ok, {_, first, _}} = NotificationQualification.admit(row.id)
    assert {:ok, :ok} = NotificationQualification.finish(first.id, :failed)
    latest = change("CRIT")
    assert {:ok, :busy} = NotificationQualification.admit(row.id)

    [[job]] =
      Repo.query!(
        "SELECT staging_job FROM notification_decision_work WHERE event_id=$1",
        [Ecto.UUID.dump!(latest)]
      ).rows

    assert :ok = NotificationStagingWorker.perform(Repo.get!(Oban.Job, job))
    assert {:ok, :ended} = NotificationQualification.admit(row.id)
    assert Repo.reload!(row).status == "superseded"
  end
end
