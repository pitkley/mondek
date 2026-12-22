# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# MIX_ENV=test PGPORT=55433 mix run --no-start profiles/notification_capacity.exs
Code.require_file("notification_ingestion.exs", __DIR__)

defmodule NotificationCapacity do
  use Oban.Worker, queue: :notifications
  alias Mondek.Repo

  def init(owner), do: owner

  def call(conn, owner) do
    if conn.request_path == "/stream", do: Process.sleep(150)

    if conn.request_path == "/stall" do
      send(owner, {:waiting, self()})

      receive do
        :release -> :ok
      after
        20_000 -> raise "receiver barrier timeout"
      end
    end

    Plug.Conn.send_resp(conn, 204, "")
  end

  @impl true
  def backoff(_job), do: 1

  @impl true
  def perform(%{args: %{"path" => "retry"}, attempt: 1}), do: {:error, :simulated_failure}
  def perform(%{args: %{"path" => "kill"}, attempt: 1}), do: Process.exit(self(), :kill)

  def perform(%{args: %{"poll" => true}, meta: meta}) do
    # Model the cadence and queue use of case closure checks, not their owner locks.
    Repo.query!("SELECT 1")
    if meta["snoozed"], do: :ok, else: {:snooze, 2}
  end

  def perform(job) do
    %{"port" => port, "path" => path} = job.args
    started = DateTime.utc_now()

    {:ok, {{_, 204, _}, _, _}} =
      :httpc.request(
        :get,
        {~c"http://127.0.0.1:#{port}/#{path}", [{~c"connection", ~c"close"}]},
        [timeout: 30_000],
        []
      )

    Repo.query!("SELECT 1")

    send(
      __MODULE__,
      {:done,
       %{
         id: job.id,
         attempt: job.attempt,
         queue: job.queue,
         port: port,
         path: path,
         wait_ms: DateTime.diff(job.attempted_at, job.inserted_at, :millisecond),
         start_ms: DateTime.diff(started, job.inserted_at, :millisecond),
         http_ms: DateTime.diff(DateTime.utc_now(), started, :millisecond)
       }}
    )

    :ok
  end

  def run do
    :test = Mix.env()
    Logger.configure(level: :warning)
    Process.register(self(), __MODULE__)
    nil = Process.whereis(Repo)
    for app <- [:oban, :bandit, :inets], do: {:ok, _} = Application.ensure_all_started(app)

    :ok = :httpc.set_options(max_sessions: 64)

    receivers =
      for i <- 1..16 do
        {:ok, pid} = Bandit.start_link(plug: {__MODULE__, self()}, ip: {127, 0, 0, 1}, port: 0)
        {:ok, {_, port}} = ThousandIsland.listener_info(pid)
        {String.to_atom("sink_#{i}"), port, pid}
      end

    config =
      Repo.config()
      |> Keyword.delete(:url)
      |> Keyword.merge(
        database: "mondek_load_" <> String.replace(Ecto.UUID.generate(), "-", ""),
        pool: DBConnection.ConnectionPool,
        pool_size: 12
      )

    Application.put_env(:mondek, Repo, config)
    :ok = Repo.__adapter__().storage_up(config)

    try do
      Ecto.Migrator.with_repo(
        Repo,
        fn _ ->
          Ecto.Migrator.run(Repo, :up, all: true, log: false)

          for run <- 1..3, do: stream(receivers, run)

          for run <- 1..3, mode <- [:idle, :shared, :split, :active, :draining, :overlap] do
            test(mode, receivers, run)
          end
        end,
        pool_size: 12
      )
    after
      :ok = Repo.__adapter__().storage_down(config)
      for {_, _, pid} <- receivers, do: Supervisor.stop(pid)
    end
  end

  defp stream([{q, slow, _}, {other, fast, _} | _], run) do
    {:ok, pid} =
      Oban.start_link(repo: Repo, queues: [{q, 2}, {other, 2}], plugins: [], stage_interval: 100)

    try do
      for n <- 1..40 do
        submit(q, slow, "stream")
        if n == 4, do: submit(other, fast, "retry")
        if n == 8, do: submit(other, fast, "kill")
        if rem(n, 10) == 0, do: submit(other, fast, "healthy")
        Process.sleep(35)
      end

      samples =
        for _ <- 1..46 do
          receive do
            {:done, sample} -> sample
          after
            10_000 -> raise "stream failed to drain"
          end
        end

      46 = Enum.uniq_by(samples, & &1.id) |> length()
      2 = Enum.count(samples, &(&1.attempt == 2 and &1.path in ["kill", "retry"]))
      IO.puts(Jason.encode!(%{stream: run, samples: samples}))
    after
      Supervisor.stop(pid)
    end
  end

  defp test(mode, receivers, run) do
    queues =
      case mode do
        m when m in [:idle, :shared] ->
          [notifications: 4]

        :split ->
          for {q, _, _} <- Enum.take(receivers, 3), do: {q, 2}

        _ ->
          for {q, _, _} <- receivers,
              do: {q, if(mode in [:draining, :overlap] and q == :sink_1, do: 4, else: 2)}
      end

    # Two queue supervisors sharing one 12-connection pool stress restart
    # overlap. This models doubled queue capacity, not multi-controller fencing.
    names = if mode == :overlap, do: [Oban, Overlap], else: [Oban]

    supervisors =
      for name <- names do
        {:ok, pid} =
          Oban.start_link(
            name: name,
            repo: Repo,
            queues: [control: 1] ++ queues,
            plugins: [],
            stage_interval: 100
          )

        pid
      end

    task = NotificationIngestion.start()

    try do
      Process.sleep(1000)

      stalls =
        case mode do
          :idle ->
            []

          :shared ->
            for {_, port, _} <- Enum.take(receivers, 2), _ <- 1..2, do: {:notifications, port}

          _ ->
            for {q, slots} <- queues,
                mode != :split or q != :sink_3,
                _ <- 1..(slots * length(names)),
                do: {q, elem(List.keyfind(receivers, q, 0), 1)}
        end

      for {q, port} <- stalls, do: submit(q, port, "stall")

      waiting =
        for _ <- stalls do
          receive do
            {:waiting, handler} -> handler
          after
            12_000 -> raise "failed to reach expected concurrency"
          end
        end

      {third, port, _} = Enum.at(receivers, 2)

      if stalls != [] do
        for n <- 1..64 do
          Oban.insert!(
            new(%{"poll" => true}, queue: elem(Enum.at(stalls, rem(n, length(stalls))), 0))
          )
        end

        submit(:control, port, "control")
        submit(if(mode == :shared, do: :notifications, else: third), port, "healthy")
      end

      Process.sleep(1200)
      released = DateTime.utc_now()
      Enum.each(waiting, &send(&1, :release))

      samples =
        for _ <- 1..(length(stalls) + 2), stalls != [] do
          receive do
            {:done, sample} -> sample
          after
            10_000 -> raise "missing completion"
          end
        end

      true = length(Enum.uniq_by(samples, & &1.id)) == length(samples)
      Process.sleep(3500)
      ingestion = NotificationIngestion.stop(task)

      IO.puts(
        Jason.encode!(%{
          mode: mode,
          run: run,
          peak: length(waiting),
          released: released,
          samples: samples,
          ingestion: ingestion
        })
      )

      true = ingestion.errors == 0
      [[0]] = Repo.query!("SELECT count(*) FROM oban_jobs WHERE state <> 'completed'").rows
    after
      if Process.alive?(task.pid), do: Task.shutdown(task)
      Enum.each(supervisors, &Supervisor.stop/1)
    end
  end

  defp submit(queue, port, path),
    do: Oban.insert!(new(%{"port" => port, "path" => path}, queue: queue))
end

NotificationCapacity.run()
