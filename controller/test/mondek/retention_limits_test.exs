# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.RetentionLimitsTest do
  use Mondek.DataCase, async: false
  alias Mondek.Sweeper

  test "a full pass schedules catch-up while a drained pass returns to the ordinary cadence" do
    connect()
    opening = measurement("CRIT", 1)
    assert disposition(ingest(opening)) == "current"
    insert_receipts(opening, 1001, DateTime.add(Monitoring.now(), -40 * 86_400))

    assert {:noreply, {1000, 1000}} = Mondek.RetentionSweeper.handle_info(:sweep, {1000, 1000})
    assert Repo.aggregate(Observation, :count) == 2
    assert_receive :sweep, 1500
    assert {:noreply, {1000, 1000}} = Mondek.RetentionSweeper.handle_info(:sweep, {1000, 1000})
    refute_receive :sweep, 1100
    assert Repo.aggregate(Observation, :count) == 1
    assert Repo.get!(Observation, opening["id"])
  end

  test "protected oldest evidence cannot starve later eligible receipts across committed passes" do
    connect()
    opening = measurement("CRIT", 1)
    assert disposition(ingest(opening)) == "current"
    insert_receipts(opening, 5, DateTime.add(at(), 1))
    future = DateTime.add(at(), 40 * 86_400)

    for expected <- [4, 2, 1] do
      # A new process reconstructs candidates solely from committed state.
      assert {:ok, %{deleted: %{observations: deleted}, more?: more?}} =
               Task.async(fn -> Sweeper.sweep(future, 2) end) |> Task.await()

      assert Repo.aggregate(Observation, :count) == expected
      assert deleted == if(expected == 1, do: 1, else: 2)
      assert more? == (expected != 1)
      assert Repo.get!(Observation, opening["id"]).payload == opening
      assert Repo.one!(Incident).status == "open"
      assert Repo.one!(Occurrence).status == "pending"
    end

    assert {:ok, %{deleted: %{observations: 0}, more?: false}} = Sweeper.sweep(future, 2)
    assert Repo.get!(Assignment, "10000000-0000-4000-8000-000000000001").last_sequence == 1
    assert disposition(ingest(opening)) == "duplicate"
  end

  test "a stale candidate cannot delete a receipt re-admitted at a newer time" do
    connect()
    old = measurement("OK", 1)
    assert disposition(ingest(old)) == "current"
    assert disposition(ingest(measurement("OK", 2))) == "current"
    old_id = old["id"]

    Repo.update_all(from(o in Observation, where: o.id == ^old_id),
      set: [received_at: DateTime.add(at(), -8 * 86_400)]
    )

    sweep = pause_after_candidates(:age, at(), 1000)
    assert_receive :candidate_selected, 3_000
    assert {:ok, %{deleted: %{observations: 1}}} = Sweeper.sweep(at())
    assert disposition(ingest(old)) == "historical"
    send(sweep.pid, :continue_sweep)
    assert {:ok, %{deleted: %{observations: 0}}} = Task.await(sweep)
    assert Repo.get!(Observation, old_id).received_at == at()
  end

  test "receipt deletion rechecks evidence published after discovery and keeps catching up" do
    connect()
    opening = measurement("OK", 1)
    assert disposition(ingest(opening)) == "current"
    insert_receipts(opening, 2, DateTime.add(at(), -8 * 86_400))

    [first, second] =
      Repo.all(from o in Observation, where: o.id != ^opening["id"], order_by: o.id, select: o.id)

    sweep = pause_after_candidates(:age, at(), 1)
    assert_receive :candidate_selected, 3_000

    # Exercise a JSON-only evidence publication under ordinary writer ownership.
    assert {:ok, _} =
             Repo.transaction(fn ->
               Monitoring.lock_assignment(opening["assignment_id"])
               Mondek.MonitoringLoss.lock!()

               stream =
                 Repo.one!(
                   from s in Mondek.ResultStream,
                     where: s.assignment_id == ^opening["assignment_id"]
                 )

               Monitoring.change(stream, %{
                 current: Map.put(stream.current, "confirmed_observation_id", first)
               })
             end)

    send(sweep.pid, :continue_sweep)
    assert {:ok, %{deleted: %{observations: 0}, more?: true}} = Task.await(sweep)
    assert Repo.get!(Observation, first)

    assert {:ok, %{deleted: %{observations: 1}}} = Sweeper.sweep(at(), 1)
    assert Repo.get!(Observation, first)
    refute Repo.get(Observation, second)
  end

  test "a cancelled receipt chunk preserves earlier commits and the remaining work is retried" do
    connect()
    opening = measurement("CRIT", 1)
    assert disposition(ingest(opening)) == "current"
    insert_receipts(opening, 250, DateTime.add(at(), -10 * 86_400))
    insert_receipts(opening, 2, DateTime.add(at(), -8 * 86_400))

    Repo.query!("""
    CREATE FUNCTION stall_receipt_delete() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      PERFORM pg_sleep(2);
      RETURN OLD;
    END
    $$
    """)

    Repo.query!("""
    CREATE TRIGGER stall_receipt_delete BEFORE DELETE ON observations
    FOR EACH ROW WHEN (extract(day FROM OLD.started_at - OLD.received_at) < 9)
    EXECUTE FUNCTION stall_receipt_delete()
    """)

    on_exit(fn ->
      Repo.query!("DROP TRIGGER IF EXISTS stall_receipt_delete ON observations")
      Repo.query!("DROP FUNCTION IF EXISTS stall_receipt_delete()")
    end)

    assert {:error, [observations: :query_canceled]} = Sweeper.sweep(at())
    assert Repo.aggregate(Observation, :count) == 3
    assert Repo.get!(Observation, opening["id"])

    Repo.query!("DROP TRIGGER stall_receipt_delete ON observations")

    assert {:ok, %{deleted: %{observations: 2}}} =
             Task.async(fn -> Sweeper.sweep(at()) end) |> Task.await()

    assert Repo.aggregate(Observation, :count) == 1
    assert Repo.get!(Observation, opening["id"])
  end

  test "count deletion rechecks membership if a different sweep removes a newer receipt" do
    previous = Application.fetch_env!(:mondek, :retention)
    Application.put_env(:mondek, :retention, %{previous | max_observations: 2})
    on_exit(fn -> Application.put_env(:mondek, :retention, previous) end)

    connect()
    opening = measurement("OK", 1)
    assert disposition(ingest(opening)) == "current"
    insert_receipts(opening, 2, DateTime.add(at(), 1))

    [first, second] =
      Repo.all(from o in Observation, where: o.id != ^opening["id"], order_by: o.id)

    # Move the original current receipt out of the three-row scenario.
    next = measurement("OK", 2)
    assert disposition(ingest(next, DateTime.add(at(), 2))) == "current"
    Repo.delete!(Repo.get!(Observation, opening["id"]))

    sweep = pause_after_candidates(:count, at(), 1)
    assert_receive :candidate_selected, 3_000
    Repo.delete!(second)
    send(sweep.pid, :continue_sweep)

    assert {:ok, %{deleted: %{observations: 0}}} = Task.await(sweep)
    assert Repo.get!(Observation, first.id)
    assert Repo.get!(Observation, next["id"])
  end

  defp pause_after_candidates(kind, at, limit) do
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(handler, [:mondek, :repo, :query], &__MODULE__.pause_discovery/4, self())

    on_exit(fn -> :telemetry.detach(handler) end)

    Task.async(fn ->
      Process.put({__MODULE__, :pause_discovery}, "/* retention #{kind} candidates */")
      Sweeper.sweep(at, limit)
    end)
  end

  def pause_discovery(_event, _measurements, %{query: query}, parent) do
    prefix = Process.get({__MODULE__, :pause_discovery})

    if prefix && String.starts_with?(query, prefix) do
      send(parent, :candidate_selected)

      receive do
        :continue_sweep -> :ok
      after
        5_000 -> :ok
      end
    end
  end

  @tag timeout: 60_000
  test "age and count cleanup share a budget and preserve the global newest 100000 receipts" do
    connect()
    opening = measurement("CRIT", 1)
    assert disposition(ingest(opening)) == "current"
    future = DateTime.add(at(), 40 * 86_400)
    insert_receipts(opening, 1, DateTime.add(at(), 1))
    insert_receipts(opening, 100_003, future)

    oldest_fresh =
      Repo.all(
        from o in Observation,
          where: o.received_at == ^future,
          order_by: o.id,
          limit: 3,
          select: o.id
      )

    assert {:ok, %{deleted: %{observations: 2}, more?: true}} = Sweeper.sweep(future, 2)
    assert Repo.aggregate(Observation, :count) == 100_003
    assert {:ok, %{deleted: %{observations: 2}, more?: true}} = Sweeper.sweep(future, 2)
    assert {:ok, %{deleted: %{observations: 0}, more?: false}} = Sweeper.sweep(future, 2)
    assert Repo.aggregate(Observation, :count) == 100_001
    refute Repo.exists?(from o in Observation, where: o.id in ^oldest_fresh)
    assert Repo.get!(Observation, opening["id"]).payload == opening

    assert Repo.aggregate(from(o in Observation, where: o.received_at == ^future), :count) ==
             100_000
  end

  defp insert_receipts(source, count, received_at) do
    Repo.query!(
      """
      INSERT INTO observations (id,assignment_id,installation_id,session_id,generation,sequence,
        started_at,evaluated_at,received_at,payload,disposition)
      SELECT gen_random_uuid(),assignment_id,installation_id,session_id,generation,100+n,
        started_at,evaluated_at,$3,payload,'historical'
      FROM observations CROSS JOIN generate_series(1,$1::integer) n WHERE id=$2::uuid
      """,
      [count, Ecto.UUID.dump!(source["id"]), received_at]
    )
  end
end
