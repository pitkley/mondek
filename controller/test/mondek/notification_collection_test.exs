# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationCollectionTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    NotificationCollection,
    NotificationCollectionChecks,
    NotificationComparisonFixture,
    NotificationFanout,
    NotificationPolicy,
    NotificationQualification,
    NotificationScheduler,
    NotificationStagingWorker,
    ResultStream
  }

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} = context do
    Repo.query!("TRUNCATE notification_windows, notification_collection_changes CASCADE")
    NotificationFanout.configure(dir)

    if context[:reboot] do
      for n <- 1..12 do
        {:ok, _} =
          create_source_fixture("service", "Service #{n}", %{
            "path" => "/",
            "warn_percent" => 80,
            "crit_percent" => 90
          })
      end
    end

    prepared = Map.new(Repo.all(Assignment), &{&1.id, 1})
    connect(%{"prepared" => prepared})
    NotificationComparisonFixture.install!()
    Repo.update_all(ResultStream, set: [environment: "prod"])

    hosts =
      for s <- Repo.all(ResultStream),
          do: %{
            "host" => "web",
            "environment" => "prod",
            "target_kind" => "host",
            "target_key" => s.target["key"]
          }

    prior = NotificationPolicy.snapshot!(1)

    route = %{
      "id" => "collect",
      "recipient" => "ops",
      "priority" => 2,
      "match" => %{"kind" => "health", "urgency" => "routine"},
      "batch" => %{},
      "destinations" => ["a"]
    }

    routes =
      if context[:rule_change] do
        critical =
          route
          |> Map.put("id", "critical")
          |> Map.put("priority", 3)
          |> put_in(["match", "severity"], "CRIT")

        [critical, route] |> Enum.map(&Map.put(&1, "batch", %{"window_seconds" => 300}))
      else
        [route]
      end

    manifest =
      prior.manifest
      |> Map.merge(%{
        "defaults" => %{"crit" => "routine", "warn" => "routine"},
        "batch_hosts" => hosts,
        "routes" => routes
      })

    # Live apply is intentionally unavailable. Only this disposable fixture
    # pins a live revision, with manual workers and no receiver calls.
    Repo.query!(
      "INSERT INTO notification_policy_snapshots(revision,manifest,endpoints,actor,live) VALUES(2,$1,$2,'test',true)",
      [manifest, prior.endpoints]
    )

    Repo.query!("UPDATE notification_policy_pointer SET revision=2")
    :ok
  end

  defp stage(health \\ "CRIT", sequence \\ 1) do
    assert disposition(capture_report(measurement(health, sequence), NotificationScheduler.now())) ==
             "current"

    run_staging()
  end

  defp capture_report(report, time) do
    report
    |> Map.put("started_at", DateTime.to_iso8601(DateTime.add(time, -50, :millisecond)))
    |> Map.put("evaluated_at", DateTime.to_iso8601(time))
    |> put_in(["results", Access.at(0), "source_at"], DateTime.to_iso8601(time))
    |> ingest(time)
  end

  defp run_staging do
    for job <-
          Repo.all(from j in Oban.Job, where: j.worker == ^inspect(NotificationStagingWorker)),
        do: :ok = NotificationStagingWorker.perform(job)

    [row | _] =
      Repo.query!(
        "SELECT partition_key, occurrence_id::text, first_at, deadline FROM notification_window_members ORDER BY attention_revision DESC"
      ).rows

    row
  end

  for gate <- [:none, :ack, :maintenance] do
    test "delayed staging counts time since release of #{gate}" do
      capture = DateTime.add(NotificationScheduler.now(), -120)
      assert disposition(capture_report(measurement("CRIT"), capture)) == "current"
      incident = Repo.one!(Incident)

      expected =
        case unquote(gate) do
          :none ->
            capture

          :ack ->
            {:ok, _} = reviewed_acknowledgement_fixture(incident.id, 60, "checking", capture)
            DateTime.add(capture, 60)

          :maintenance ->
            {:ok, _} =
              reviewed_maintenance_fixture(incident.assignment_id, 60, "checking", capture)

            Repo.one!(Mondek.MaintenanceWindow).ends_at
        end

      [key, _, ^expected, deadline] = run_staging()
      assert deadline == DateTime.add(expected, 30)
      assert {:ok, 1} = NotificationCollection.collect(key)
      assert [["direct"]] = Repo.query!("SELECT state FROM notification_window_members").rows
    end
  end

  defp parity(id) do
    {:ok, direct} = NotificationQualification.collection_check(id)
    prepared = NotificationCollectionChecks.prepare([id])

    {:ok, [loaded]} =
      Repo.transaction(fn ->
        {^prepared, locks, deadline} = NotificationCollectionChecks.lock_subset!(prepared)
        NotificationCollectionChecks.evaluate!(prepared, locks, deadline)
      end)

    assert Map.drop(loaded, [:at]) == Map.drop(direct, [:at])
    direct.result
  end

  test "a blocked occurrence rolls back the acquisition and stays due" do
    [key, id, _, _] = stage()

    Repo.transaction(fn ->
      Repo.one!(from o in Occurrence, where: o.id == ^id, lock: "FOR UPDATE")
      result = Task.async(fn -> NotificationCollection.collect(key) end) |> Task.await()
      assert result in [{:error, :budget}, {:error, :notification_lock_timeout}]

      assert [["candidate", true]] =
               Repo.query!("SELECT state,due_at IS NOT NULL FROM notification_window_members").rows

      assert [] = Repo.query!("SELECT id FROM notification_windows").rows
    end)

    assert {:ok, 1} = NotificationCollection.collect(key)
    assert [["waiting"]] = Repo.query!("SELECT state FROM notification_window_members").rows
  end

  test "paused delivery holds both paths" do
    [_, id, _, _] = stage()
    set_notification_adapter(:off)
    assert :held = parity(id)
  end

  for edit <- [:grant, :endpoint, :batch] do
    test "both loaders honor pinned ownership after changing #{edit}" do
      [_, id, _, _] = stage()
      %{manifest: m, endpoints: e} = NotificationPolicy.snapshot!(2)

      {manifest, endpoints} =
        case unquote(edit) do
          :grant ->
            {Map.update!(m, "mappings", &Enum.reject(&1, fn r -> r["id"] == "primary" end)), e}

          :endpoint ->
            {m, Map.put(e, "a", e["b"])}

          :batch ->
            {update_in(m, ["routes", Access.all()], &Map.delete(&1, "batch")), e}
        end

      Repo.query!(
        "INSERT INTO notification_policy_snapshots(revision,manifest,endpoints,actor,live) VALUES(3,$1,$2,'test',true)",
        [manifest, endpoints]
      )

      Repo.query!("UPDATE notification_policy_pointer SET revision=3")

      if unquote(edit) == :batch do
        assert {:ok, _} = parity(id)
      else
        assert :blocked = parity(id)
      end
    end
  end

  test "denial takes precedence over an acknowledgement" do
    [_, id, _, _] = stage()

    {:ok, _} =
      reviewed_acknowledgement_fixture(
        Repo.one!(Incident).id,
        3600,
        "checking",
        NotificationScheduler.now()
      )

    {:ok, _} = Mondek.NotificationRestrictions.deny(Ecto.UUID.generate(), "ops", "*", "operator")
    assert :blocked = parity(id)
  end

  test "a retired output ends both paths" do
    [_, id, _, _] = stage()
    stream = Repo.one!(Incident).stream_id

    Repo.update_all(from(s in ResultStream, where: s.id == ^stream),
      set: [retired_at: NotificationScheduler.now()]
    )

    assert :ended = parity(id)
  end

  @tag :reboot
  test "a case acknowledgement holds a collected member" do
    reboot()

    episodes =
      Repo.all(Incident) |> Enum.take(2) |> Enum.map(&%{"type" => "individual", "id" => &1.id})

    proposal = %{
      "action" => "create",
      "request_id" => Ecto.UUID.generate(),
      "title" => "Related",
      "reason" => "Reboot",
      "episodes" => episodes
    }

    now = NotificationScheduler.now()
    {:ok, review} = Mondek.Correlations.preview(proposal, now)
    {:ok, r} = Mondek.Correlations.apply(review["review_token"], now)

    {:ok, preview} =
      Mondek.CaseControls.preview(
        r["case_id"],
        %{
          "action" => "acknowledge",
          "note" => "Investigating",
          "request_id" => Ecto.UUID.generate()
        },
        now
      )

    {:ok, _} = Mondek.CaseControls.apply(preview["review_token"], now)
    incident_id = hd(episodes)["id"]

    id =
      Repo.one!(
        from o in Occurrence,
          where: o.incident_id == ^incident_id and not is_nil(o.collection_revision),
          select: o.id
      )

    assert :held = parity(id)
  end

  test "an attempted legacy delivery ends the named failure" do
    [_, id, _, _] = stage()

    # Simulate the outstanding pre-cutover message on the same endpoint.
    named = Repo.get!(Occurrence, id)
    legacy_id = Ecto.UUID.generate()

    legacy =
      Repo.insert!(%Occurrence{
        id: legacy_id,
        incident_id: named.incident_id,
        destination: named.destination,
        kind: named.kind,
        attention_revision: named.attention_revision,
        payload: Map.put(named.payload, "occurrence_id", legacy_id),
        inserted_at: named.inserted_at
      })

    Repo.insert!(%Attempt{
      occurrence_id: legacy.id,
      status: "started",
      started_at: named.inserted_at
    })

    assert :ended = parity(id)
  end

  defp reboot do
    ids = Repo.all(from a in Assignment, where: like(a.label, "Service %"), select: a.id)
    assert length(ids) == 12

    for id <- ids do
      assert disposition(
               capture_report(
                 measurement("CRIT", 1, %{"assignment_id" => id}),
                 NotificationScheduler.now()
               )
             ) == "current"
    end

    for job <-
          Repo.all(from j in Oban.Job, where: j.worker == ^inspect(NotificationStagingWorker)),
        do: :ok = NotificationStagingWorker.perform(job)

    [[key, 12, deadline]] =
      Repo.query!(
        "SELECT partition_key,count(*),min(deadline) FROM notification_window_members GROUP BY partition_key"
      ).rows

    {key, deadline, Enum.sort(ids)}
  end

  for position <- [0, -1], joined <- [true, false] do
    @tag :reboot
    test "busy owner #{position} cannot stall peers (joined=#{joined})" do
      {key, deadline, ids} = reboot()
      if unquote(joined), do: assert({:ok, 12} = NotificationCollection.collect(key))
      busy = Enum.at(ids, unquote(position))

      Repo.transaction(fn ->
        Repo.one!(from a in Assignment, where: a.id == ^busy, lock: "FOR UPDATE")

        unless unquote(joined) do
          assert {:ok, 11} =
                   Task.async(fn -> NotificationCollection.collect(key) end) |> Task.await()
        end

        assert {:ok, 11} =
                 Task.async(fn ->
                   NotificationCollection.collect(key, fn -> DateTime.add(deadline, 60) end)
                 end)
                 |> Task.await()

        assert [["sealed"]] = Repo.query!("SELECT state FROM notification_windows").rows

        assert [[11]] =
                 Repo.query!(
                   "SELECT count(*) FROM notification_window_members m JOIN incidents i ON i.id=m.incident_id WHERE i.assignment_id<>$1 AND m.state='waiting'",
                   [busy]
                 ).rows
      end)

      assert {:ok, 1} = NotificationCollection.collect(key, fn -> DateTime.add(deadline, 61) end)

      unless unquote(joined),
        do:
          assert(
            [[1]] =
              Repo.query!("SELECT count(*) FROM notification_window_members WHERE state='direct'").rows
          )
    end
  end

  @tag :reboot
  test "twelve staged services remain one sealed group across a late wake" do
    {key, deadline, _} = reboot()
    assert {:ok, 12} = NotificationCollection.collect(key)
    assert {:ok, 12} = NotificationCollection.collect(key, fn -> DateTime.add(deadline, 90) end)

    assert [["sealed", 12]] =
             Repo.query!(
               "SELECT w.state,count(*) FROM notification_windows w JOIN notification_window_members m ON m.window_id=w.id WHERE m.state='waiting' GROUP BY w.id"
             ).rows

    # Reconciliation after a missed signal must not fan out the other eleven.
    [held | _] = Repo.all(from i in Incident, order_by: i.id)

    {:ok, _} =
      reviewed_acknowledgement_fixture(
        held.id,
        3600,
        "investigating",
        NotificationScheduler.now()
      )

    members =
      Repo.all(from o in Occurrence, where: not is_nil(o.collection_revision), select: o.id)

    prepared = NotificationCollectionChecks.prepare(members)

    {:ok, loaded} =
      Repo.transaction(fn ->
        {^prepared, locks, deadline} = NotificationCollectionChecks.lock_subset!(prepared)
        NotificationCollectionChecks.evaluate!(prepared, locks, deadline)
      end)

    assert length(loaded) == 12
    assert Enum.count(loaded, &(&1.result == :held)) == 1

    for checked <- loaded do
      {:ok, direct} = NotificationQualification.collection_check(checked.row.id)
      assert Map.drop(checked, [:at]) == Map.drop(direct, [:at])
    end

    assert {:ok, 12} = NotificationCollection.collect(key, fn -> DateTime.add(deadline, 200) end)

    assert [[11, 1]] =
             Repo.query!(
               "SELECT count(*) FILTER(WHERE state='waiting'),count(*) FILTER(WHERE state='held') FROM notification_window_members"
             ).rows

    refute Repo.exists?(Attempt)
  end

  test "competing collectors leave one membership, one parked job and no debit" do
    [key, _, _, _] = stage()
    job = %Oban.Job{args: %{"partition" => key}}
    results = for _ <- 1..4, do: Task.async(fn -> NotificationCollection.perform(job) end)
    assert [:ok, :ok, :ok, :ok] = Task.await_many(results)

    assert [[1, 1, 1]] =
             Repo.query!(
               "SELECT count(*),count(DISTINCT window_id),count(DISTINCT job_id) FROM notification_window_members WHERE state='waiting'"
             ).rows

    assert [[1]] =
             Repo.query!("SELECT count(*) FROM notification_windows WHERE state='open'").rows

    refute Repo.exists?(Attempt)
  end

  test "a genuine end cancels the unsent failure and owes no recovery" do
    [key, id, _, deadline] = stage()
    assert {:ok, 1} = NotificationCollection.collect(key)

    assert disposition(capture_report(measurement("OK", 2), NotificationScheduler.now())) ==
             "current"

    for job <-
          Repo.all(from j in Oban.Job, where: j.worker == ^inspect(NotificationStagingWorker)),
        do: :ok = NotificationStagingWorker.perform(job)

    assert :ended = parity(id)
    assert {:ok, 1} = NotificationCollection.collect(key, fn -> DateTime.add(deadline, 1) end)
    assert [["ended"]] = Repo.query!("SELECT state FROM notification_window_members").rows

    assert [] =
             Repo.query!("SELECT id FROM occurrences WHERE projection->>'purpose'='closure'").rows

    refute Repo.exists?(Attempt)
  end

  test "one remaining credit is reserved for ordinary delivery" do
    [key, id, _, _] = stage()

    Repo.query!("UPDATE correlation_credits SET \"limit\"=1 WHERE occurrence_id=$1", [
      Ecto.UUID.dump!(id)
    ])

    assert {:ok, 1} = NotificationCollection.collect(key)
    assert [["direct"]] = Repo.query!("SELECT state FROM notification_window_members").rows
    refute Repo.exists?(Attempt)
  end

  test "collection parks one real job and seals without spending or waking direct" do
    [key, id, first, deadline] = stage()
    assert DateTime.diff(deadline, first) == 30
    assert {:ok, _} = parity(id)
    assert {:ok, :busy} = NotificationQualification.admit_routed(id)
    assert {:ok, 1} = NotificationCollection.collect(key)

    assert [["waiting", "scheduled"]] =
             Repo.query!(
               "SELECT m.state,j.state FROM notification_window_members m JOIN oban_jobs j ON j.id=m.job_id"
             ).rows

    current = Repo.get!(Occurrence, id)
    [item] = Monitoring.inspect_occurrences([current], NotificationScheduler.now())
    assert item["gates"] == ["routine_batch_open"]
    refute Map.has_key?(item, "collection_revision")
    assert {:ok, _} = NotificationCollection.collect(key, fn -> deadline end)
    assert [["sealed"]] = Repo.query!("SELECT state FROM notification_windows").rows
    assert {:ok, _} = NotificationCollection.collect(key, fn -> DateTime.add(deadline, 200) end)
    assert [["waiting"]] = Repo.query!("SELECT state FROM notification_window_members").rows
    refute Repo.exists?(Attempt)
  end

  test "denial is rediscovered without a notification and cannot spend credit" do
    [key, id, _, _] = stage()
    assert {:ok, 1} = NotificationCollection.collect(key)

    assert {:ok, "pending"} =
             Mondek.NotificationRestrictions.deny(Ecto.UUID.generate(), "ops", "*", "operator")

    assert :blocked = parity(id)
    NotificationCollection.tick()
    NotificationCollection.tick()

    [change] =
      Repo.all(
        from j in Oban.Job,
          where:
            j.worker == ^inspect(NotificationCollection) and
              fragment("jsonb_exists(?, 'expand')", j.args)
      )

    :ok = NotificationCollection.perform(change)
    NotificationCollection.tick()
    NotificationCollection.tick()

    [job] =
      Repo.all(
        from j in Oban.Job,
          where:
            j.worker == ^inspect(NotificationCollection) and
              fragment("jsonb_exists(?, 'partition')", j.args)
      )

    assert :ok = NotificationCollection.perform(job)
    assert [["blocked"]] = Repo.query!("SELECT state FROM notification_window_members").rows
    refute Repo.exists?(Attempt)
  end

  test "maintenance transfers the parked job and clears membership" do
    [key, id, _, _] = stage()
    assert {:ok, 1} = NotificationCollection.collect(key)
    {:ok, _} = reviewed_maintenance_fixture(Repo.one!(Incident).assignment_id, 3600, "upgrade")
    NotificationCollection.tick()
    :ok = NotificationCollection.perform(%Oban.Job{args: %{"expand" => true}})
    assert :held = parity(id)
    assert {:ok, 1} = NotificationCollection.collect(key)

    assert [["held", ["maintenance"]]] =
             Repo.query!(
               "SELECT m.state,o.hold_reasons FROM notification_window_members m JOIN occurrences o ON m.occurrence_id=o.id"
             ).rows
  end

  test "an update inherits its predecessor's window even after it empties" do
    [key, id, first, deadline] = stage("WARN")
    assert {:ok, 1} = NotificationCollection.collect(key)
    [_, replacement, ^first, ^deadline] = stage("CRIT", 2)
    refute replacement == id
    assert :ended = parity(id)
    assert {:ok, _} = parity(replacement)
    assert {:ok, _} = NotificationCollection.collect(key, fn -> DateTime.add(deadline, -1) end)
    assert {:ok, _} = NotificationCollection.collect(key, fn -> DateTime.add(deadline, 31) end)

    assert [["ended"], ["waiting"]] =
             Repo.query!(
               "SELECT state FROM notification_window_members ORDER BY attention_revision"
             ).rows

    assert [[^deadline]] =
             Repo.query!("SELECT closes_at FROM notification_windows WHERE state='sealed'").rows
  end

  @tag :rule_change
  test "changing rules ten seconds before close cannot start a second allowance" do
    [old, _, _, _] = stage("WARN")
    assert {:ok, 1} = NotificationCollection.collect(old)
    # Advance only the durable interval. No sleeps or rewrites of incident evidence.
    deadline = DateTime.add(NotificationScheduler.now(), 10)
    first = DateTime.add(deadline, -300)

    Repo.query!("UPDATE notification_window_members SET first_at=$1,deadline=$2,due_at=$1", [
      first,
      deadline
    ])

    Repo.query!("UPDATE notification_windows SET closes_at=$1", [deadline])
    [new, _, ^first, ^deadline] = stage("CRIT", 2)
    refute new == old
    assert {:ok, 1} = NotificationCollection.collect(old)
    assert [["empty"]] = Repo.query!("SELECT state FROM notification_windows").rows
    assert {:ok, 1} = NotificationCollection.collect(new, fn -> deadline end)

    assert [["ended"], ["direct"]] =
             Repo.query!(
               "SELECT state FROM notification_window_members ORDER BY attention_revision"
             ).rows
  end

  test "expired work leaves collection without an attempt" do
    [key, id, _, _] = stage()

    Repo.update_all(from(o in Occurrence, where: o.id == ^id),
      set: [transport_expires_at: DateTime.add(NotificationScheduler.now(), -1)]
    )

    assert :expired = parity(id)
    assert {:ok, 1} = NotificationCollection.collect(key)
    assert [["ended"]] = Repo.query!("SELECT state FROM notification_window_members").rows
    refute Repo.exists?(Attempt)
  end

  test "an overdue never joined candidate goes directly at equality" do
    [key, _, _, deadline] = stage()
    assert {:ok, 1} = NotificationCollection.collect(key, fn -> deadline end)

    assert [["direct", "available"]] =
             Repo.query!(
               "SELECT m.state,j.state FROM notification_window_members m JOIN oban_jobs j ON j.id=m.job_id"
             ).rows

    assert [] = Repo.query!("SELECT state FROM notification_windows").rows
  end

  test "acknowledgement dirties waiting work and hands its job to timed holds" do
    [key, id, _, _] = stage()
    assert {:ok, 1} = NotificationCollection.collect(key)
    now = NotificationScheduler.now()
    {:ok, _} = reviewed_acknowledgement_fixture(Repo.one!(Incident).id, 3600, "hold", now)
    assert :held = parity(id)
    assert {:ok, 1} = NotificationCollection.collect(key)

    assert [["held", true]] =
             Repo.query!(
               "SELECT m.state,o.held_job_id=m.job_id FROM notification_window_members m JOIN occurrences o ON o.id=m.occurrence_id"
             ).rows

    assert [["empty"]] = Repo.query!("SELECT state FROM notification_windows").rows
    assert {:ok, {2, _}} = NotificationScheduler.wake(DateTime.add(now, 3601))
    refute Repo.exists?(Attempt)
  end
end
