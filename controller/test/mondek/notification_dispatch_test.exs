# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationDispatchTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    ChoiceFixture,
    NotificationDispatch,
    NotificationDispatcher,
    NotificationQualification
  }

  @moduletag :tmp_dir

  setup %{tmp_dir: dir}, do: ChoiceFixture.dispatch(dir)

  defp rows(sql), do: Repo.query!(sql).rows
  defp run(c), do: Task.async(fn -> NotificationDispatch.run(c.id, c.source) end)
  defp outcome, do: rows("SELECT outcome,result FROM notification_selections")
  defp await_outcome(n \\ 100)
  defp await_outcome(0), do: flunk("No decision")

  defp await_outcome(n) do
    case outcome() do
      [[nil, _]] ->
        Process.sleep(10)
        await_outcome(n - 1)

      rows ->
        rows
    end
  end

  test "one committed start precedes one bounded HTTP call, then staging wakes", c do
    parent = self()

    workers =
      for _ <- 1..4 do
        Task.async(fn ->
          result = NotificationDispatch.run(c.id, c.source)
          send(parent, :finished)
          result
        end)
      end

    assert_receive {:request, pid, request, [key]}, 1000
    assert request["request_id"] == key
    assert request["purpose"] == "notification"
    assert request["facts"] == %{"health" => "CRIT"}

    # Losing dispatches can briefly lock the row for their own checks.
    # Isolate the outstanding HTTP call before probing its lock lifetime.
    for _ <- 1..3, do: assert_receive(:finished, 1000)

    assert [[^key, true]] =
             rows(
               "SELECT request_id::text,started_at IS NOT NULL FROM notification_selections FOR UPDATE NOWAIT"
             )

    send(pid, {:reply, 1})
    Task.await_many(workers)
    assert [["silent", "urgent"]] = outcome()
    refute_receive {:request, _, _, _}
    assert {:ok, [_]} = NotificationQualification.stage(c.event)
    assert [[true]] = rows("SELECT staging_version>1 FROM notification_decision_work")
  end

  for reply <- [:abstain, :invalid, :outage, :oversized] do
    test "immediate fallback for #{reply}", c do
      task = run(c)
      assert_receive {:request, pid, _, _}, 1000
      send(pid, unquote(reply))
      Task.await(task)
      assert [["fallback", reason]] = outcome()
      assert reason in ~w(abstained invalid_reply unavailable)
      assert {:ok, [_, _]} = NotificationQualification.stage(c.event)
    end
  end

  test "permission change fences a reply", c do
    task = run(c)
    assert_receive {:request, pid, _, _}, 1000
    NotificationDispatch.publish(c.source, %{c.config | controls: 2})
    send(pid, {:reply, 1})
    Task.await(task)
    assert [["fallback", _]] = outcome()
  end

  test "missing permission prevents disclosure", c do
    NotificationDispatch.publish(c.source, Map.delete(c.config, :permissions))
    Task.await(run(c))
    assert [["fallback", _]] = outcome()
    refute_receive {:request, _, _, _}
  end

  test "a crash after acceptance never replays and independent recovery settles overdue work",
       c do
    task = run(c)
    assert_receive {:request, _, _, _}, 1000
    Task.shutdown(task, :brutal_kill)
    Task.await(run(c))
    assert [[nil, nil]] = outcome()
    rows("UPDATE notification_selections SET deadline=clock_timestamp()")
    start_supervised!({NotificationDispatcher, source: c.source})
    assert [["fallback", "timeout"]] = await_outcome()
    refute_receive {:request, _, _, _}
  end

  test "one started call, one queued and one rejected while the provider stalls", c do
    ChoiceFixture.additional(2)
    start_supervised!({NotificationDispatcher, source: c.source, active: 1, waiting: 1})
    assert_receive {:request, pid, _, _}, 1000
    refute_receive {:request, _, _, _}, 100

    assert [[1, 1, 1]] =
             rows(
               "SELECT count(started_at),count(*) FILTER(WHERE outcome IS NULL AND started_at IS NULL),count(*) FILTER(WHERE result='saturated') FROM notification_selections"
             )

    rows("UPDATE notification_selections SET deadline=clock_timestamp() WHERE outcome IS NULL")
    wait_for(2)
    send(pid, {:reply, 1})
    refute_receive {:request, _, _, _}
    assert [[3]] = rows("SELECT count(*) FROM notification_selections WHERE outcome='fallback'")
  end

  defp wait_for(n, tries \\ 100)
  defp wait_for(_, 0), do: flunk("No timeout")

  defp wait_for(n, tries) do
    unless rows("SELECT count(*) FROM notification_selections WHERE result='timeout'") == [[n]] do
      Process.sleep(10)
      wait_for(n, tries - 1)
    end
  end

  test "deadline workers drain more than one page without dispatching expired calls" do
    ChoiceFixture.additional(40)
    rows("UPDATE notification_selections SET deadline=clock_timestamp()")
    start_supervised!({NotificationDispatcher.Lane, {:deadline, nil, 8, 0}})
    wait_for(41, 500)

    assert [[41, 0]] =
             rows(
               "SELECT count(*),count(started_at) FROM notification_selections WHERE outcome='fallback'"
             )

    refute_receive {:request, _, _, _}
  end

  test "a staging job after withdrawal keeps ordinary delivery", c do
    expected = NotificationDispatch.revision(c.source)
    NotificationDispatch.publish(c.source, nil)

    assert [{:ok, rows}] =
             ChoiceFixture.additional(1, &NotificationDispatch.stage(&1, c.source, expected))

    assert Enum.any?(rows, &(&1.destination == "webhook:a"))
    assert [[1]] = rows("SELECT count(*) FROM notification_selections")
  end

  test "a replacement cannot receive a queued reservation from an earlier publication", c do
    expected = NotificationDispatch.revision(c.source)

    assert [{:ok, [_]}] =
             ChoiceFixture.additional(1, &NotificationDispatch.stage(&1, c.source, expected))

    [[id, ^expected]] =
      rows(
        "SELECT id,provider_revision FROM notification_selections WHERE provider_revision IS NOT NULL"
      )

    NotificationDispatch.publish(c.source, c.config)
    NotificationDispatch.run(id, c.source)

    assert [["fallback", nil]] =
             rows("SELECT outcome,started_at FROM notification_selections WHERE id=#{id}")

    refute_receive {:request, _, _, _}
  end

  test "startup without a source releases pending choices", _ do
    start_supervised!({NotificationDispatcher, source: nil})
    assert [["fallback", "removed"]] = await_outcome()
    refute_receive {:request, _, _, _}
  end

  test "removal releases an in-flight call without waiting for a reply", c do
    start_supervised!({NotificationDispatcher, source: c.source})
    assert_receive {:request, pid, _, _}, 1000
    NotificationDispatch.publish(c.source, nil)
    assert [["fallback", "removed"]] = await_outcome()
    send(pid, {:reply, 1})
  end

  test "a reply cannot win at the deadline even without the deadline scanner", c do
    task = run(c)
    assert_receive {:request, pid, _, _}, 1000
    rows("UPDATE notification_selections SET deadline=clock_timestamp()")
    send(pid, {:reply, 1})
    Task.await(task)
    assert [["fallback", "timeout"]] = outcome()
  end

  test "replacing the private provider invalidates outstanding calls", c do
    start_supervised!({NotificationDispatcher, source: c.source})
    assert_receive {:request, pid, _, _}, 1000
    NotificationDispatch.publish(c.source, %{c.config | bearer_token: "changed"})
    assert [["fallback", "removed"]] = await_outcome()
    send(pid, {:reply, 1})
    refute_receive {:request, _, _, _}
  end

  test "the committed defer uses the exact absolute end shown to the provider", c do
    task = run(c)
    assert_receive {:request, pid, body, _}, 1000
    [_, _, %{"omit" => [%{"until" => until_at}]}] = body["outcomes"]
    send(pid, {:reply, 2})
    Task.await(task)
    assert [["later", "urgent"]] = outcome()
    assert [[ceiling]] = rows("SELECT ceiling FROM notification_choice_scopes")
    assert DateTime.to_iso8601(ceiling) == until_at
    assert [[^ceiling]] = rows("SELECT due_at FROM notification_omissions")
    rows("UPDATE notification_omissions SET due_at=clock_timestamp()")
    start_supervised!({NotificationDispatcher, source: nil})

    assert Enum.any?(1..100, fn _ ->
             Process.sleep(10)
             rows("SELECT state FROM notification_omissions") == [["expired"]]
           end)

    assert {:ok, [page, _]} = NotificationQualification.stage(c.event)
    assert page.destination == "webhook:a"
    refute_receive {:request, _, _, _}
  end

  test "a hold arriving during I/O invalidates a proposed deferral", c do
    task = run(c)
    assert_receive {:request, pid, _, _}, 1000
    i = Repo.one!(Incident)

    assert {:ok, _} =
             Monitoring.acknowledge(
               i.id,
               %{
                 "mode" => "until_incident_ends",
                 "revision" => i.acknowledgement_revision,
                 "attention_revision" => i.attention_revision
               },
               "Checking",
               at()
             )

    send(pid, {:reply, 2})
    Task.await(task)
    assert [["fallback", _]] = outcome()
    assert [] = rows("SELECT id FROM notification_omissions")
    assert {:ok, []} = NotificationQualification.stage(c.event)
  end

  test "a staging wake with an already elapsed rule budget never calls the provider", c do
    rows("UPDATE notification_selections SET deadline=clock_timestamp()")
    start_supervised!({NotificationDispatcher, source: c.source})
    assert [["fallback", "timeout"]] = await_outcome()
    refute_receive {:request, _, _, _}
  end

  test "an eligible event that has recovered cannot be disclosed", c do
    now = DateTime.add(at(), 1)
    time = Monitoring.iso(now)

    r =
      measurement("OK", 2, %{"evaluated_at" => time, "started_at" => time})
      |> put_in(["results", Access.at(0), "source_at"], time)

    assert disposition(ingest(r, now)) == "current"
    Task.await(run(c))
    assert [["fallback", _]] = outcome()
    assert {:ok, []} = NotificationQualification.stage(c.event)
    refute_receive {:request, _, _, _}
  end

  test "revocation after start commit prevents a request write", c do
    key = make_ref()
    :ok = :telemetry.attach(key, [:mondek, :repo, :query], &__MODULE__.pause_start/4, self())
    on_exit(fn -> :telemetry.detach(key) end)
    task = run(c)
    assert_receive {:started, pid}, 1000
    assert [[true]] = rows("SELECT started_at IS NOT NULL FROM notification_selections")
    NotificationDispatch.publish(c.source, nil)
    send(pid, :continue)
    Task.await(task)
    refute_receive {:request, _, _, _}
    assert [["fallback", _]] = outcome()
  end

  def pause_start(_, _, %{query: query}, owner) do
    cond do
      String.contains?(query, "SET provider_revision=") ->
        Process.put(:starting, true)

      query == "commit" and Process.delete(:starting) == true ->
        send(owner, {:started, self()})

        receive do
          :continue -> :ok
        after
          1500 -> :ok
        end

      true ->
        :ok
    end
  end

  test "a refused loopback connection releases the frozen fallback", c do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    NotificationDispatch.publish(c.source, %{c.config | url: "http://127.0.0.1:#{port}/choose"})
    Task.await(run(c))
    assert [["fallback", "unavailable"]] = outcome()
  end

  test "an early deadline scan leaves the choice pending even on a direct expiry attempt", c do
    assert {:ok, :stale} = NotificationDispatch.release(c.id, "timeout", :due)

    assert {:error, :not_due} =
             Repo.transaction(fn -> Mondek.NotificationSelection.expire!(c.id) end)

    assert [[nil, nil]] = outcome()
    assert [] = rows("SELECT * FROM notification_choice_sends")
  end

  test "an expired stalled call restores baseline during exclusive activation", c do
    task = run(c)
    assert_receive {:request, pid, _, _}, 1000
    rows("UPDATE notification_selections SET deadline=clock_timestamp()")
    assert {:ok, :stale} = NotificationDispatch.release(c.id, "unavailable", Ecto.UUID.generate())
    assert [[nil, nil]] = outcome()

    assert {:ok, :verified} =
             Mondek.NotificationActivation.exclusive(fn ->
               send(pid, :outage)
               assert [["fallback", "timeout"]] = await_outcome()
               :verified
             end)

    Task.await(task)
  end

  test "a provider reply racing the deadline worker commits one fallback and one wake", c do
    task = run(c)
    assert_receive {:request, pid, _, _}, 1000
    [[before]] = rows("SELECT staging_version FROM notification_decision_work")
    rows("UPDATE notification_selections SET deadline=clock_timestamp()")
    timeout = Task.async(fn -> NotificationDispatch.release(c.id, "timeout", :due) end)
    send(pid, {:reply, 1})
    Task.await_many([timeout, task])
    assert [["fallback", "timeout"]] = outcome()
    assert [[1]] = rows("SELECT count(*) FROM notification_choice_sends")
    assert [[before + 1]] == rows("SELECT staging_version FROM notification_decision_work")
  end
end
