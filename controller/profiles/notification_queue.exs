# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# MIX_ENV=test PGPORT=55433 mix run --no-start profiles/notification_queue.exs
# Measure queue contention only. No real notifications or external endpoints.
defmodule NotificationQueueProbe do
  use Oban.Worker, queue: :notifications
  alias Mondek.Repo

  def init(delay), do: delay

  def call(conn, delay) do
    Process.sleep(delay)
    Plug.Conn.send_resp(conn, 204, "")
  end

  defp receiver(delay) do
    {:ok, pid} = Bandit.start_link(plug: {__MODULE__, delay}, ip: {127, 0, 0, 1}, port: 0)
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    {pid, port}
  end

  @impl true
  def perform(job) do
    started = DateTime.utc_now()
    url = ~c"http://127.0.0.1:#{job.args["port"]}/"

    {:ok, {{_, 204, _}, _, _}} =
      :httpc.request(:get, {url, []}, [timeout: 30_000, autoredirect: false], [])

    send(__MODULE__, {:sample, job, started, DateTime.utc_now()})
    :ok
  end

  def run do
    :test = Mix.env()
    slots = System.get_env("SLOW_SLOTS", "4") |> String.to_integer()
    true = slots in 2..4
    cap = System.get_env("FAIR_CAP", "0") |> String.to_integer()
    true = cap == 0 or (slots == 4 and cap in [2, 3])
    fast_queue = if slots == 4, do: :notifications, else: :healthy

    queues =
      if slots == 4, do: [notifications: 4], else: [notifications: slots, healthy: 4 - slots]

    Logger.configure(level: :warning)
    Process.register(self(), __MODULE__)
    nil = Process.whereis(Repo)
    {:ok, _} = Application.ensure_all_started(:oban)
    {:ok, _} = Application.ensure_all_started(:bandit)
    {:ok, _} = Application.ensure_all_started(:inets)
    :ok = :httpc.set_options(max_sessions: 8)
    {slow_pid, slow} = receiver(10_000)
    {fast_pid, fast} = receiver(0)
    database = "mondek_queue_" <> String.replace(Ecto.UUID.generate(), "-", "")

    config =
      Repo.config()
      |> Keyword.delete(:url)
      |> Keyword.put(:database, database)
      |> Keyword.put(:pool, DBConnection.ConnectionPool)

    Application.put_env(:mondek, Repo, config)
    :ok = Repo.__adapter__().storage_up(config)

    try do
      Ecto.Migrator.with_repo(
        Repo,
        fn _ ->
          Ecto.Migrator.run(Repo, :up, all: true, log: false)
          # Cold start with a backlog and a simulated abandoned execution.
          for n <- 1..40, do: insert("slow-#{n}", slow, :notifications)
          insert("healthy", fast, fast_queue)
          abandoned = insert("abandoned", fast, fast_queue)

          Repo.query!(
            "UPDATE oban_jobs SET state='executing',attempt=1,attempted_at=now()-interval '3 minutes' WHERE id=$1",
            [abandoned.id]
          )

          if cap > 0, do: park_backlog(cap)

          opts = [
            repo: Repo,
            queues: queues,
            plugins: [{Oban.Lifeline, rescue_after: 120_000}]
          ]

          {:ok, pid} = Oban.start_link(opts)

          try do
            results =
              for _ <- 1..42 do
                result = sample()
                if cap > 0 and String.starts_with?(result.label, "slow-"), do: release_one()
                result
              end

            true = length(Enum.uniq_by(results, & &1.label)) == 42
            true = Enum.any?(results, &(&1.label == "abandoned" and &1.attempt == 2))
            Oban.insert!(new(%{"label" => "idle", "port" => fast}, queue: fast_queue))
            IO.puts(Jason.encode!(results ++ [sample()]))
          after
            Supervisor.stop(pid)
          end
        end,
        pool_size: 10
      )
    after
      :ok = Repo.__adapter__().storage_down(config)
      Supervisor.stop(slow_pid)
      Supervisor.stop(fast_pid)
    end
  end

  # Optimistic shared-cap prototype for this fixed workload. Only the slow
  # receiver has a backlog. Admit its next job as each HTTP call completes.
  # Production would also need durable fair selection and abandoned-slot repair.
  defp park_backlog(cap) do
    Repo.query!(
      """
      UPDATE oban_jobs SET state='scheduled', scheduled_at=now()+interval '1 day'
      WHERE id IN (SELECT id FROM oban_jobs WHERE args->>'label' LIKE 'slow-%' ORDER BY id OFFSET $1)
      """,
      [cap]
    )
  end

  defp release_one do
    result =
      Repo.query!("""
      UPDATE oban_jobs SET state='available', scheduled_at=now()
      WHERE id=(SELECT id FROM oban_jobs WHERE state='scheduled' ORDER BY id LIMIT 1)
      """)

    if result.num_rows == 1,
      do: Oban.Notifier.notify(Oban, :insert, %{"queue" => "notifications"})
  end

  defp insert(label, port, queue) do
    Repo.insert!(new(%{"label" => label, "port" => port}, queue: queue))
  end

  defp sample do
    receive do
      {:sample, job, started, finished} ->
        %{
          label: job.args["label"],
          attempt: job.attempt,
          queued_ms: DateTime.diff(job.attempted_at, job.inserted_at, :millisecond),
          start_ms: DateTime.diff(started, job.attempted_at, :millisecond),
          receiver_ms: DateTime.diff(finished, started, :millisecond)
        }
    after
      75_000 -> raise "missing probe sample"
    end
  end
end

NotificationQueueProbe.run()
