# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# MIX_ENV=test PGPORT=55433 mix run --no-start profiles/notification_admission.exs
# Local PostgreSQL and BEAM clocks must agree. Each sample starts with a real
# acknowledgement gate. Synthetic siblings occupy Oban slots with loopback I/O.
defmodule NotificationAdmission do
  use Oban.Worker, queue: :sibling, max_attempts: 1
  import ExUnit.Assertions

  alias Mondek.{
    Attempt,
    CorrelationCredit,
    Incident,
    NotificationScheduler,
    NotificationWorker,
    Occurrence,
    Repo
  }

  @admit {NotificationWorker, :begin_attempt, 3}
  @request {:httpc, :request, 4}
  @runs 3
  @stall_ms 1000

  def init(opts), do: opts

  def call(%{request_path: "/slow"} = conn, owner) do
    send(owner, {:occupied, DateTime.utc_now()})
    Process.sleep(@stall_ms)
    Plug.Conn.send_resp(conn, 204, "")
  end

  def call(conn, owner) do
    received = DateTime.utc_now()
    [id] = Plug.Conn.get_req_header(conn, "x-mondek-occurrence")
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    %{"occurrence_id" => ^id} = Jason.decode!(body)
    response = Plug.Conn.send_resp(conn, 204, "")
    send(owner, {:received, id, received, DateTime.utc_now()})
    response
  end

  @impl true
  def perform(%{args: %{"port" => port}}) do
    url = ~c"http://127.0.0.1:#{port}/slow"

    {:ok, {{_, 204, _}, _, _}} =
      :httpc.request(
        :get,
        {url, [{~c"connection", ~c"close"}]},
        [timeout: 5000, autoredirect: false],
        []
      )

    :ok
  end

  def run do
    :test = Mix.env()
    Logger.configure(level: :warning)
    nil = Process.whereis(Repo)

    for app <- [:oban, :bandit, :inets], do: {:ok, _} = Application.ensure_all_started(app)
    :ok = :httpc.set_options(max_sessions: 8)
    {:ok, sink} = Bandit.start_link(plug: {__MODULE__, self()}, ip: {127, 0, 0, 1}, port: 0)
    {:ok, {_, port}} = ThousandIsland.listener_info(sink)
    Application.put_env(:mondek, :notification_adapter, :webhook)
    Application.delete_env(:mondek, :webhook)
    Application.put_env(:mondek, :webhook_url, "http://127.0.0.1:#{port}/healthy")
    database = "mondek_admission_" <> String.replace(Ecto.UUID.generate(), "-", "")

    config =
      Repo.config()
      |> Keyword.delete(:url)
      |> Keyword.merge(database: database, pool: DBConnection.ConnectionPool)

    Application.put_env(:mondek, Repo, config)
    :ok = Repo.__adapter__().storage_up(config)

    try do
      {:ok, results, _} =
        Ecto.Migrator.with_repo(
          Repo,
          fn _ ->
            Ecto.Migrator.run(Repo, :up, all: true, log: false)
            Mondek.Fixtures.seed_source_checks()
            instrument()

            timings =
              for {layout, queues} <- [
                    idle: [notifications: 4],
                    shared: [notifications: 4],
                    split: [notifications: 2, sibling: 2],
                    legacy: [notifications: 4, notification_legacy: 2]
                  ] do
                {:ok, oban} = Oban.start_link(repo: Repo, queues: queues, plugins: false)
                {:ok, scheduler} = NotificationScheduler.start_link([])

                try do
                  samples = for _ <- 1..@runs, do: sample(layout, port)

                  %{
                    layout: layout,
                    slots: Map.new(queues),
                    samples: samples,
                    summary_ms: summary(samples)
                  }
                after
                  GenServer.stop(scheduler)
                  Supervisor.stop(oban)
                end
              end

            backlog = for mode <- [:webhook, :off], do: case_backlog(mode)
            {timings, backlog}
          end,
          pool_size: 12
        )

      {timings, backlog} = results
      IO.puts(Jason.encode!(%{stall_ms: @stall_ms, results: timings, case_backlog: backlog}))
    after
      :telemetry.detach(__MODULE__)
      :erlang.trace_pattern(@admit, false, [:local])
      :erlang.trace_pattern(@request, false, [:local])
      Supervisor.stop(sink)
      :ok = Repo.__adapter__().storage_down(config)
    end
  end

  # Queue actual native work first. Reconcile an expired acknowledgement
  # while that queue is busy, and verify the effect, not just job selection.
  defp case_backlog(mode) do
    Application.put_env(:mondek, :notification_adapter, mode)

    {:ok, %{"id" => assignment}} =
      Mondek.Fixtures.create_source_fixture("blocked", "Blocked", %{"path" => "/"})

    incident =
      Repo.insert!(%Incident{
        assignment_id: assignment,
        health: "CRIT",
        opened_at: DateTime.utc_now(),
        opening_generation: 1
      })

    %{num_rows: 2000} =
      Repo.query!(
        """
        WITH notices AS (
          INSERT INTO occurrences (id,incident_id,kind,attention_revision,payload,destination,inserted_at)
          SELECT gen_random_uuid(),$1,'update',i,'{"webhook_delivery":{"destination_id":"removed"}}',
                 'webhook:removed',now() FROM generate_series(1,2000) i RETURNING id
        )
        INSERT INTO oban_jobs (worker, queue, args)
        SELECT 'Mondek.NotificationWorker','notifications',jsonb_build_object('occurrence_id',id) FROM notices
        """,
        [Ecto.UUID.dump!(incident.id)]
      )

    [[id]] =
      Repo.query!("""
      WITH c AS (
        INSERT INTO correlation_cases (id,title,inserted_at) VALUES (gen_random_uuid(),'Probe',now())
        RETURNING id,topology_revision
      )
      INSERT INTO correlation_acknowledgements
        (id,case_id,revision,topology_revision,mode,until,ceiling,note,actor,inserted_at)
      SELECT gen_random_uuid(),id,1,topology_revision,'until',now()-interval '1 minute','CRIT','','probe',now()
      FROM c RETURNING case_id::text
      """).rows

    :ok = Mondek.NotificationQueues.reassign()

    assert [[2000]] ==
             Repo.query!(
               "SELECT count(*) FROM oban_jobs WHERE queue='notification_control' AND state='available'"
             ).rows

    {:ok, oban} =
      Oban.start_link(
        repo: Repo,
        queues: [notification_control: 1, notification_cases: 1],
        plugins: false
      )

    try do
      reason = if mode == :off, do: "delivery_disabled", else: "transport_unavailable"

      assert Enum.any?(1..100, fn _ ->
               Process.sleep(20)

               Repo.query!(
                 "SELECT 1 FROM occurrences WHERE incident_id=$1 AND $2=ANY(hold_reasons) LIMIT 1",
                 [Ecto.UUID.dump!(incident.id), reason]
               ).num_rows == 1
             end)

      job = Mondek.CorrelationDelivery.enqueue!(%{"case_id" => id})
      wait_for_completion([job.id], System.monotonic_time(:millisecond) + 2000)
      job = Repo.reload!(job)
      assert Mondek.CaseControls.latest(id).ended_at

      [[remaining]] =
        Repo.query!(
          "SELECT count(*) FROM oban_jobs WHERE queue='notification_control' AND state='available'"
        ).rows

      assert remaining > 0

      %{
        mode: mode,
        queued_ms: ms(job.attempted_at, job.inserted_at),
        remaining: remaining
      }
    after
      Supervisor.stop(oban)
      Repo.query!("DELETE FROM oban_jobs WHERE queue='notification_control'")
    end
  end

  defp instrument do
    # scheduled_at is the scheduler's wake clock. Observe the actual transition
    # to available separately, including time spent waiting for the SQL query.
    Repo.query!(
      "CREATE TABLE admission_queue (job_id bigint PRIMARY KEY, entered_at timestamptz NOT NULL)"
    )

    Repo.query!("""
    CREATE FUNCTION admission_entry() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      INSERT INTO admission_queue VALUES (NEW.id, clock_timestamp());
      RETURN NEW;
    END $$
    """)

    Repo.query!("""
    CREATE TRIGGER admission_entry AFTER UPDATE ON oban_jobs FOR EACH ROW
    WHEN (OLD.state='scheduled' AND NEW.state='available' AND NEW.worker='Mondek.NotificationWorker')
    EXECUTE FUNCTION admission_entry()
    """)

    # Trace the post-commit return, not Attempt.started_at (sampled inside
    # the transaction), and the actual HTTP client call in the same process.
    Code.ensure_loaded!(NotificationWorker)
    Code.ensure_loaded!(:httpc)
    1 = :erlang.trace_pattern(@admit, [{:_, [], [{:return_trace}]}], [:local])
    1 = :erlang.trace_pattern(@request, true, [:local])
    :ok = :telemetry.attach(__MODULE__, [:oban, :job, :start], &__MODULE__.trace_job/4, self())
  end

  def trace_job(_, _, %{job: %{worker: "Mondek.NotificationWorker"}}, owner) do
    :erlang.trace(self(), true, [:call, :timestamp, {:tracer, owner}])
  end

  def trace_job(_, _, _, _), do: :ok

  defp sample(layout, port) do
    started = DateTime.utc_now()

    siblings =
      if layout == :idle do
        []
      else
        queue = if layout == :split, do: :sibling, else: :notifications
        for _ <- 1..4, do: Oban.insert!(new(%{"port" => port}, queue: queue))
      end

    slots = %{idle: 0, shared: 4, split: 2, legacy: 4}[layout]

    starts =
      for _ <- 1..slots//1 do
        assert_receive {:occupied, time}, 5000
        time
      end

    {id, job, due} = hold_probe()

    if layout == :legacy do
      original = Application.fetch_env!(:mondek, :webhook_url)
      Application.put_env(:mondek, :webhook_url, original <> "/replacement")
      :ok = Mondek.NotificationQueues.reassign()
      assert Repo.reload!(job).queue == "notification_legacy"
    end

    assert Enum.all?(starts, &(DateTime.diff(due, &1, :millisecond) < @stall_ms))
    assert_receive {:trace_ts, pid, :return_from, @admit, {:ok, {%{id: ^id}, _}}, commit}, 8000
    assert_receive {:trace_ts, ^pid, :call, {:httpc, :request, [:post | _]}, request}, 2000
    assert_receive {:received, ^id, received, responded}, 5000
    for _ <- 1..(length(siblings) - slots)//1, do: assert_receive({:occupied, _}, 5000)
    ids = Enum.map([job | siblings], & &1.id)
    wait_for_completion(ids, System.monotonic_time(:millisecond) + 6000)

    if layout == :legacy,
      do: Application.put_env(:mondek, :webhook_url, Repo.get!(Occurrence, id).destination)

    finished = Repo.reload!(job)
    assert finished.attempt == 1
    assert %{status: "accepted"} = Repo.get_by!(Attempt, occurrence_id: id)
    assert Repo.get!(CorrelationCredit, id).spent == 1
    assert Repo.get!(Occurrence, id).status == "delivered"

    [[entered, eligible, drain]] =
      Repo.query!(
        """
        SELECT q.entered_at, o.first_eligible_at AT TIME ZONE 'UTC',
               (SELECT max(completed_at) AT TIME ZONE 'UTC' FROM oban_jobs WHERE id=ANY($2))
        FROM admission_queue q JOIN oban_jobs j ON j.id=q.job_id
        JOIN occurrences o ON o.id=(j.args->>'occurrence_id')::uuid WHERE j.id=$1
        """,
        [job.id, ids]
      ).rows

    times = %{
      eligible: due,
      due: due,
      wake: finished.scheduled_at,
      queued: entered,
      selected: finished.attempted_at,
      evaluated: eligible,
      admitted: utc(commit),
      first_io: utc(request),
      received: received,
      responded: responded,
      completed: finished.completed_at
    }

    assert DateTime.compare(times.admitted, due) != :lt
    assert DateTime.compare(times.first_io, times.admitted) != :lt
    assert DateTime.compare(times.received, times.first_io) != :lt

    %{
      timestamps: times,
      ms: %{
        scheduler: ms(entered, due),
        queue: ms(times.selected, entered),
        selection_to_admission: ms(times.admitted, times.selected),
        eligibility_to_admission: ms(times.admitted, due),
        eligibility_to_io: ms(times.first_io, due),
        receiver: ms(responded, received),
        completion: ms(times.completed, due),
        drain: ms(drain, started)
      }
    }
  end

  defp hold_probe do
    now = NotificationScheduler.now()
    due = DateTime.add(now, 300, :millisecond)

    {:ok, %{"id" => assignment}} =
      Mondek.Fixtures.create_source_fixture("probe", "Probe", %{"path" => "/"})

    incident =
      Repo.insert!(%Incident{
        assignment_id: assignment,
        health: "CRIT",
        opened_at: now,
        opening_generation: 1,
        acknowledgement_mode: "until",
        acknowledged_until: due,
        acknowledgement_ceiling: "CRIT"
      })

    id = Ecto.UUID.generate()

    Repo.insert!(%Occurrence{
      id: id,
      incident_id: incident.id,
      kind: "firing",
      attention_revision: 1,
      payload: %{"occurrence_id" => id, "health" => "CRIT"},
      destination: Application.fetch_env!(:mondek, :webhook_url),
      inserted_at: now
    })

    Mondek.CorrelationDelivery.epoch!(id, 3)
    # Oban's own staging is intentionally later. Only the scheduler can put
    # this job back into circulation before the sample timeout.
    job =
      Oban.insert!(
        NotificationWorker.new(%{"occurrence_id" => id, "delivery_channel" => "webhook"},
          schedule_in: 60
        )
      )

    assert {:ok, {:gated, _}} = NotificationWorker.begin_attempt(id, nil, job)
    assert Repo.get!(CorrelationCredit, id).spent == 0

    [[recorded]] =
      Repo.query!("SELECT next_due_at FROM occurrences WHERE id=$1", [Ecto.UUID.dump!(id)]).rows

    assert recorded == DateTime.to_naive(due)
    {id, job, due}
  end

  defp wait_for_completion(ids, deadline) do
    [[completed]] =
      Repo.query!("SELECT count(*) FROM oban_jobs WHERE id=ANY($1) AND state='completed'", [ids]).rows

    if completed != length(ids) do
      assert System.monotonic_time(:millisecond) < deadline, "work failed to drain"
      Process.sleep(10)
      wait_for_completion(ids, deadline)
    end
  end

  defp utc({mega, seconds, micros}),
    do: DateTime.from_unix!((mega * 1_000_000 + seconds) * 1_000_000 + micros, :microsecond)

  defp ms(later, earlier), do: DateTime.diff(later, earlier, :microsecond) / 1000

  defp summary([first | _] = samples) do
    for key <- Map.keys(first.ms), into: %{} do
      values = Enum.sort(Enum.map(samples, & &1.ms[key]))
      {key, %{median: Enum.at(values, div(length(values), 2)), worst: List.last(values)}}
    end
  end
end

NotificationAdmission.run()
