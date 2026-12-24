# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationFanoutTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    NotificationBehavior,
    NotificationDestinations,
    NotificationEvent,
    NotificationQueues,
    NotificationTransactions,
    ResultStream
  }

  @moduletag :tmp_dir

  test "a mixed selection freezes one event with separate identities, queues and safe preview labels",
       %{tmp_dir: dir} do
    path = Path.join(dir, "receivers.json")
    on_exit(fn -> File.rm(path) end)

    entries = [
      %{
        id: "mail",
        type: "smtp",
        label: "Operations",
        host: "relay",
        from: "from@example.invalid",
        to: "team@example.invalid"
      },
      %{
        id: "hook",
        type: "webhook",
        label: "Operations",
        url: "https://example.invalid/private-path",
        headers: %{"Authorization" => "secret-value"}
      }
    ]

    File.write!(path, Jason.encode!(%{active: ~w(mail hook), revision: 1, destinations: entries}))
    File.chmod!(path, 0o600)
    config = NotificationDestinations.load!(path)
    original = Application.fetch_env(:mondek, :notification_destinations)

    on_exit(fn ->
      case original do
        :error -> Application.delete_env(:mondek, :notification_destinations)
        {:ok, previous} -> Application.put_env(:mondek, :notification_destinations, previous)
      end
    end)

    Application.put_env(:mondek, :notification_destinations, config)
    connect()
    report = measurement("CRIT")
    assert disposition(ingest(report)) == "current"

    [[event, generation]] =
      Repo.query!("SELECT id::text,generation FROM notification_events WHERE replay_key=$1", [
        report["id"]
      ]).rows

    assert {^generation, _} = Application.fetch_env!(:mondek, :notification_generation)
    details = NotificationEvent.details(event)
    assert Enum.sort(Enum.map(details, & &1["destination_id"])) == ~w(hook mail)
    assert Enum.all?(details, &(&1["outcome"] == "created" and &1["message_version"] == 1))
    refute inspect(details) =~ ~r/private-path|secret-value|team@example/

    assert Enum.sort(Enum.map(Repo.all(Oban.Job), & &1.queue)) ==
             ~w(notification_drain_1 notifications)

    opts = NotificationQueues.oban_options(queues: [notifications: 4, notification_legacy: 2])

    assert Enum.sort(opts[:queues]) == [
             notification_collection: 2,
             notification_drain_1: 2,
             notification_immediate_1: 1,
             notification_immediate_2: 1,
             notifications: 2
           ]

    stream = Repo.get_by!(ResultStream, result_key: "capacity")
    preview = NotificationBehavior.for_result(Monitoring.stream_inspection(stream.id, at()), at())

    assert Enum.map(preview.recipients, & &1.label) == [
             "Individual result · Operations (hook)",
             "Individual result · Operations (mail)"
           ]

    Application.put_env(:mondek, :notification_destinations, %{config | active_ids: ["hook"]})
    assert {:ok, _} = ingest(report)
    assert NotificationEvent.details(event) == details
    assert Repo.aggregate(Occurrence, :count) == 2
    assert NotificationEvent.prune!(DateTime.add(at(), 90, :day), 100) == 0
  end

  test "a killed holder releases capacity and a dead waiter cannot consume it", %{tmp_dir: dir} do
    Mondek.NotificationFanout.configure(dir)
    parent = self()

    start = fn ->
      spawn_monitor(fn ->
        NotificationTransactions.transaction(fn ->
          send(parent, {:admitted, self()})

          receive do
            :release -> :ok
          end
        end)
      end)
    end

    slots = :sys.get_state(NotificationTransactions).limit

    holders =
      for _ <- 1..slots do
        {pid, _} = holder = start.()
        assert_receive {:admitted, ^pid}, 2000
        holder
      end

    {waiting, monitor} = start.()
    refute_receive {:admitted, ^waiting}, 100
    Process.exit(waiting, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^waiting, :killed}
    {next, done} = start.()
    [{first, _} | rest] = holders
    Process.exit(first, :kill)
    assert_receive {:admitted, ^next}, 2000
    send(next, :release)
    for {pid, _} <- rest, do: send(pid, :release)
    assert_receive {:DOWN, ^done, :process, ^next, :normal}, 2000
    for {pid, ref} <- rest, do: assert_receive({:DOWN, ^ref, :process, ^pid, :normal}, 2000)
  end
end
