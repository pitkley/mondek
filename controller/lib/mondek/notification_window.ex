# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationWindow do
  @moduledoc """
  Deterministic packing for one compatible partition. Callers hold the
  open key and supply eligible candidates in first-ready and obligation order.
  Existing members count toward the ceiling without needing to be reloaded.
  """

  def group(open, ordered, at, byte_limit) do
    open = if open, do: %{open | joined: Enum.reverse(open.joined)}

    {last, sealed, direct} =
      Enum.reduce(ordered, {open, [], []}, fn {id, deadline, size}, {current, groups, direct} ->
        if DateTime.compare(at, deadline) != :lt do
          {current, groups, [id | direct]}
        else
          {current, groups} =
            if current &&
                 (current.bytes + size > byte_limit or DateTime.compare(at, current.close) != :lt) do
              {nil, [%{current | sealed: true} | groups]}
            else
              {current, groups}
            end

          w =
            current || %{id: nil, count: 0, bytes: 0, close: deadline, joined: [], sealed: false}

          next = %{
            w
            | count: w.count + 1,
              bytes: w.bytes + size,
              close: Enum.min([w.close, deadline], DateTime),
              joined: [id | w.joined]
          }

          if next.count >= 100 or next.bytes >= byte_limit do
            {nil, [%{next | sealed: true} | groups], direct}
          else
            {next, groups, direct}
          end
        end
      end)

    groups = if last && last.joined != [], do: [last | sealed], else: sealed

    {Enum.reverse(groups) |> Enum.map(&%{&1 | joined: Enum.reverse(&1.joined)}),
     Enum.reverse(direct)}
  end

  @doc """
  Final size check for the closer. The renderer must check both canonical
  and encoded limits. Keep a singleton on its ordinary bounded path.
  """
  def split([], _render), do: []

  def split([first | rest], render) do
    {group, remaining} = prefix([first], rest, render)

    part =
      case group do
        [one] -> {:direct, one}
        members -> {:batch, members}
      end

    [part | split(remaining, render)]
  end

  defp prefix(group, [], _), do: {group, []}

  defp prefix(group, [next | rest] = pending, render) do
    if length(group) < 100 and render.(group ++ [next]) == :ok do
      prefix(group ++ [next], rest, render)
    else
      {group, pending}
    end
  end
end
