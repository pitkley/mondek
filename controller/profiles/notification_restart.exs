# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# MIX_ENV=test PGPORT=55433 mix run --no-start profiles/notification_restart.exs
# Two controller runtimes on one temporary database. Oban stays in manual
# test mode. This profile never sends notifications.
defmodule NotificationRestart do
  import ExUnit.Assertions
  alias Mondek.{Fixtures, NotificationActivation, Occurrence, Repo}

  def run do
    :test = Mix.env()
    Logger.configure(level: :warning)
    nil = Process.whereis(Repo)
    nil = System.get_env("DATABASE_URL")
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:postgrex)
    database = "mondek_restart_" <> String.replace(Ecto.UUID.generate(), "-", "")
    path = Path.join(System.tmp_dir!(), database <> ".json")
    config = Repo.config() |> Keyword.delete(:url) |> Keyword.put(:database, database)
    Application.put_env(:mondek, Repo, config)
    :ok = Repo.__adapter__().storage_up(config)

    try do
      Ecto.Migrator.with_repo(Repo, fn _ ->
        Ecto.Migrator.run(Repo, :up, all: true, log: false)
      end)

      write(path, 1, "a")
      initial = Mondek.NotificationDestinations.load!(path)
      Application.put_env(:mondek, :notification_adapter, :webhook)
      Application.put_env(:mondek, :notification_destinations, initial)
      Application.put_env(:mondek, :webhook, initial.webhook)
      {:ok, _} = Application.ensure_all_started(:mondek)
      Fixtures.seed_source_checks()
      {:ok, _} = Fixtures.connect()
      report = Fixtures.measurement("CRIT")
      assert NotificationActivation.current?()

      write(path, 2, "b")
      # A valid higher revision must not fence this runtime if the new
      # endpoint fails to bind.
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)

      try do
        {failure, status} =
          launch(
            database,
            path,
            """
            config = Application.fetch_env!(:mondek, MondekWeb.Endpoint)
            Application.put_env(:mondek, MondekWeb.Endpoint, Keyword.merge(config, server: true, http: [ip: {127,0,0,1}, port: #{port}]))
            {:ok, _} = Application.ensure_all_started(:mondek)
            """,
            [],
            ["--no-start"]
          )

        assert status != 0 and (failure =~ "eaddrinuse" or failure =~ "already in use"), failure
        assert NotificationActivation.current?()
      after
        :gen_tcp.close(socket)
      end

      boot(database, path, "true = Mondek.NotificationActivation.current?()")
      refute NotificationActivation.current?()
      assert {:error, :stale_notification_config} = Fixtures.ingest(report)
      refute Repo.exists?(Occurrence)

      write(path, 2, "b")

      boot(
        database,
        path,
        """
        report = Jason.decode!(System.fetch_env!("PROBE_REPORT"))
        {:ok, %{"dispositions" => [%{"disposition" => "current"}]}} = Mondek.Fixtures.ingest(report)
        """,
        [{"PROBE_REPORT", Jason.encode!(report)}]
      )

      notice = Repo.one!(Occurrence)
      assert notice.incident_id && notice.payload["observation_id"] == report["id"]
      assert notice.destination == "webhook:b"
      assert Repo.one!(Oban.Job).queue == "notifications"

      boot(database, path, "true = Mondek.NotificationActivation.current?()", [
        {"MONDEK_NOTIFICATION_ADAPTER", "off"}
      ])

      assert Repo.one!(Oban.Job).queue == "notification_control"
      write(path, 1, "a")
      {message, status} = launch(database, path, ":ok", [])
      assert status != 0 and message =~ "older than"
      write(path, 3, "a")
      boot(database, path, ":ok")
      assert Repo.one!(Oban.Job).queue == "notification_drain_1"
      assert Repo.reload!(notice) == notice
      refute Repo.exists?(Mondek.Attempt)
      qualify_fanout(database, path)
      assert Repo.reload!(notice) == notice

      IO.puts(
        "Notification restart passed: overlap, retry, pause, stale revision, rollback and queue handover"
      )
    after
      Application.stop(:mondek)
      File.rm(path)
      :ok = Repo.__adapter__().storage_down(config)
    end
  end

  # Production parsing still refuses two active destinations. Only this
  # isolated child process can install the qualification configuration.
  defp qualify_fanout(database, path) do
    report =
      Fixtures.measurement("CRIT", 1, %{"assignment_id" => "10000000-0000-4000-8000-000000000002"})
      |> put_in(["results", Access.at(0), "key"], "readiness")

    write(path, 4, ~w(a b))
    {_, status} = launch(database, path, ":ok", [])
    assert status != 0

    code = """
    file = Mondek.NotificationDestinations.load!(System.fetch_env!("PROBE_PATH"),nil,:qualification)
    Application.put_env(:mondek,:notification_destinations,file)
    Application.put_env(:mondek,:webhook,file.webhook)
    {:ok,_} = Application.ensure_all_started(:mondek)
    """

    extra = [
      {"MONDEK_NOTIFICATION_CONFIG_FILE", nil},
      {"MONDEK_NOTIFICATION_ADAPTER", "webhook"},
      {"PROBE_PATH", path},
      {"PROBE_REPORT", Jason.encode!(report)}
    ]

    {output, status} = launch(database, path, code, extra, ["--no-start"])
    assert status == 0, output
    assert {:error, :stale_notification_config} = Fixtures.ingest(report)

    retry = """
    report = Jason.decode!(System.fetch_env!("PROBE_REPORT"))
    {:ok,%{"dispositions" => [%{"disposition" => status}]}} = Mondek.Fixtures.ingest(report)
    true = status in ["current","duplicate"]
    """

    {output, status} = launch(database, path, code <> retry, extra, ["--no-start"])
    assert status == 0, output

    [[id]] =
      Repo.query!("SELECT id::text FROM notification_events WHERE replay_key=$1", [report["id"]]).rows

    before = Mondek.NotificationEvent.details(id)
    assert Enum.sort(Enum.map(before, & &1["destination_id"])) == ~w(a b)
    write(path, 5, "a")
    boot(database, path, retry, [{"PROBE_REPORT", Jason.encode!(report)}])
    assert Mondek.NotificationEvent.details(id) == before
    assert Repo.aggregate(Occurrence, :count) == 3

    assert [[0]] ==
             Repo.query!(
               "SELECT count(*) FROM occurrences WHERE transport_expires_at IS NOT NULL"
             ).rows
  end

  defp write(path, revision, id) do
    hooks =
      for name <- ~w(a b),
          do: %{type: "webhook", id: name, label: name, url: "https://example.invalid/" <> name}

    File.write!(
      path,
      Jason.encode!(%{active: List.wrap(id), revision: revision, destinations: hooks})
    )

    File.chmod!(path, 0o600)
  end

  defp boot(database, path, code, extra \\ []) do
    {output, status} = launch(database, path, code, extra)
    assert status == 0, output
  end

  defp launch(database, path, code, extra, flags \\ []) do
    clear =
      for {key, _} <- System.get_env(),
          String.starts_with?(key, ["MONDEK_WEBHOOK_", "MONDEK_SMTP_", "MONDEK_NOTIFICATION_"]),
          into: %{},
          do: {key, nil}

    env =
      clear
      |> Map.merge(%{
        "MONDEK_TEST_DATABASE" => database,
        "MONDEK_NOTIFICATION_CONFIG_FILE" => path,
        "MONDEK_NOTIFICATION_ADAPTER" => "file"
      })
      |> Map.merge(Map.new(extra))

    System.cmd("mix", ["run", "--no-compile"] ++ flags ++ ["-e", code],
      env: env,
      stderr_to_stdout: true
    )
  end
end

NotificationRestart.run()
