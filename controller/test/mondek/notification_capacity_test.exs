# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationCapacityTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    NotificationCapacity,
    NotificationComparisonFixture,
    NotificationFanout,
    NotificationPolicy,
    NotificationProject,
    NotificationProjectPreview,
    NotificationQualification,
    NotificationQueues,
    NotificationRestrictions,
    NotificationStagingWorker,
    NotificationTransactions
  }

  @moduletag :tmp_dir

  defmodule Stalled do
    use Oban.Worker

    @impl true
    def perform(_) do
      send(CapacityOwner, {:started, self()})

      receive do
        :finish -> :ok
      after
        5000 -> :ok
      end
    end
  end

  setup %{tmp_dir: dir} do
    NotificationFanout.configure(dir)
    NotificationComparisonFixture.install!()

    on_exit(fn ->
      NotificationTransactions.reserve(false)
      :persistent_term.erase({NotificationCapacity, CapacityWorkers})
    end)

    manifest = NotificationPolicy.snapshot!(1).manifest
    %{pages: manifest, routine: %{manifest | "routes" => [], "defaults" => %{}}}
  end

  defp install(manifest, live \\ true) do
    assert {:ok, %{valid: true} = review} =
             NotificationProjectPreview.review(%{"manifest" => manifest})

    NotificationPolicy.install(manifest, review.review_token, review.revision, "ops", live: live)
  end

  test "old snapshots default to comparison and adoption requires explicit activation", %{
    pages: pages
  } do
    refute NotificationPolicy.ever_live?()
    refute NotificationPolicy.live?(0)
    refute NotificationPolicy.live?(1)
    assert {:ok, 2} = install(pages)
    assert {:ok, 2} = install(pages)
    assert NotificationPolicy.live?()
    assert NotificationPolicy.live?(2)
    refute NotificationPolicy.live?(1)
    assert {:error, :live_policy} = install(pages, false)
    assert {:ok, %{drainers: ["c"]} = review} = NotificationPolicy.review_removal()
    assert {:error, :live_policy} = NotificationPolicy.remove(review.review_token, 2, "ops")

    NotificationTransactions.reserve(false)
    assert :ok = NotificationCapacity.reconcile()
    assert NotificationTransactions.status().reserved
    assert {:ok, 3} = NotificationPolicy.remove(review.review_token, 2, "ops", live: true)
    refute NotificationPolicy.live?()
    assert NotificationPolicy.ever_live?()
    refute NotificationTransactions.status().reserved
  end

  test "a padded inventory key cannot roll back a live upload or block staging", %{pages: pages} do
    connect()
    assert {:ok, 2} = install(pages)
    normal = measurement("WARN")
    id = "10000000-0000-4000-8000-000000000002"
    padded = "disk" <> String.duplicate(" ", 600)
    assert Mondek.Parameters.text?(padded, 200)

    assert {1, _} =
             Repo.update_all(from(a in Assignment, where: a.id == ^id), set: [source_key: padded])

    report =
      measurement("CRIT", 1, %{"assignment_id" => id})
      |> put_in(["results", Access.at(0), "key"], "readiness")

    assert {:ok,
            %{"dispositions" => [%{"disposition" => "current"}, %{"disposition" => "current"}]}} =
             Monitoring.ingest(envelope([normal, report]), at())

    jobs =
      Repo.all(
        from j in Oban.Job, where: j.worker == "Mondek.NotificationStagingWorker", order_by: j.id
      )

    assert Enum.map(jobs, & &1.queue) == ~w(notification_staging notification_staging_immediate)

    for job <- jobs do
      assert :ok = NotificationStagingWorker.perform(job)

      assert Repo.aggregate(
               from(o in Occurrence,
                 where: fragment("?->>'event' = ?", o.projection, ^job.args["event_id"])
               ),
               :count
             ) == 2
    end
  end

  test "a cold 32-report upload reads one manifest and replay schedules nothing", %{pages: pages} do
    ids =
      for i <- 1..32 do
        {:ok, a} =
          create_source_fixture("service", "Test #{i}", %{
            "path" => "/",
            "warn_percent" => 80,
            "crit_percent" => 90
          })

        a["id"]
      end

    {:ok, _} = connect(%{"prepared" => Map.new(ids, &{&1, 1})})
    assert {:ok, 2} = install(pages)
    reports = Enum.map(ids, &measurement("CRIT", 1, %{"assignment_id" => &1}))
    cache = Mondek.NotificationPolicyCache
    :ok = Supervisor.terminate_child(Mondek.Supervisor, cache)
    {:ok, _} = Supervisor.restart_child(Mondek.Supervisor, cache)
    key = make_ref()
    :ok = :telemetry.attach(key, [:mondek, :repo, :query], &__MODULE__.observe/4, self())

    try do
      assert {:ok, %{"dispositions" => results}} = Monitoring.ingest(envelope(reports), at())
      assert Enum.all?(results, &(&1["disposition"] == "current"))
      assert_received :manifest
      refute_received :manifest
      assert {:ok, %{"dispositions" => duplicates}} = Monitoring.ingest(envelope(reports), at())
      assert Enum.all?(duplicates, &(&1["disposition"] == "duplicate"))
      refute_received :manifest
    after
      :telemetry.detach(key)
    end

    assert Repo.aggregate(
             from(j in Oban.Job, where: j.queue == "notification_staging_immediate"),
             :count
           ) == 32

    assert :ets.info(cache, :size) == 0
    assert Process.get(cache) == nil
  end

  def observe(
        _,
        _,
        %{query: "SELECT manifest, endpoints FROM notification_policy_snapshots" <> _},
        owner
      )
      when owner == self(), do: send(owner, :manifest)

  def observe(
        _,
        _,
        %{
          query:
            "SELECT policy_revision,staging_version,kind FROM notification_decision_work" <> _
        },
        {owner, worker}
      )
      when worker == self() do
    send(owner, :version_read)

    receive do
      :continue -> :ok
    after
      5000 -> raise "staging race timed out"
    end
  end

  def observe(_, _, _, _), do: :ok

  test "a newer page stages before WARN and a concurrent wake keeps one pinned job", %{
    pages: pages
  } do
    connect()
    assert {:ok, 2} = install(pages)
    assert disposition(ingest(measurement("WARN"))) == "current"
    assert disposition(ingest(measurement("CRIT", 2))) == "current"

    [warn, crit] =
      Repo.all(
        from j in Oban.Job, where: j.worker == "Mondek.NotificationStagingWorker", order_by: j.id
      )

    assert warn.queue == "notification_staging"
    assert crit.queue == "notification_staging_immediate"
    owner = self()

    task =
      Task.async(fn ->
        key = make_ref()

        :ok =
          :telemetry.attach(key, [:mondek, :repo, :query], &__MODULE__.observe/4, {owner, self()})

        try do
          NotificationStagingWorker.perform(crit)
        after
          :telemetry.detach(key)
        end
      end)

    assert_receive :version_read, 3000
    event = crit.args["event_id"]
    assert {:ok, _} = Repo.transaction(fn -> NotificationStagingWorker.enqueue!(event) end)
    send(task.pid, :continue)
    assert {:snooze, 0} = Task.await(task)
    assert :ok = NotificationStagingWorker.perform(crit)
    assert :ok = NotificationStagingWorker.perform(warn)

    assert Repo.aggregate(
             from(j in Oban.Job, where: j.worker == "Mondek.NotificationStagingWorker"),
             :count
           ) == 2

    assert [a, b] = Repo.all(Occurrence)

    for row <- [a, b] do
      assert row.projection["event"] == event
      accept(row)
    end

    assert disposition(ingest(measurement("OK", 3))) == "current"

    assert Repo.one!(
             from j in Oban.Job,
               where: j.worker == "Mondek.NotificationStagingWorker",
               order_by: [desc: j.id],
               limit: 1
           ).queue == "notification_staging"
  end

  for {severity, blocked, slots} <- [
        {"CRIT", :notification_staging, 2},
        {"WARN", :notification_staging_immediate, 1}
      ] do
    test "#{severity} stages while all #{blocked} slots are occupied", %{pages: pages} do
      connect()
      assert {:ok, 2} = install(pages)
      Process.register(self(), CapacityOwner)

      start_supervised!(
        {Oban,
         name: CapacityWorkers,
         repo: Repo,
         queues: [notification_staging: 2, notification_staging_immediate: 1],
         plugins: false}
      )

      holders = for _ <- 1..unquote(slots), do: stall(unquote(blocked))

      try do
        assert disposition(ingest(measurement(unquote(severity)))) == "current"
        wait_for(fn -> Repo.aggregate(Occurrence, :count) == 2 end, 200)

        assert length(Oban.check_queue(CapacityWorkers, queue: unquote(blocked)).running) ==
                 unquote(slots)
      after
        for pid <- holders, do: send(pid, :finish)
      end
    end
  end

  test "comparison restages with the pinned preference but honors current denials", %{
    pages: pages,
    routine: routine
  } do
    connect()
    assert {:ok, 2} = install(pages)
    assert disposition(ingest(measurement("CRIT"))) == "current"

    jobs =
      from j in Oban.Job, where: j.worker == "Mondek.NotificationStagingWorker", order_by: j.id

    initial = Repo.one!(jobs)
    assert :ok = NotificationStagingWorker.perform(initial)
    assert {:ok, 3} = install(routine)

    assert {:ok, "pending"} =
             NotificationRestrictions.deny(Ecto.UUID.generate(), "support", "*", "ops")

    NotificationComparisonFixture.compare!()
    assert [_, replacement] = Repo.all(jobs)
    assert replacement.queue == "notification_staging_immediate"
    assert replacement.args == initial.args
    assert :ok = NotificationStagingWorker.perform(replacement)
    denied = Repo.one!(from o in Occurrence, where: o.destination == "webhook:b")
    refute match?({:ok, {_, _, _}}, NotificationQualification.admit_routed(denied.id))
    refute Repo.exists?(from a in Attempt, where: a.occurrence_id == ^denied.id)
  end

  test "a pre-upgrade Routine job stays put across comparison and worker startup", %{pages: pages} do
    connect()
    assert {:ok, 2} = install(pages)
    assert disposition(ingest(measurement("CRIT"))) == "current"
    jobs = from j in Oban.Job, where: j.worker == "Mondek.NotificationStagingWorker"
    original = Repo.one!(jobs)
    assert {1, _} = Repo.update_all(jobs, set: [queue: "notification_staging"])
    NotificationComparisonFixture.compare!()
    assert Repo.one!(jobs).id == original.id
    assert Repo.one!(jobs).queue == "notification_staging"

    start_supervised!(
      {Oban,
       name: CapacityWorkers,
       repo: Repo,
       queues: [notification_staging: 2, notification_staging_immediate: 1],
       plugins: false}
    )

    wait_for(fn -> Repo.get!(Oban.Job, original.id).state == "completed" end, 200)
    assert Repo.aggregate(Occurrence, :count) == 2
  end

  test "health staging warms its pinned revision before transactional qualification", %{
    pages: pages
  } do
    connect()
    assert {:ok, 2} = install(pages)
    assert disposition(ingest(measurement("CRIT"))) == "current"
    stage = Repo.one!(from j in Oban.Job, where: j.worker == "Mondek.NotificationStagingWorker")
    cache = Mondek.NotificationPolicyCache
    :ok = Supervisor.terminate_child(Mondek.Supervisor, cache)
    {:ok, _} = Supervisor.restart_child(Mondek.Supervisor, cache)
    assert :ets.info(cache, :size) == 0
    assert :ok = Mondek.NotificationStagingWorker.perform(stage)
    assert :ets.member(cache, {Process.whereis(Repo), 2})
    assert Repo.aggregate(Occurrence, :count) == 2
  end

  test "live removal rechecks open coverage and terminal debt, including the staging gaps", %{
    pages: pages
  } do
    connect()
    assert {:ok, 2} = install(pages)
    assert {:ok, review} = NotificationPolicy.review_removal()
    remove = fn -> NotificationPolicy.remove(review.review_token, 2, "ops", live: true) end
    assert disposition(ingest(measurement("CRIT"))) == "current"
    assert {:error, :outstanding_endpoint} = remove.()
    [[event]] = Repo.query!("SELECT event_id::text FROM notification_decision_work").rows
    assert {:ok, [a, b]} = NotificationQualification.stage(event)
    accept(a)
    accept(b)
    assert {:error, :outstanding_endpoint} = remove.()
    ingest(measurement("OK", 2))
    assert {:error, :outstanding_endpoint} = remove.()
    assert {:ok, [close_a, close_b]} = NotificationQualification.stage(event)
    accept(close_a)
    assert {:error, :outstanding_endpoint} = remove.()
    accept(close_b)
    assert {:ok, 3} = remove.()
  end

  defp accept(row) do
    assert {:ok, {_, attempt, _}} = NotificationQualification.admit_routed(row.id)
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :accepted)
  end

  test "a live capture after the owner scan fences a drifting removal", %{pages: pages} do
    connect()
    assert {:ok, 2} = install(pages)
    assert {:ok, review} = NotificationPolicy.review_removal()

    :ok =
      :telemetry.attach(
        __MODULE__,
        [:mondek, :repo, :query],
        &__MODULE__.pause_coverage/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(__MODULE__) end)

    task =
      Task.async(fn -> NotificationPolicy.remove(review.review_token, 2, "ops", live: true) end)

    assert_receive {:inspected, pid}, 2000
    assert disposition(ingest(measurement("CRIT"))) == "current"
    send(pid, :resume)
    assert {:error, :stale_review} = Task.await(task)
    assert NotificationPolicy.live?()
    assert NotificationTransactions.status().reserved
  end

  def pause_coverage(_, _, %{query: query}, parent) do
    if String.contains?(query, "WITH owners(kind, owner_id, incident_id)") do
      send(parent, {:inspected, self()})

      receive do
        :resume -> :ok
      after
        5000 -> :ok
      end
    end
  end

  test "legacy open coverage alone permits reviewed rollback", %{pages: pages} do
    connect()
    ingest(measurement("CRIT"))
    assert Repo.aggregate(Occurrence, :count) == 2
    assert {:ok, 2} = install(pages)
    assert {:ok, review} = NotificationPolicy.review_removal()
    assert {:ok, 3} = NotificationPolicy.remove(review.review_token, 2, "ops", live: true)
    assert Repo.aggregate(Occurrence, :count) == 2
  end

  test "a single permit blocks an addition but supports an existing split on restart", %{
    pages: pages
  } do
    limit = NotificationTransactions.status().limit
    set = fn n -> :sys.replace_state(NotificationTransactions, &%{&1 | limit: n}) end
    on_exit(fn -> set.(limit) end)
    set.(1)
    assert {:error, :insufficient_notification_capacity} = install(pages)
    set.(limit)
    assert {:ok, 2} = install(pages)
    NotificationTransactions.reserve(false)
    set.(1)

    assert ExUnit.CaptureLog.capture_log(fn -> NotificationCapacity.reconcile() end) =~
             "share one transaction permit"

    assert NotificationTransactions.status().degraded

    for class <- [:immediate, :routine] do
      assert {:ok, :done} = NotificationTransactions.transaction(class, fn -> :done end)
    end
  end

  test "mixed changes flag ownership and intentional block revocations before any capacity work",
       %{routine: routine, pages: pages} do
    old = NotificationProject.compile!(routine)
    proposed = NotificationProject.compile!(pages)
    blocked = %{proposed | blocks: MapSet.new(["runner:" <> control()["installation_id"]])}
    moved = %{proposed | endpoints: Map.delete(proposed.endpoints, "b")}
    assert %{deny_first: ["ops"]} = NotificationCapacity.plan(old, blocked)
    assert %{deny_first: ["support"]} = NotificationCapacity.plan(old, moved)
    assert %{deny_first: []} = NotificationCapacity.plan(old, proposed)
  end

  test "a stalled receiver cannot roll back an independent denial during first reserve", %{
    routine: routine,
    pages: pages
  } do
    assert {:ok, 2} = install(routine)

    mixed =
      Map.update!(pages, "mappings", &Enum.reject(&1, fn m -> m["recipient"] == "support" end))

    assert {:error, {:deny_first, ["support"]}} = install(mixed)
    id = Ecto.UUID.generate()
    assert {:ok, "pending"} = NotificationRestrictions.deny(id, "support", "*", "ops")

    Process.register(self(), CapacityOwner)
    workers()
    assert :ok = NotificationCapacity.reconcile(CapacityWorkers)
    holders = for _ <- 1..2, do: stall(:notifications)
    project = NotificationProject.compile!(mixed)

    activation =
      Task.async(fn ->
        NotificationCapacity.change(
          project,
          fn -> flunk("commit while both slots are busy") end,
          CapacityWorkers
        )
      end)

    wait_for(fn -> limit(:notifications) == 1 end)
    assert NotificationRestrictions.denied?("support", "*")
    refute NotificationCapacity.ready?(:notification_immediate_1, CapacityWorkers)
    assert {:ok, "effective"} = NotificationRestrictions.convert(id)
    assert {:error, :capacity_timeout} = Task.await(activation)
    assert NotificationPolicy.active_revision!() == 2
    assert NotificationPolicy.live?()
    wait_for(fn -> limit(:notifications) == 2 end)
    refute NotificationTransactions.status().reserved
    for holder <- holders, do: send(holder, :finish)
    wait_for(fn -> idle?(:notifications) end)

    assert :ok = NotificationCapacity.reconcile(CapacityWorkers)
    assert NotificationRestrictions.denied?("support", "*")
    assert {:ok, 3} = install(mixed)
    assert :ok = NotificationCapacity.reconcile(CapacityWorkers)
    wait_for(fn -> NotificationCapacity.ready?(:notification_immediate_1, CapacityWorkers) end)
    assert limit(:notifications) == 1
    assert NotificationRestrictions.denied?("support", "*")

    # Simulate the producer restarting at its configured startup limit.
    :ok = Oban.scale_queue(CapacityWorkers, queue: :notifications, limit: 2, local_only: true)
    wait_for(fn -> limit(:notifications) == 2 end)
    refute NotificationCapacity.ready?(:notifications, CapacityWorkers)
    refute NotificationCapacity.ready?(:notification_immediate_1, CapacityWorkers)
    :ok = NotificationCapacity.reconcile(CapacityWorkers)
    wait_for(fn -> limit(:notifications) == 1 end)
    page = stall(:notification_immediate_1)
    assert {:ok, 4} = install(routine)
    :ok = NotificationCapacity.reconcile(CapacityWorkers)
    refute NotificationCapacity.ready?(:notification_immediate_1, CapacityWorkers)
    assert limit(:notifications) == 1
    send(page, :finish)
    wait_for(fn -> idle?(:notification_immediate_1) end)
    :ok = NotificationCapacity.reconcile(CapacityWorkers)
    wait_for(fn -> limit(:notifications) == 2 end)
  end

  defp workers do
    opts =
      NotificationQueues.oban_options(
        name: CapacityWorkers,
        repo: Repo,
        queues: [notifications: 4],
        plugins: false,
        stage_interval: 100
      )

    start_supervised!({Oban, opts})
  end

  defp stall(queue) do
    Oban.insert!(CapacityWorkers, Stalled.new(%{}, queue: queue))
    assert_receive {:started, pid}, 2000
    pid
  end

  defp limit(queue), do: Oban.check_queue(CapacityWorkers, queue: queue).limit
  defp idle?(queue), do: Oban.check_queue(CapacityWorkers, queue: queue).running == []
  defp wait_for(check, n \\ 100)
  defp wait_for(check, 0), do: assert(check.())

  defp wait_for(check, n) do
    unless check.() do
      Process.sleep(10)
      wait_for(check, n - 1)
    end
  end

  test "rescued closers serialize overlapping assignments without blocking unrelated work or pages" do
    NotificationTransactions.reserve(true)
    parent = self()

    hold = fn kind, ids ->
      Task.async(fn ->
        NotificationTransactions.transaction({kind, MapSet.new(ids)}, fn ->
          send(parent, {:admitted, self()})

          receive do
            :release -> :ok
          end
        end)
      end)
    end

    for {first_kind, waiting_kind} <- [rescue: :rescue, collect: :rescue, rescue: :collect] do
      first = hold.(first_kind, [1, 2])
      assert_receive {:admitted, first_pid}, 1000
      assert first_pid == first.pid
      blocked = hold.(waiting_kind, [2, 3])
      wait_for(fn -> length(:sys.get_state(NotificationTransactions).waiting) == 1 end)
      others = for n <- [4, 5], do: hold.(:rescue, [n])

      for _ <- others do
        assert_receive {:admitted, pid}, 1000
        assert pid != blocked.pid
      end

      assert %{routine: 3, reserved: true} = NotificationTransactions.status()
      assert {:ok, :page} = NotificationTransactions.transaction(:immediate, fn -> :page end)
      Task.shutdown(first, :brutal_kill)
      assert_receive {:admitted, next}, 1000
      assert next == blocked.pid
      for t <- [blocked | others], do: send(t.pid, :release)
      assert [{:ok, :ok}, {:ok, :ok}, {:ok, :ok}] = Task.await_many([blocked | others])
    end

    active = hold.(:collect, [1])
    assert_receive {:admitted, _}, 1000
    retry = hold.(:rescue, [1, 2])
    wait_for(fn -> length(:sys.get_state(NotificationTransactions).waiting) == 1 end)
    later = hold.(:collect, [2])
    wait_for(fn -> length(:sys.get_state(NotificationTransactions).waiting) == 2 end)

    assert {:ok, :other} =
             NotificationTransactions.transaction({:collect, MapSet.new([3])}, fn -> :other end)

    assert {:ok, :page} = NotificationTransactions.transaction(:immediate, fn -> :page end)

    for {task, next} <- [{active, retry}, {retry, later}] do
      send(task.pid, :release)
      assert_receive {:admitted, pid}, 1000
      assert pid == next.pid
    end

    send(later.pid, :release)
    assert [{:ok, :ok}, {:ok, :ok}, {:ok, :ok}] = Task.await_many([active, retry, later])
  end

  test "reserved admission and receipt bypass four Routine callers, and lock timeouts roll back" do
    NotificationTransactions.reserve(true)
    parent = self()

    callers =
      for _ <- 1..4 do
        Task.async(fn ->
          NotificationTransactions.transaction(:routine, fn ->
            send(parent, {:admitted, self()})

            receive do
              :release -> :ok
            end
          end)
        end)
      end

    for _ <- 1..3, do: assert_receive({:admitted, _}, 1000)
    refute_receive {:admitted, _}, 30

    for step <- [:admit, :receipt] do
      assert {:ok, ^step} = NotificationTransactions.transaction(:immediate, fn -> step end)
    end

    for task <- callers, do: send(task.pid, :release)
    assert [{:ok, :ok}, {:ok, :ok}, {:ok, :ok}, {:ok, :ok}] = Task.await_many(callers)

    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(689834)")

      task =
        Task.async(fn ->
          NotificationTransactions.transaction(:immediate, fn ->
            Repo.query!(
              "INSERT INTO notification_recipient_guards (recipient) VALUES ('rollback')"
            )

            Repo.query!("SELECT pg_advisory_xact_lock(689834)")
          end)
        end)

      assert {:error, :notification_lock_timeout} = Task.await(task)
    end)

    assert [] ==
             Repo.query!("SELECT FROM notification_recipient_guards WHERE recipient='rollback'").rows
  end
end
