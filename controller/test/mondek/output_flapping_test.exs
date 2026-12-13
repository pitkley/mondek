# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.OutputFlappingTest do
  use Mondek.DataCase, async: false

  alias Mondek.{OutputFlapping, ResultStream}

  test "rapid changes include severity changes and use distinct entry and exit thresholds" do
    {state, nil} = run(~w(WARN WARN WARN WARN WARN WARN WARN CRIT WARN CRIT))
    assert state["status"] == "stable"
    {active, :started} = sample(state, "WARN", 11)
    assert active["transition_rate"] == 0.4
    assert active["failure_episodes"] == 1
    assert active["reasons"] == ["rapid"]
    {held, nil} = run(List.duplicate("WARN", 15), active, 12)
    assert held["transition_rate"] == 4 / 19
    {ended, :ended} = sample(held, "WARN", 27)
    assert ended["status"] == "stable"
    assert ended["episode_id"] == active["episode_id"]
    assert ended["since"] == active["since"]
    assert Enum.map(ended["history"], & &1["event"]) == ["ended", "started"]
  end

  test "five-minute failures every twenty minutes latch until only one remains in a source hour" do
    cycle = List.duplicate("CRIT", 5) ++ List.duplicate("OK", 15)
    {active, :started} = run(cycle ++ cycle ++ ["CRIT"], %{}, 0, 60, 90)
    assert active["failure_episodes"] == 3
    assert active["reasons"] == ["recurring"]
    {held, nil} = run(List.duplicate("CRIT", 39), active, 2460, 60, 90)
    assert held["failure_episodes"] == 2
    {ended, :ended} = sample(held, "CRIT", 4800, 90)
    assert ended["failure_episodes"] == 1
    refute ended["active"]
    assert hd(ended["history"])["health"] == "CRIT"
  end

  test "gaps, duplicates and clock regression cannot manufacture recovery or failures" do
    {active, :started} = run(~w(CRIT OK WARN OK CRIT))
    assert {^active, nil} = sample(active, "OK", 5)
    assert {^active, nil} = sample(active, "OK", 4)
    {gap, nil} = OutputFlapping.reduce(active, %{}, false, 12, DateTime.add(at(), 7))
    assert gap["active"]
    assert hd(gap["timeline"])["until"] == Monitoring.iso(DateTime.add(at(), 7))
    {resumed, nil} = sample(gap, "OK", 4000)
    assert resumed["active"]
    assert resumed["samples"] == ["OK"]
    {changed, nil} = sample(resumed, "CRIT", 4001)
    assert changed["active"]
    {ended, :ended} = sample(resumed, "OK", 4001)
    refute ended["active"]
    assert length(ended["timeline"]) == 6
  end

  test "session or generation handovers restart rapid sampling without resolving flapping" do
    {active, :started} = run(~w(WARN CRIT WARN CRIT WARN CRIT WARN CRIT WARN CRIT))
    now = DateTime.add(at(), 11)

    for scope <- [%{"generation" => 2}, %{"session_id" => "next"}] do
      state = Map.merge(scope, %{"health" => "OK", "source_at" => Monitoring.iso(now)})
      {current, nil} = OutputFlapping.reduce(active, state, true, 12, now)
      assert current["active"]
      assert current["samples"] == ["OK"]
      assert current["episode_id"] == active["episode_id"]
    end
  end

  test "rapid and recurring rules latch independently and storage is bounded" do
    {active, nil} = run(List.duplicate(~w(CRIT OK), 100) |> List.flatten())
    assert active["reasons"] == ["rapid", "recurring"]
    assert length(active["timeline"]) == 64
    assert length(active["starts"]) == 64
    assert length(active["samples"]) == 20
    {held, nil} = run(List.duplicate("OK", 20), active, 201)
    assert held["reasons"] == ["recurring"]
    assert length(held["history"]) == 1
  end

  test "ordered ingestion persists the detector across batches and replay leaves it untouched" do
    assert {:ok, _} = connect()

    reports =
      for {health, sequence} <- Enum.with_index(~w(CRIT OK WARN OK WARN OK), 1) do
        stamp = at() |> DateTime.add(sequence - 7) |> Monitoring.iso()

        measurement(health, sequence, %{"evaluated_at" => stamp, "started_at" => stamp})
        |> put_in(["results", Access.at(0), "source_at"], stamp)
      end

    for batch <- Enum.chunk_every(reports, 3) do
      assert {:ok, %{"dispositions" => dispositions}} = Monitoring.ingest(envelope(batch), at())
      assert Enum.all?(dispositions, &(&1["disposition"] == "current"))
    end

    stream = Repo.get_by!(ResultStream, assignment_id: report()["assignment_id"])
    assert stream.flapping["episode_id"] == Enum.at(reports, 4)["id"]
    assert stream.flapping["active"]
    assert stream.flapping["last_transition_observation_id"] == List.last(reports)["id"]
    assert stream.current["health"] == "OK"
    assert Repo.aggregate(Incident, :count) == 3
    refute Map.has_key?(Monitoring.public(stream), "flapping")
    refute Map.has_key?(Monitoring.public(stream), "flap_delivery")
    assert {:ok, _} = Monitoring.ingest(envelope(reports), DateTime.add(at(), 4000))
    assert Repo.reload!(stream).flapping == stream.flapping
  end

  defp run(values, state \\ %{}, start \\ 1, interval \\ 1, freshness \\ 12) do
    Enum.reduce(Enum.with_index(values), {state, nil}, fn {health, index}, {state, _event} ->
      sample(state, health, start + index * interval, freshness)
    end)
  end

  defp sample(previous, health, seconds, freshness \\ 12) do
    now = DateTime.add(at(), seconds)
    state = %{"source_at" => Monitoring.iso(now), "health" => health, "observation_id" => seconds}
    OutputFlapping.reduce(previous, state, true, freshness, now)
  end
end
