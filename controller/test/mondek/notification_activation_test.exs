# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationActivationTest do
  use Mondek.DataCase, async: false
  import Phoenix.ConnTest
  import Plug.Conn
  import ExUnit.CaptureLog
  alias Mondek.{NotificationActivation, NotificationDestinations, NotificationWorker}

  @endpoint MondekWeb.Endpoint
  @moduletag :tmp_dir
  @keys [
    :notification_generation,
    :notification_adapter,
    :notification_destinations,
    :smtp,
    :webhook
  ]
  @mail %{
    "id" => "mail",
    "label" => "Inbox",
    "type" => "smtp",
    "host" => "relay",
    "to" => "ops@example.invalid",
    "from" => "monitor@example.invalid"
  }
  @hook %{
    "id" => "pager",
    "label" => "Pager",
    "type" => "webhook",
    "url" => "https://example.invalid/hooks/private-path",
    "headers" => %{"Authorization" => "private-credential"}
  }

  setup do
    original = Map.new(@keys, &{&1, Application.fetch_env(:mondek, &1)})

    [[generation, revision, routing, owners]] =
      Repo.query!(
        "SELECT generation,file_revision,routing,mailboxes FROM notification_activation"
      ).rows

    on_exit(fn ->
      Repo.query!(
        "UPDATE notification_activation SET generation=$1,file_revision=$2,routing=$3,mailboxes=$4",
        [generation, revision, routing, owners]
      )

      for {key, value} <- original do
        case value do
          :error -> Application.delete_env(:mondek, key)
          {:ok, x} -> Application.put_env(:mondek, key, x)
        end
      end
    end)

    Repo.query!(
      "UPDATE notification_activation SET file_revision=NULL,routing='{}',mailboxes='{}'"
    )

    Application.put_env(:mondek, :notification_generation, {generation, nil})
    Application.delete_env(:mondek, :notification_destinations)
    :ok
  end

  defp configure(dir, revision, active \\ "mail", entries \\ [@mail, @hook]) do
    path = Path.join(dir, "notifications.json")
    on_exit(fn -> File.rm(path) end)

    File.write!(
      path,
      Jason.encode!(%{revision: revision, active: [active], destinations: entries})
    )

    File.chmod!(path, 0o600)
    config = NotificationDestinations.load!(path)
    selected = config.destinations[active]
    Application.put_env(:mondek, :notification_destinations, config)
    Application.put_env(:mondek, :notification_adapter, selected.type)
    Application.put_env(:mondek, :smtp, config.smtp[selected[:to]])
    Application.put_env(:mondek, :webhook, config.webhook)
  end

  defp restart do
    assert :ignore = NotificationActivation.start_link([])
    assert NotificationActivation.current?()
    Application.fetch_env!(:mondek, :notification_generation)
  end

  test "health fails within the Compose timeout when PostgreSQL cannot answer" do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)

    pool =
      start_supervised!(
        {Repo,
         name: nil,
         hostname: "127.0.0.1",
         port: port,
         pool_size: 1,
         pool: DBConnection.ConnectionPool}
      )

    {:ok, client} = :gen_tcp.accept(socket, 2000)
    previous = Repo.put_dynamic_repo(pool)

    try do
      started = System.monotonic_time(:millisecond)
      assert json_response(get(build_conn(), "/health"), 503)["error"]["code"] == "unavailable"
      assert System.monotonic_time(:millisecond) - started < 2500
    after
      Repo.put_dynamic_repo(previous)
      # Release the stalled PostgreSQL handshake before waiting for pool shutdown.
      capture_log(fn ->
        :gen_tcp.close(socket)
        :gen_tcp.close(client)
        stop_supervised!(Repo)
      end)
    end
  end

  test "health waits for a briefly occupied pool" do
    pool = start_supervised!({Repo, name: nil, pool_size: 1, pool: DBConnection.ConnectionPool})
    previous = Repo.put_dynamic_repo(pool)

    try do
      probe =
        Repo.checkout(fn ->
          task = health_probe(pool)
          assert Task.yield(task, 100) == nil
          task
        end)

      assert json_response(Task.await(probe, 2000), 200)["status"] == "ok"
    after
      Repo.put_dynamic_repo(previous)
    end
  end

  test "blocked health checks each have one deadline even with other connections available" do
    pool = start_supervised!({Repo, name: nil, pool_size: 4, pool: DBConnection.ConnectionPool})

    capture_log(fn ->
      Repo.transaction(fn ->
        Repo.query!("LOCK TABLE notification_activation IN ACCESS EXCLUSIVE MODE")

        for _ <- 1..3 do
          probe = health_probe(pool)
          assert json_response(Task.await(probe, 2000), 503)["error"]["code"] == "unavailable"
        end
      end)
    end)

    assert json_response(Task.await(health_probe(pool), 2000), 200)
  end

  defp health_probe(pool) do
    Task.async(fn ->
      Repo.put_dynamic_repo(pool)
      get(build_conn(), "/health")
    end)
  end

  test "legacy mode activates on every restart, including pause and SMTP edits" do
    connect()

    for {adapter, n} <- Enum.with_index([:smtp, :off, :smtp], 1) do
      Application.put_env(:mondek, :notification_adapter, adapter)

      Application.put_env(:mondek, :smtp,
        to: "dest#{n}@example.invalid",
        from: "monitor@example.invalid"
      )

      assert {_, nil} = restart()
      assert disposition(ingest(measurement("OK", n))) == "current"
    end
  end

  test "routing revisions fence rollback but ignore credentials, labels and delivery pause", %{
    tmp_dir: dir
  } do
    configure(dir, 4)
    {first, 4} = restart()
    renamed = %{@mail | "label" => "Renamed"}
    rotated = put_in(@hook, ["headers", "Authorization"], "rotated")
    configure(dir, 4, "mail", [rotated, renamed])
    {second, 4} = restart()
    assert second > first
    Application.put_env(:mondek, :notification_adapter, :off)
    {_, 4} = restart()
    configure(dir, 4)
    {_, 4} = restart()
    [[stored]] = Repo.query!("SELECT to_jsonb(a)::text FROM notification_activation a").rows

    for secret <- [
          "private-path",
          "private-credential",
          "rotated",
          "ops@example.invalid",
          "Inbox"
        ],
        do: refute(stored =~ secret)

    for {revision, active, entries} <- [
          {3, "mail", [@mail, @hook]},
          {4, "pager", [@mail, @hook]},
          {4, "mail", [@mail, %{@hook | "url" => "https://example.invalid/new"}]}
        ] do
      configure(dir, revision, active, entries)
      assert {:error, reason} = NotificationActivation.activate()
      assert reason =~ "revision"
      assert NotificationActivation.current?()
    end

    configure(dir, 5, "pager")
    {_, 5} = restart()
    configure(dir, 6)
    {_, 6} = restart()
    configure(dir, 5, "pager")
    assert {:error, _} = NotificationActivation.activate()
    assert NotificationActivation.current?()
  end

  test "missing or invalid file fails closed but pause keeps ingesting with last accepted routing",
       %{tmp_dir: dir} do
    configure(dir, 2)
    restart()
    connect()
    Application.delete_env(:mondek, :notification_destinations)
    assert {:error, _} = NotificationActivation.activate()
    Application.put_env(:mondek, :notification_adapter, :off)
    assert capture_log(fn -> assert {_, 2} = restart() end) =~ "paused"
    assert Application.fetch_env!(:mondek, :notification_destinations) == :invalid
    assert disposition(ingest(measurement("CRIT"))) == "current"
    assert Repo.aggregate(Occurrence, :count) == 0
    configure(dir, 2)
    restart()
    assert disposition(ingest(measurement("OK", 2))) == "current"
  end

  test "historical SMTP identity cannot be inherited by a new ID after removal", %{tmp_dir: dir} do
    configure(dir, 1)
    restart()
    connect()
    ingest(measurement("CRIT"))
    notice = Repo.one!(Occurrence)
    assert notice.payload["email"]["destination_id"] == "mail"

    for revision <- [2, 3] do
      configure(dir, revision, "new", [%{@mail | "id" => "new"}, @hook])
      assert {:error, reason} = NotificationActivation.activate()
      assert reason =~ "destination mail"

      if revision == 2 do
        configure(dir, 2, "pager", [@hook])
        restart()
        assert Repo.one!(Oban.Job).queue == "notification_control"
      end
    end

    configure(dir, 3, "pager")
    restart()
    assert Repo.one!(Oban.Job).queue == "notification_drain_1"
  end

  test "stale ingestion gets 503, identical retry creates exactly one delivery to the new selection",
       %{tmp_dir: dir} do
    configure(dir, 1)
    old = restart()
    connect()
    body = Jason.encode!(envelope([measurement("CRIT")]))

    post_report = fn ->
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> post("/api/v1/runner/observations", body)
    end

    configure(dir, 2, "pager")
    current = restart()
    Application.put_env(:mondek, :notification_generation, old)
    assert json_response(get(build_conn(), "/health"), 503)
    assert json_response(post_report.(), 503)["error"]["code"] == "stale_notification_config"
    refute Repo.exists?(Observation)
    refute Repo.exists?(Occurrence)
    Application.put_env(:mondek, :notification_generation, current)

    for expected <- ["current", "duplicate"] do
      assert hd(json_response(post_report.(), 200)["dispositions"])["disposition"] == expected
    end

    notice = Repo.one!(Occurrence)
    assert notice.destination == "webhook:pager"
    assert Repo.aggregate(Oban.Job, :count) == 1
    Application.put_env(:mondek, :notification_generation, old)

    assert {:error, :stale_notification_config} =
             NotificationWorker.begin_attempt(notice.id, at())

    assert {:snooze, 1} = NotificationWorker.perform(Repo.one!(Oban.Job))
    assert {:error, :stale_notification_config} = Mondek.MonitoringLoss.reconcile(at())

    assert {:snooze, 1} =
             Mondek.CorrelationProviderWorker.perform(%Oban.Job{
               args: %{"request_id" => Ecto.UUID.generate()}
             })

    assert {:snooze, 1} =
             Mondek.CorrelationGroupingWorker.perform(%Oban.Job{
               args: %{"resume_condition" => Ecto.UUID.generate()}
             })

    assert {:error, :stale_notification_config} =
             Mondek.CorrelationDelivery.begin_attempt(Ecto.UUID.generate())

    refute Repo.exists?(Attempt)
    assert is_nil(Repo.reload!(notice).transport_expires_at)
    assert Repo.one!(Mondek.CorrelationCredit).spent == 0
  end

  test "a waiting admission sees the new generation after the activation lock is released" do
    restart()
    parent = self()

    pending =
      Repo.transaction(fn ->
        Repo.query!("UPDATE notification_activation SET generation=generation+1")

        task =
          Task.async(fn ->
            send(parent, :started)
            NotificationWorker.begin_attempt(Ecto.UUID.generate(), at())
          end)

        assert_receive :started
        assert Task.yield(task, 50) == nil
        task
      end)

    assert {:ok, task} = pending
    assert Task.await(task) == {:error, :stale_notification_config}
  end

  test "a queued revision writer runs before later ingestion without fencing the controller" do
    connect()
    parent = self()
    report = measurement("CRIT")

    {:ok, {writer, reader}} =
      Repo.transaction(fn ->
        NotificationActivation.lock!()

        writer =
          Task.async(fn ->
            NotificationActivation.exclusive(fn ->
              send(parent, :writing)

              receive do
                :finish -> :revised
              after
                1500 -> raise "revision writer not released"
              end
            end)
          end)

        await_waiter("ExclusiveLock")
        reader = Task.async(fn -> ingest(report) end)
        await_waiter("ShareLock")
        {writer, reader}
      end)

    assert_receive :writing, 1000
    refute Repo.exists?(Observation)
    send(writer.pid, :finish)
    assert Task.await(writer) == {:ok, :revised}
    assert disposition(Task.await(reader)) == "current"
    assert NotificationActivation.current?()
    assert Repo.aggregate(Occurrence, :count) == 1
  end

  test "a blocked revision attempt times out and releases its place in the gate" do
    {:ok, :ok} =
      Repo.transaction(fn ->
        NotificationActivation.lock!()

        caller =
          Task.async(fn ->
            NotificationActivation.exclusive(fn -> flunk("writer bypassed shared holder") end)
          end)

        assert Task.await(caller, 3000) == {:error, :activation_timeout}
        :ok
      end)

    assert {:ok, :retry} = NotificationActivation.exclusive(fn -> :retry end)
  end

  test "the live deadline includes all statements and rolls back earlier writes" do
    capture_log(fn ->
      assert {:error, :activation_timeout} =
               NotificationActivation.exclusive(fn ->
                 Repo.query!("UPDATE notification_activation SET generation=generation+1")
                 Repo.query!("SELECT pg_sleep(1)")
                 Repo.query!("SELECT pg_sleep(1.2)")
               end)
    end)

    assert NotificationActivation.current?()
  end

  defp await_waiter(mode, attempts \\ 100) do
    [[waiting]] =
      Repo.query!(
        """
        SELECT EXISTS (SELECT FROM pg_locks WHERE locktype='advisory'
          AND database=(SELECT oid FROM pg_database WHERE datname=current_database())
          AND classid=0 AND objid=774022 AND mode=$1 AND NOT granted)
        """,
        [mode]
      ).rows

    unless waiting do
      if attempts == 0, do: flunk("No queued activation #{mode}")
      Process.sleep(5)
      await_waiter(mode, attempts - 1)
    end
  end
end
