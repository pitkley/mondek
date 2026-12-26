# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.BurstProfileTest do
  use ExUnit.Case, async: true

  alias Mondek.BurstProfile

  test "nearest rank retains a single maximum in a nine-freeze sample" do
    assert BurstProfile.p95([127 | List.duplicate(60, 8)]) == 127
    assert BurstProfile.p95([127 | List.duplicate(60, 19)]) == 60
  end

  test "statement ordinals reset per transaction and carry no query text" do
    origin = System.monotonic_time(:millisecond)
    BurstProfile.start(self(), origin)
    owner = self()
    on_exit(fn -> :telemetry.detach({BurstProfile, owner}) end)

    for {phase, outcome} <- [freeze: "rollback", freeze: "commit", settle: "commit"] do
      :telemetry.execute([:mondek, :burst, :locking], %{at: System.monotonic_time()}, %{
        phase: phase
      })

      for query <- ["private SQL", outcome] do
        :telemetry.execute([:mondek, :repo, :query], %{total_time: 0}, %{
          query: query,
          result: {:ok, %Postgrex.Result{connection_id: 42}}
        })
      end
    end

    samples = BurstProfile.finish()
    assert Enum.map(samples, & &1.outcome) == ["rollback", "commit", "commit"]

    for sample <- samples do
      assert sample.backend == 42
      assert [%{ordinal: 1} = first, %{ordinal: 2} = last] = sample.statements
      assert sample.start_us <= first.end_us and first.end_us <= last.end_us
      assert abs(sample.start_us + sample.lock_us - last.end_us) <= 1
    end

    refute Jason.encode!(samples) =~ "private SQL"
  end

  test "one uploader drains ready reports in order, waiting after success" do
    start = System.monotonic_time(:millisecond)
    pending = for id <- 1..33, do: {start, id}
    caller = self()

    uploads =
      BurstProfile.drive(pending, :single, fn rows ->
        assert self() == caller
        send(caller, {rows, System.monotonic_time(:millisecond)})
      end)

    assert [%{count: 32}, %{count: 1}] = uploads
    assert_received {first, t1}
    assert first == Enum.to_list(1..32)
    assert_received {[33], t2}
    assert t2 - t1 >= 100
  end
end
