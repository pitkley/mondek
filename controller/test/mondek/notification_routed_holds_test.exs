# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationRoutedHoldsTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    CorrelationCredit,
    MonitoringIncident,
    MonitoringLoss,
    NotificationComparisonFixture,
    NotificationFanout,
    NotificationPolicy,
    NotificationProjectPreview,
    NotificationScheduler,
    NotificationStagingWorker,
    NotificationTransactions,
    RoutedNotificationWorker
  }

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    pid =
      start_supervised!({Bandit, plug: {NotificationFanout, self()}, port: 0, ip: {127, 0, 0, 1}})

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    NotificationFanout.configure(dir, "http://127.0.0.1:#{port}")
    connect()
    NotificationComparisonFixture.install!()

    on_exit(fn ->
      NotificationTransactions.reserve(false)
    end)

    manifest = NotificationPolicy.snapshot!(1).manifest
    {:ok, preview} = NotificationProjectPreview.review(%{"manifest" => manifest})

    {:ok, 2} =
      NotificationPolicy.install(manifest, preview.review_token, 1, "operator", live: true)

    :ok
  end

  defp start_job(destination) do
    stage = Repo.one!(from j in Oban.Job, where: j.worker == ^inspect(NotificationStagingWorker))
    :ok = NotificationStagingWorker.perform(stage)

    executing_job(destination)
  end

  defp executing_job(destination) do
    job =
      Repo.one!(
        from j in Oban.Job,
          join: o in Occurrence,
          on: fragment("?->>'occurrence_id' = ?::text", j.args, o.id),
          where: j.worker == ^inspect(RoutedNotificationWorker) and o.destination == ^destination,
          order_by: j.id,
          limit: 1
      )

    Monitoring.change(job, %{
      state: "executing",
      attempt: 1,
      attempted_at: NotificationScheduler.now()
    })
  end

  def observe([:mondek, :repo, :query], _, %{query: query}, owner) do
    if Process.get(:hold_assignment) && String.contains?(query, "assignments") &&
         String.contains?(query, "FOR UPDATE") do
      Process.delete(:hold_assignment)
      send(owner, :locked)

      receive do
        :resume -> :ok
      after
        3000 -> :timeout
      end
    end
  end

  def observe([:mondek, :notification, :immediate_retry], _, _, owner) do
    send(owner, {:retry, self(), Repo.in_transaction?()})

    receive do
      :resume -> :ok
    after
      3000 -> :timeout
    end
  end

  defp watch_retries do
    ref = make_ref()

    :ok =
      :telemetry.attach_many(
        ref,
        [[:mondek, :repo, :query], [:mondek, :notification, :immediate_retry]],
        &__MODULE__.observe/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(ref) end)
  end

  test "sibling Immediate jobs can both send after a real assignment lock timeout" do
    ingest(measurement("CRIT"))
    a = start_job("webhook:a")
    b = executing_job("webhook:b")
    watch_retries()

    first =
      Task.async(fn ->
        Process.put(:hold_assignment, true)
        RoutedNotificationWorker.perform(b)
      end)

    assert_receive :locked, 2000
    second = Task.async(fn -> RoutedNotificationWorker.perform(a) end)
    assert_receive {:retry, pid, false}, 2000
    send(first.pid, :resume)
    # The fixture returns HTTP 503 on /b. Its normal transport backoff still applies.
    assert Task.await(first) == {:snooze, 30}
    send(pid, :resume)
    assert Task.await(second) == :ok

    for {job, path} <- [{a, "/a"}, {b, "/b"}] do
      id = job.args["occurrence_id"]
      assert_received {:received, ^path, ^id}
      assert Repo.get!(CorrelationCredit, id).spent == 1
    end

    assert Repo.aggregate(Attempt, :count) == 2
    refute_received {:received, _, _}
  end

  test "a retry observes an acknowledgement committed after the timeout" do
    ingest(measurement("CRIT"))
    job = start_job("webhook:a")
    incident = Repo.one!(Incident)
    watch_retries()

    {:ok, task} =
      Repo.transaction(fn ->
        Monitoring.lock_assignment(incident.assignment_id)
        task = Task.async(fn -> RoutedNotificationWorker.perform(job) end)
        assert_receive {:retry, _, false}, 2000
        task
      end)

    {:ok, _} =
      reviewed_acknowledgement_fixture(incident.id, 3600, "Hold", NotificationScheduler.now())

    send(task.pid, :resume)
    assert {:snooze, seconds} = Task.await(task)
    assert seconds > 1
    refute Repo.exists?(Attempt)
  end

  for level <- ["CRIT", "WARN"] do
    test "persistent contention snoozes " <> level do
      ingest(measurement(unquote(level)))
      job = start_job("webhook:a")
      watch_retries()

      Repo.transaction(fn ->
        Monitoring.lock_assignment(Repo.one!(Incident).assignment_id)
        task = Task.async(fn -> RoutedNotificationWorker.perform(job) end)

        if unquote(level) == "CRIT" do
          assert_receive {:retry, pid, false}, 2000
          send(pid, :resume)
        end

        assert {:snooze, 1} = Task.await(task)
        refute_received {:retry, _, _}
      end)

      refute Repo.exists?(Attempt)
    end
  end

  test "acknowledgement parks still available failures without occupying either receiver" do
    assert disposition(ingest(measurement("CRIT"))) == "current"
    stage = Repo.one!(from j in Oban.Job, where: j.worker == ^inspect(NotificationStagingWorker))
    :ok = NotificationStagingWorker.perform(stage)
    jobs = Repo.all(from j in Oban.Job, where: j.worker == ^inspect(RoutedNotificationWorker))
    assert length(jobs) == 2
    id = Repo.one!(Incident).id
    now = NotificationScheduler.now()
    {:ok, _} = reviewed_acknowledgement_fixture(id, 3600, "Hold", now)

    for job <- jobs do
      parked = Repo.reload!(job)
      assert parked.state == "scheduled"
      assert parked.scheduled_at == DateTime.add(now, 3600)
      assert parked.attempt == 0

      assert parked.args["mondek_hold_revision"] ==
               Repo.get!(Occurrence, job.args["occurrence_id"]).gate_revision
    end

    refute Repo.exists?(Attempt)
    assert {:ok, {0, _}} = NotificationScheduler.wake(now)
    {:ok, _} = reviewed_acknowledgement_fixture(id, 0, "Resume", now)
    assert {:ok, {2, _}} = NotificationScheduler.wake(now)
    assert Enum.all?(jobs, &(Repo.reload!(&1).state == "available"))
  end

  test "an acknowledgement cancelled between admission and snooze wakes the same Immediate job once" do
    assert disposition(ingest(measurement("CRIT"))) == "current"
    job = start_job("webhook:a")
    id = job.args["occurrence_id"]
    incident = Repo.one!(Incident)
    now = NotificationScheduler.now()

    options = %{
      "mode" => "until_incident_ends",
      "revision" => incident.acknowledgement_revision,
      "attention_revision" => incident.attention_revision
    }

    {:ok, _} = Monitoring.acknowledge(incident.id, options, "Investigating", now)
    assert {:snooze, 86_400} = RoutedNotificationWorker.perform(job)
    {:ok, _} = reviewed_acknowledgement_fixture(incident.id, 0, "Resume", now)
    # The sibling is already parked by the acknowledgement writer.
    assert {:ok, {1, _}} = NotificationScheduler.wake(now)
    assert Repo.reload!(job).state == "executing"
    :ok = Oban.Engines.Basic.snooze_job(Oban.config(), job, 86_400)
    assert {:ok, {1, _}} = NotificationScheduler.wake(now)
    assert {:ok, {0, _}} = NotificationScheduler.wake(now)
    awake = Repo.reload!(job)
    assert awake.state == "available"
    assert awake.attempt == 0
    refute Map.has_key?(awake.args, "mondek_hold_revision")
    assert Repo.get!(CorrelationCredit, id).spent == 0
    refute Repo.exists?(Attempt)
    assert :ok = RoutedNotificationWorker.perform(awake)
    assert_receive {:received, "/a", ^id}
  end

  test "Routine timed holds wake at the exact deadline without a new report" do
    assert disposition(ingest(measurement("WARN"))) == "current"
    job = start_job("webhook:a")
    incident = Repo.one!(Incident)
    now = NotificationScheduler.now()
    {:ok, _} = reviewed_acknowledgement_fixture(incident.id, 7200, "Investigating", now)
    assert {:snooze, delay} = RoutedNotificationWorker.perform(job)
    assert delay in 7100..7200
    :ok = Oban.Engines.Basic.snooze_job(Oban.config(), job, delay)
    due = DateTime.add(now, 7200)
    assert {:ok, {0, _}} = NotificationScheduler.wake(DateTime.add(due, -1, :microsecond))
    assert {:ok, {2, _}} = NotificationScheduler.wake(due)
    refute Repo.exists?(Attempt)
  end

  test "a timed outage acknowledgement parks beyond the installation worker's repair interval" do
    {:ok, _} = MonitoringLoss.reconcile(at())
    {:ok, _} = MonitoringLoss.reconcile(DateTime.add(at(), 86400))
    job = start_job("webhook:a")
    incident = Repo.one!(MonitoringIncident)
    now = NotificationScheduler.now()

    {:ok, _} =
      reviewed_monitoring_acknowledgement_fixture(incident.id, 7200, "Investigating", now)

    assert {:snooze, delay} = RoutedNotificationWorker.perform(job)
    assert delay in 7100..7200
    :ok = Oban.Engines.Basic.snooze_job(Oban.config(), job, delay)
    assert {:ok, {0, _}} = NotificationScheduler.wake(DateTime.add(now, 60))
    assert {:ok, {1, _}} = NotificationScheduler.wake(DateTime.add(now, 7200))
  end

  test "a natural Oban wake followed by a failed delivery cannot shorten receiver backoff" do
    assert disposition(ingest(measurement("CRIT"))) == "current"
    job = start_job("webhook:b")
    incident = Repo.one!(Incident)
    now = NotificationScheduler.now()
    {:ok, _} = reviewed_acknowledgement_fixture(incident.id, 120, "Investigating", now)
    {:snooze, delay} = RoutedNotificationWorker.perform(job)
    :ok = Oban.Engines.Basic.snooze_job(Oban.config(), job, delay)
    {:ok, _} = reviewed_acknowledgement_fixture(incident.id, 0, "Resume", now)

    awake =
      Monitoring.change(Repo.reload!(job), %{
        state: "executing",
        attempt: 1,
        attempted_at: NotificationScheduler.now()
      })

    assert {:snooze, 30} = RoutedNotificationWorker.perform(awake)
    :ok = Oban.Engines.Basic.snooze_job(Oban.config(), awake, 30)
    assert_receive {:received, "/b", _}
    {:ok, _} = reviewed_acknowledgement_fixture(incident.id, 120, "Pause", now)
    # Only the sibling held by the first acknowledgement wakes here.
    assert {:ok, {1, _}} = NotificationScheduler.wake(now)
    assert Repo.reload!(job).state == "scheduled"
  end
end
