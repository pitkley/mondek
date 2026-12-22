# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# MIX_ENV=test PGPORT=55433 mix run --no-start profiles/notification_overlap.exs
# Two real Oban instances on one host. Only the loopback sink receives traffic.
defmodule NotificationOverlap do
  import ExUnit.Assertions

  alias Mondek.{
    Attempt,
    Fixtures,
    Incident,
    NotificationActivation,
    NotificationWorker,
    Occurrence,
    Repo
  }

  def init(owner), do: owner

  def call(conn, owner) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    %{"occurrence_id" => id} = Jason.decode!(body)
    send(owner, {:received, id})
    Plug.Conn.send_resp(conn, 204, "")
  end

  def run do
    :test = Mix.env()
    nil = System.get_env("DATABASE_URL")
    nil = Process.whereis(Repo)
    Logger.configure(level: :warning)
    for app <- [:ecto_sql, :postgrex, :bandit], do: {:ok, _} = Application.ensure_all_started(app)
    {:ok, sink} = Bandit.start_link(plug: {__MODULE__, self()}, ip: {127, 0, 0, 1}, port: 0)
    {:ok, {_, port}} = ThousandIsland.listener_info(sink)
    database = "mondek_overlap_" <> String.replace(Ecto.UUID.generate(), "-", "")
    config = configure(database, port)
    :ok = Repo.__adapter__().storage_up(config)

    try do
      {:ok, _, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          Ecto.Migrator.run(Repo, :up, all: true, log: false)
          Fixtures.seed_source_checks()
        end)

      {:ok, _} = Application.ensure_all_started(:mondek)
      assert %{paused: false} = Oban.check_queue(queue: :notifications)
      assert NotificationActivation.current?()

      {output, status} =
        System.cmd(
          "mix",
          [
            "run",
            "--no-start",
            "--no-compile",
            __ENV__.file,
            "replacement",
            database,
            to_string(port)
          ],
          stderr_to_stdout: true
        )

      assert status == 0, output
      refute NotificationActivation.current?()
      assert [%{paused: true}, %{paused: true}] = Enum.to_list(Oban.check_all_queues())

      ids =
        for _ <- 1..20 do
          assert_receive {:received, id}, 1000
          id
        end

      assert length(Enum.uniq(ids)) == 20
      refute_received {:received, _}
      assert Repo.aggregate(Attempt, :count) == 20
      IO.puts(output)
    after
      Application.stop(:mondek)
      Supervisor.stop(sink)
      :ok = Repo.__adapter__().storage_down(config)
    end
  end

  defp configure(database, port) do
    config =
      Repo.config()
      |> Keyword.delete(:url)
      |> Keyword.merge(database: database, pool: DBConnection.ConnectionPool)

    Application.put_env(:mondek, Repo, config)

    Application.put_env(:mondek, Oban,
      repo: Repo,
      queues: [notifications: 4, notification_control: 1],
      plugins: false
    )

    Application.delete_env(:mondek, :notification_destinations)
    Application.delete_env(:mondek, :webhook)
    Application.put_env(:mondek, :notification_adapter, :webhook)
    Application.put_env(:mondek, :webhook_url, "http://127.0.0.1:#{port}/healthy")
    config
  end

  def replacement("mondek_overlap_" <> _ = database, port) do
    :test = Mix.env()
    nil = System.get_env("DATABASE_URL")
    Logger.configure(level: :warning)
    configure(database, port)
    {:ok, _} = Application.ensure_all_started(:mondek)
    assert NotificationActivation.current?()
    now = Mondek.NotificationScheduler.now()

    jobs =
      for _ <- 1..20 do
        {:ok, %{"id" => assignment}} =
          Fixtures.create_source_fixture("probe", "Probe", %{"path" => "/"})

        incident =
          Repo.insert!(%Incident{
            assignment_id: assignment,
            health: "CRIT",
            opened_at: now,
            opening_generation: 1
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
        NotificationWorker.new(%{"occurrence_id" => id, "delivery_channel" => "webhook"})
      end

    start = System.monotonic_time(:millisecond)
    Oban.insert_all(jobs)
    elapsed = await_delivery(start)
    assert %{paused: false} = Oban.check_queue(queue: :notifications)
    assert Enum.all?(Repo.all(Oban.Job), &(Map.get(&1.meta, "snoozed", 0) == 0))

    IO.puts(
      "20 loopback deliveries completed in #{elapsed} ms with the old controller still running"
    )
  end

  defp await_delivery(start) do
    elapsed = System.monotonic_time(:millisecond) - start
    assert elapsed < 3000

    if Enum.count(Repo.all(Occurrence), &(&1.status == "delivered")) == 20 do
      elapsed
    else
      Process.sleep(10)
      await_delivery(start)
    end
  end
end

case System.argv() do
  [] -> NotificationOverlap.run()
  ["replacement", db, port] -> NotificationOverlap.replacement(db, String.to_integer(port))
end
