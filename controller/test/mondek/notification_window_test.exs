# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationWindowTest do
  use ExUnit.Case, async: true
  alias Mondek.NotificationWindow

  @start ~U[2026-12-24 10:00:00.000000Z]
  defp t(s), do: DateTime.add(@start, s)

  test "a late member shortens the deadline, removal cannot lengthen it and equality seals" do
    {[open], []} = NotificationWindow.group(nil, [{:one, t(30), 100}], t(1), 1000)

    {[earlier], []} =
      NotificationWindow.group(%{open | joined: []}, [{:two, t(25), 100}], t(12), 1000)

    assert earlier.close == t(25)

    {[old, new], [:overdue]} =
      NotificationWindow.group(
        %{earlier | joined: [], count: 1, bytes: 100},
        [{:overdue, t(25), 50}, {:fresh, t(55), 50}],
        t(25),
        1000
      )

    assert old.sealed
    assert old.close == t(25)
    assert new.joined == [:fresh]
  end

  test "a full group seals at exactly 100 and overflow retains its deadline" do
    for n <- [99, 100, 101] do
      input = for id <- 1..n, do: {id, t(30), 10}
      {groups, []} = NotificationWindow.group(nil, input, t(0), 100_000)
      assert Enum.flat_map(groups, & &1.joined) == Enum.to_list(1..n)
      assert hd(groups).sealed == n >= 100
      assert Enum.map(groups, & &1.count) == Enum.map(Enum.chunk_every(input, 100), &length/1)
    end
  end

  test "aligned and staggered qualification across runner intervals and sustain" do
    for interval <- [30, 60, 300] do
      aligned = for id <- 1..12, do: {id, t(30), 10}
      assert {[%{count: 12}], []} = NotificationWindow.group(nil, aligned, t(0), 1000)
      arrivals = for n <- 0..11, do: {n, div(n * interval, 12)}

      assert trace(arrivals) ==
               Enum.chunk_every(Enum.to_list(0..11), %{30 => 12, 60 => 6, 300 => 2}[interval])

      assert trace([{1, 0}, {2, 29}, {3, 30}, {4, 61}]) == [[1, 2], [3], [4]]
    end
  end

  defp trace(arrivals) do
    {open, closed} =
      Enum.reduce(arrivals, {nil, []}, fn {id, second}, {open, closed} ->
        {groups, []} = NotificationWindow.group(open, [{id, t(second + 30), 10}], t(second), 1000)
        {List.last(groups), closed ++ Enum.drop(groups, -1)}
      end)

    Enum.map(closed ++ [open], & &1.joined)
  end

  test "byte pressure seals early, final encoding keeps order and sends singletons directly" do
    {groups, []} =
      NotificationWindow.group(nil, [{:a, t(30), 5}, {:b, t(30), 5}, {:c, t(30), 11}], t(0), 10)

    assert Enum.map(groups, & &1.joined) == [[:a, :b], [:c]]
    assert Enum.all?(groups, & &1.sealed)
    items = ["🌐", "é", "a", String.duplicate("x", 100), "ab", "cd"]

    for encode <- [&Jason.encode!/1, fn values -> Base.encode64(Enum.join(values, "\r\n")) end] do
      limit = byte_size(encode.(Enum.take(items, 2)))
      check = fn group -> if byte_size(encode.(group)) <= limit, do: :ok, else: :too_large end
      parts = NotificationWindow.split(items, check)
      assert Enum.flat_map(parts, fn {_, value} -> List.wrap(value) end) == items
      assert {:direct, Enum.at(items, 3)} in parts
      for {:batch, group} <- parts, do: assert(check.(group) == :ok)
    end
  end
end
