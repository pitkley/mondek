# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationPolicyTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    NotificationActivation,
    NotificationFanout,
    NotificationObligation,
    NotificationPolicy,
    NotificationPolicyFixture,
    NotificationProjectPreview,
    NotificationQualification,
    NotificationRestrictions,
    NotificationWorker,
    ResultStream
  }

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    NotificationFanout.configure(dir)
    NotificationPolicyFixture.reset!()
    on_exit(&NotificationPolicyFixture.reset!/0)
    :ok
  end

  defp manifest(recipient \\ "ops") do
    runner = control()["installation_id"]

    %{
      "version" => 1,
      "operator" => %{"recipient" => recipient, "destination" => "a"},
      "recipients" => [%{"id" => recipient, "destinations" => ["a"], "fallback" => "a"}],
      "mappings" => [
        %{
          "id" => "health",
          "recipient" => recipient,
          "match" => %{
            "kind" => "health",
            "runner_id" => runner,
            "source_id" => "controller-fixture-source"
          }
        },
        %{
          "id" => "loss",
          "recipient" => recipient,
          "match" => %{"kind" => "runner", "runner_id" => runner}
        }
      ],
      "routes" => []
    }
  end

  defp review(project) do
    assert {:ok, %{valid: true} = preview} =
             NotificationProjectPreview.review(%{"manifest" => project})

    preview
  end

  test "transaction misses stay private and warm hits need no manifest query" do
    project = manifest()

    assert {:error, :undo} =
             Repo.transaction(fn ->
               insert_snapshot(1, project)
               assert {_, %{operator: %{"recipient" => "ops"}}} = NotificationPolicy.compiled!(1)
               Repo.rollback(:undo)
             end)

    replacement = manifest("second")
    insert_snapshot(1, replacement)
    expected = {%{revision: 1, endpoints: %{}}, Mondek.NotificationProject.compile!(replacement)}
    assert NotificationPolicy.compiled!(1) == expected
    # A missing relation would make any fallback SELECT fail.
    assert {:error, :undo} =
             Repo.transaction(fn ->
               Repo.query!("ALTER TABLE notification_policy_snapshots RENAME TO hidden_snapshots")
               assert NotificationPolicy.compiled!(1) == expected
               Repo.rollback(:undo)
             end)
  end

  test "the same revision can identify different policies in separate Repo processes" do
    insert_snapshot(1, manifest())
    assert {_, %{operator: %{"recipient" => "ops"}}} = first = NotificationPolicy.compiled!(1)

    # Shadow the history on a private connection without requiring CREATEDB in CI.
    pool = start_supervised!({Repo, name: nil, pool: DBConnection.ConnectionPool, pool_size: 1})
    original = Repo.put_dynamic_repo(pool)

    try do
      Repo.checkout(fn ->
        Repo.query!(
          "CREATE TEMP TABLE notification_policy_snapshots (LIKE public.notification_policy_snapshots INCLUDING DEFAULTS)"
        )

        insert_snapshot(1, manifest("other"))
        assert {_, %{operator: %{"recipient" => "other"}}} = NotificationPolicy.compiled!(1)
      end)
    after
      Repo.put_dynamic_repo(original)
    end

    assert NotificationPolicy.compiled!(1) == first
  end

  test "a delayed fill from a prior cache owner cannot populate the new history" do
    cache = Mondek.NotificationPolicyCache
    insert_snapshot(1, manifest())
    old_table = :ets.whereis(cache)
    value = NotificationPolicy.compiled!(1)
    key = {Process.whereis(Repo), 1}
    assert :ets.member(old_table, key)

    NotificationPolicyFixture.reset!()
    insert_snapshot(1, nil)
    refute :ets.whereis(cache) == old_table
    assert :ok = GenServer.call(cache, {old_table, key, value})
    refute :ets.member(cache, key)
    assert {nil, nil} = NotificationPolicy.compiled!(1)
  end

  test "concurrent fills, removal, reactivation, eviction and fixture reuse" do
    cache = Mondek.NotificationPolicyCache
    insert_snapshot(1, manifest())
    pinned = {%{revision: 1, endpoints: %{}}, Mondek.NotificationProject.compile!(manifest())}
    tasks = for _ <- 1..8, do: Task.async(fn -> NotificationPolicy.compiled!(1) end)
    assert Task.await_many(tasks) == List.duplicate(pinned, 8)
    insert_snapshot(2, nil)
    assert {nil, nil} = NotificationPolicy.compiled!(2)

    for rev <- 3..7 do
      insert_snapshot(rev, manifest("new"))
      assert {_, %{operator: %{"recipient" => "new"}}} = NotificationPolicy.compiled!(rev)
    end

    assert :ets.info(cache, :size) == 4
    refute :ets.member(cache, {Process.whereis(Repo), 1})
    assert NotificationPolicy.compiled!(1) == pinned
    :ok = Supervisor.terminate_child(Mondek.Supervisor, cache)

    try do
      assert NotificationPolicy.compiled!(1) == pinned
    after
      {:ok, _} = Supervisor.restart_child(Mondek.Supervisor, cache)
    end

    assert NotificationPolicy.compiled!(1) == pinned
    NotificationPolicyFixture.reset!()
    insert_snapshot(1, nil)
    assert {nil, nil} = NotificationPolicy.compiled!(1)
  end

  defp insert_snapshot(revision, manifest) do
    Repo.query!(
      "INSERT INTO notification_policy_snapshots(revision, manifest, actor) VALUES ($1,$2,'test')",
      [revision, manifest]
    )
  end

  # Reproduce the comparison-only review boundary used before live opt-in.
  defp legacy_batch_token(manifest) do
    {:ok, inventory} = Mondek.NotificationReviewInventory.read(1)
    file = Application.fetch_env!(:mondek, :notification_destinations)

    identity = %{
      revision: file.revision,
      active: file.active_ids,
      endpoints: NotificationActivation.endpoint_identities(file)
    }

    scopes = Enum.map(inventory.scopes, &{&1.id, &1.selector})

    state =
      {inventory.revision, manifest, scopes, inventory.generation, identity,
       %{revision: nil, active: [], endpoints: %{}}, false,
       Mondek.NotificationDelivery.enabled?()}

    renderers =
      for id <- Enum.sort(Map.keys(file.destinations)),
          do: {id, Mondek.NotificationBatchPolicy.renderer(file, id)}

    legacy = {state, renderers, Enum.map(inventory.scopes, &Map.get(&1, :interval_seconds))}
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(legacy, [:deterministic]))
    Phoenix.Token.sign(MondekWeb.Endpoint, "notification-project-preview-v1", digest)
  end

  test "batch review binds host mapping for comparison and live apply" do
    connect()

    route = %{
      "id" => "services",
      "recipient" => "ops",
      "priority" => 1,
      "match" => %{"kind" => "health", "urgency" => "routine"},
      "destinations" => ["a"],
      "batch" => %{}
    }

    target = %{
      "environment" => "prod",
      "target_kind" => "host",
      "target_key" => "server",
      "host" => "web"
    }

    proposal =
      manifest()
      |> Map.merge(%{
        "defaults" => %{"crit" => "routine"},
        "routes" => [route],
        "batch_hosts" => [target]
      })

    preview = review(proposal)
    assert preview.batching.live_apply

    assert {:error, {:conflict, _}} =
             NotificationPolicy.install(proposal, legacy_batch_token(proposal), 0, "ops",
               live: true
             )

    refute NotificationPolicy.ever_live?()

    assert Enum.any?(preview.rows, fn row ->
             Enum.any?(row.actions, &(&1.batch["window_seconds"] == 30))
           end)

    changed = Map.put(proposal, "batch_hosts", [%{target | "host" => "other"}])

    assert {:error, {:conflict, _}} =
             NotificationProjectPreview.review(%{
               "manifest" => changed,
               "review_token" => preview.review_token
             })

    assert {:error, {:conflict, _}} =
             NotificationPolicy.install(changed, preview.review_token, 0, "ops", live: true)

    assert {:ok, 1} = install(proposal)
    assert NotificationPolicy.snapshot!(1).manifest == proposal
    refute NotificationPolicy.live?()
    fresh = review(proposal)

    assert {:ok, 2} =
             NotificationPolicy.install(proposal, fresh.review_token, 1, "ops", live: true)

    assert NotificationPolicy.live?()
    assert NotificationPolicy.snapshot!(2).manifest == proposal

    for invalid <- [nil, 0, 301, 1.5, true, "30"] do
      assert_raise ArgumentError, fn ->
        Mondek.NotificationProject.compile!(
          Map.put(proposal, "routes", [put_in(route, ["batch", "window_seconds"], invalid)])
        )
      end
    end

    for invalid <- [
          Map.put(route, "protected", true),
          put_in(route, ["match", "urgency"], "immediate"),
          %{route | "batch" => nil},
          %{route | "batch" => %{"unknown" => 1}},
          %{route | "match" => %{"kind" => "runner"}}
        ] do
      assert_raise ArgumentError, fn ->
        Mondek.NotificationProject.compile!(Map.put(proposal, "routes", [invalid]))
      end
    end

    assert_raise ArgumentError, fn ->
      Mondek.NotificationProject.compile!(Map.put(proposal, "batch_hosts", [target, target]))
    end
  end

  defp install(project) do
    preview = review(project)
    NotificationPolicy.install(project, preview.review_token, preview.revision, "operator")
  end

  test "preview rejects the reserved native recipient before installation" do
    assert {:error, {:invalid, message}} =
             NotificationProjectPreview.review(%{"manifest" => manifest("default")})

    assert message =~ "reserved"
  end

  test "concurrent installs pin one immutable revision without changing activation or sending" do
    generation = Application.fetch_env!(:mondek, :notification_generation)
    policy = manifest()
    preview = review(policy)

    results =
      Enum.map(1..2, fn _ ->
        Task.async(fn ->
          NotificationPolicy.install(policy, preview.review_token, 0, "operator")
        end)
      end)
      |> Task.await_many()

    assert Enum.count(results, &(&1 == {:ok, 1})) == 1
    assert Enum.count(results, &match?({:error, _}, &1)) == 1
    assert install(policy) == {:ok, 1}
    assert install(Map.put(policy, "defaults", %{"warn" => "routine"})) == {:ok, 2}

    assert %{manifest: ^policy, endpoints: %{"a" => %{"webhook" => hash}}} =
             NotificationPolicy.snapshot!(1)

    assert byte_size(hash) == 64

    assert_raise Postgrex.Error, fn ->
      Repo.query!("UPDATE notification_policy_snapshots SET actor='other' WHERE revision=1")
    end

    assert NotificationPolicy.active_revision!() == 2
    assert Application.fetch_env!(:mondek, :notification_generation) == generation
    assert Repo.aggregate(Occurrence, :count) == 0
    assert Repo.aggregate(Attempt, :count) == 0
  end

  test "token recheck rejects changed inventory even after expensive review has finished" do
    project = manifest()
    preview = review(project)
    Repo.update_all(ResultStream, set: [environment: "new"])

    assert {:error, :stale_review} =
             NotificationActivation.exclusive(fn ->
               NotificationProjectPreview.verify!(project, preview.review_token, nil)
             end)

    assert NotificationPolicy.active_revision!() == 0
  end

  test "adoption, removal and reactivation preserve native identities through an ambiguous send and one recovery" do
    connect()
    report = measurement("CRIT")
    ingest(report)
    native = Repo.all(NotificationObligation)
    assert length(native) == 2
    assert Enum.all?(native, &(&1.recipient == "default"))
    failure = Repo.get_by!(Occurrence, destination: "webhook:a")
    assert {:ok, {_, %Attempt{}}} = NotificationWorker.begin_attempt(failure.id, at())
    assert {:ok, 1} = install(manifest())
    assert {:error, :outstanding_endpoint} = install(manifest("other"))
    {:ok, removal} = NotificationPolicy.review_removal()
    assert removal.destinations == ["a", "b"]
    assert length(removal.scopes) == 4
    assert {:ok, 2} = NotificationPolicy.remove(removal.review_token, 1, "operator")
    assert NotificationPolicy.snapshot!(2) == nil
    assert {:error, :outstanding_endpoint} = install(manifest("other"))
    assert {:ok, 3} = install(manifest())
    ingest(report)
    assert Enum.sort(Repo.all(NotificationObligation)) == Enum.sort(native)
    ingest(measurement("OK", 2))

    assert [%Occurrence{destination: "webhook:a"}] =
             Repo.all(from o in Occurrence, where: o.kind == "resolved")

    assert Repo.aggregate(Attempt, :count) == 1
  end

  test "legacy bytes need full disclosure after adoption and honor scoped denials after rollback" do
    connect()
    ingest(measurement("CRIT"))
    a = Repo.get_by!(Occurrence, destination: "webhook:a")
    b = Repo.get_by!(Occurrence, destination: "webhook:b")
    assert {:ok, 1} = install(manifest())

    # Persist a live pointer without enabling the process-local apply switch.
    Repo.query!("""
    INSERT INTO notification_policy_snapshots(revision, actor, manifest, endpoints, live)
    SELECT 2,'operator',manifest,endpoints,true FROM notification_policy_snapshots WHERE revision=1
    """)

    Repo.query!("UPDATE notification_policy_pointer SET revision=2")

    for notice <- [a, b] do
      assert {:ok, {:gated, 30}} = NotificationWorker.begin_attempt(notice.id, at())
      assert Repo.get!(Mondek.CorrelationCredit, notice.id).spent == 0
    end

    Repo.query!(
      "INSERT INTO notification_policy_snapshots(revision, actor) VALUES (3,'operator')"
    )

    Repo.query!("UPDATE notification_policy_pointer SET revision=3")
    scope = "runner:" <> control()["installation_id"]

    assert {:ok, "pending"} =
             NotificationRestrictions.deny(Ecto.UUID.generate(), "ops", scope, "operator")

    assert {:ok, {:gated, 30}} = NotificationWorker.begin_attempt(a.id, at())
    assert Repo.get!(Mondek.CorrelationCredit, a.id).spent == 0
    assert {:ok, {_, %Attempt{}}} = NotificationWorker.begin_attempt(b.id, at())
  end

  # Keep the named endpoint independent of both legacy receivers.
  defp named(recipient) do
    manifest(recipient)
    |> put_in(["recipients", Access.at(0), "destinations"], ["c"])
    |> put_in(["recipients", Access.at(0), "fallback"], "c")
    |> put_in(["operator", "destination"], "c")
  end

  defp accept(row) do
    assert {:ok, {_, attempt, _}} = NotificationQualification.admit(row.id)
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :accepted)
  end

  test "a delivered failure keeps its endpoint between native closure and terminal staging" do
    connect()
    assert {:ok, 1} = install(named("ops"))
    ingest(measurement("CRIT"))
    [[event]] = Repo.query!("SELECT event_id::text FROM notification_decision_work").rows
    assert {:ok, [opening]} = NotificationQualification.stage(event)
    accept(opening)
    ingest(measurement("OK", 2))

    assert {:error, :outstanding_endpoint} = install(named("other"))
    assert {:ok, [closure]} = NotificationQualification.stage(event)
    assert {:error, :outstanding_endpoint} = install(named("other"))
    accept(closure)
    assert {:ok, 2} = install(named("other"))
  end

  test "one restored interruption does not release another's terminal debt on the same endpoint" do
    previous = Application.get_env(:mondek, :monitoring_loss_grace_seconds)
    Application.put_env(:mondek, :monitoring_loss_grace_seconds, 5)
    on_exit(fn -> Application.put_env(:mondek, :monitoring_loss_grace_seconds, previous) end)
    connect()
    assert {:ok, 1} = install(named("ops"))
    [first | others] = Repo.all(from a in Assignment, order_by: a.id)
    for check <- [first | others], do: sample(check, "UNKNOWN", 1)
    assert {:ok, _} = Mondek.MonitoringLoss.reconcile(DateTime.add(at(), 6))

    [[event]] =
      Repo.query!("SELECT event_id::text FROM notification_decision_work WHERE kind='monitoring'").rows

    assert {:ok, [_, _, _] = rows} = NotificationQualification.stage(event)
    Enum.each(rows, &accept/1)

    sample(first, "OK", 8)
    assert {:ok, partial} = NotificationQualification.stage(event)
    [restored] = Enum.filter(partial, &(&1.kind == "resolved"))
    accept(restored)
    for check <- others, do: sample(check, "OK", 9)
    assert Repo.one!(Mondek.MonitoringIncident).status == "closed"

    assert {:error, :outstanding_endpoint} = install(named("other"))
    assert {:ok, terminal} = NotificationQualification.stage(event)
    [a, b] = Enum.reject(terminal, &(&1.id == restored.id))
    accept(a)
    Monitoring.change(b, %{transport_expires_at: DateTime.add(Monitoring.now(), -1)})
    assert {:ok, :expired} = NotificationQualification.admit(b.id)
    assert {:ok, 2} = install(named("other"))
  end

  defp sample(check, health, second) do
    now = DateTime.add(at(), second)
    time = Monitoring.iso(now)
    [stream] = Repo.all(from s in ResultStream, where: s.assignment_id == ^check.id)

    report =
      measurement(health, second, %{
        "evaluated_at" => time,
        "started_at" => time,
        "assignment_id" => check.id
      })
      |> put_in(["results", Access.at(0), "source_at"], time)
      |> put_in(["results", Access.at(0), "key"], stream.result_key)

    assert disposition(ingest(report, now)) == "current"
  end

  test "renaming a receiver and normalizing its URL cannot bypass ownership of an open delivery" do
    connect()
    ingest(measurement("CRIT"))
    assert {:ok, 1} = install(manifest())
    file = Application.fetch_env!(:mondek, :notification_destinations)
    renamed = %{file.destinations["a"] | url: "https://EXAMPLE.invalid:443/a"}
    file = %{file | active: "c", active_ids: ["c"], destinations: %{"c" => renamed}}
    Application.put_env(:mondek, :notification_destinations, file)

    assert {:error, :outstanding_endpoint} = install(named("new"))
  end

  test "stale cancellation cannot restore access under a changed comparison policy" do
    request = Ecto.UUID.generate()
    assert {:ok, "pending"} = NotificationRestrictions.deny(request, "ops", "*", "operator")
    {:ok, restore} = NotificationRestrictions.review_restore(request)
    assert {:ok, 1} = install(manifest())

    assert {:error, :stale_review} =
             NotificationRestrictions.cancel(request, restore.review_token, "operator")

    assert NotificationRestrictions.denied?("ops", "coverage:example")
  end

  test "a denied installation endpoint cannot bypass the restriction through first adoption" do
    assert {:ok, "pending"} =
             NotificationRestrictions.deny(Ecto.UUID.generate(), "default", "*", "operator")

    assert {:error, :restricted_endpoint} = install(manifest())
    assert NotificationPolicy.active_revision!() == 0
  end

  test "orphaned conversion is repaired once and a stale inventory cannot restore a denied scope" do
    request = Ecto.UUID.generate()
    assert {:ok, "pending"} = NotificationRestrictions.deny(request, "ops", "*", "operator")
    {:ok, restore} = NotificationRestrictions.review_restore(request)
    assert length(restore.affected_scopes) == 4
    Repo.delete_all(from j in Oban.Job, where: j.worker == "Mondek.NotificationRestrictions")
    assert {:ok, 1} = Repo.transaction(&NotificationRestrictions.repair!/0)
    assert {:ok, 0} = Repo.transaction(&NotificationRestrictions.repair!/0)
    Repo.update_all(ResultStream, set: [environment: "changed"])

    assert {:error, :stale_review} =
             NotificationRestrictions.cancel(request, restore.review_token, "operator")

    assert NotificationRestrictions.fetch(request).status == "pending"
  end

  test "denials survive stream replacement and missing stream history fails closed" do
    {:ok, inventory} = Mondek.NotificationReviewInventory.read(1)
    output = Enum.find(inventory.scopes, &(&1.selector["kind"] == "health"))

    next =
      NotificationRestrictions.scope_key(
        "output:" <> Ecto.UUID.generate(),
        Map.put(output.selector, "environment", "changed")
      )

    assert {:ok, "pending"} =
             NotificationRestrictions.deny(Ecto.UUID.generate(), "ops", output.id, "operator")

    assert NotificationRestrictions.denied?("ops", next)
    assert NotificationRestrictions.denied?("ops", output.id)
    refute NotificationRestrictions.denied?("ops", "coverage:other")

    assert {:ok, "pending"} =
             NotificationRestrictions.deny(
               Ecto.UUID.generate(),
               "ops",
               "output:" <> Ecto.UUID.generate(),
               "operator"
             )

    assert NotificationRestrictions.denied?("ops", "coverage:other")
  end

  test "pending denial outlives activation timeout, permits unrelated scope, and resumes from a durable job" do
    assert {:ok, 1} = install(manifest())
    task = hold(fn -> NotificationActivation.lock!() end)
    request = Ecto.UUID.generate()
    scope = "runner:" <> control()["installation_id"]
    assert {:ok, "pending"} = NotificationRestrictions.deny(request, "ops", scope, "operator")
    assert {:ok, "pending"} = NotificationRestrictions.deny(request, "ops", scope, "operator")

    assert {:error, :request_conflict} =
             NotificationRestrictions.deny(request, "ops", "*", "operator")

    assert NotificationRestrictions.denied?("ops", scope)
    refute NotificationRestrictions.denied?("ops", "coverage:other")
    job = Repo.get_by!(Oban.Job, worker: "Mondek.NotificationRestrictions")
    assert {:snooze, _} = NotificationRestrictions.perform(job)
    assert NotificationRestrictions.fetch(request).status == "pending"
    release(task)
    {:ok, stale} = NotificationRestrictions.review_restore(request)
    assert :ok = NotificationRestrictions.perform(Repo.get!(Oban.Job, job.id))
    assert NotificationRestrictions.fetch(request).status == "effective"

    assert {:error, :stale_review} =
             NotificationRestrictions.cancel(request, stale.review_token, "operator")

    {:ok, removal} = NotificationPolicy.review_removal()

    assert {:error, :restricted_endpoint} =
             NotificationPolicy.remove(removal.review_token, 1, "operator")

    {:ok, restore} = NotificationRestrictions.review_restore(request)

    assert {:ok, "cancelled"} =
             NotificationRestrictions.cancel(request, restore.review_token, "another")

    refute NotificationRestrictions.denied?("ops", scope)

    assert %{status: "cancelled", cancelled_by: "another", actor: "operator", checked_revision: 1} =
             NotificationRestrictions.fetch(request)

    assert {:ok, "cancelled"} = NotificationRestrictions.convert(request)
  end

  test "denial queues behind admission and blocks every later guard read" do
    task =
      hold(fn ->
        NotificationActivation.lock!()
        NotificationRestrictions.guard!(["ops"])
        refute NotificationRestrictions.denied?("ops", "coverage:example")
      end)

    request = Ecto.UUID.generate()
    denial = Task.async(fn -> NotificationRestrictions.deny(request, "ops", "*", "operator") end)
    assert Task.yield(denial, 50) == nil
    release(task)
    assert {:ok, "pending"} = Task.await(denial)

    assert {:ok, true} =
             Repo.transaction(fn ->
               NotificationActivation.lock!()
               NotificationRestrictions.guard!(["ops"])
               NotificationRestrictions.denied?("ops", "coverage:example")
             end)

    {:ok, review} = NotificationRestrictions.review_restore(request)

    assert {:ok, "cancelled"} =
             NotificationRestrictions.cancel(request, review.review_token, "operator")

    assert {:ok, "cancelled"} = NotificationRestrictions.convert(request)
  end

  defp hold(lock) do
    parent = self()

    task =
      Task.async(fn ->
        Repo.transaction(fn ->
          lock.()
          send(parent, :holding)

          receive do
            :release -> :done
          after
            7000 -> raise "lock not released"
          end
        end)
      end)

    assert_receive :holding, 2000
    task
  end

  defp release(task) do
    send(task.pid, :release)
    assert {:ok, :done} = Task.await(task)
  end
end
