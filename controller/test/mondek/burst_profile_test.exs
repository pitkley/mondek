# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.BurstProfileTest do
  use ExUnit.Case, async: true

  alias Mondek.BurstProfile

  test "nearest rank retains a single maximum in a nine-freeze sample" do
    assert BurstProfile.p95([127 | List.duplicate(60, 8)]) == 127
    assert BurstProfile.p95([127 | List.duplicate(60, 19)]) == 60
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
