# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.OutputFlapping do
  @moduledoc """
  Bounded, per-result stability projection. Only new measurements advance either
  detector. A collection gap breaks the rapid window but cannot end an episode.
  """
  alias Mondek.Monitoring

  @hour_us 3_600_000_000
  @max_starts 64

  def reduce(previous, _state, false, _freshness, at) do
    case previous["timeline"] do
      [head | rest] ->
        head = close_segment(head, at)
        status = if previous["active"], do: "flapping", else: "insufficient"

        {%{
           previous
           | "timeline" => [head | rest],
             "samples" => [],
             "status" => status,
             "transition_rate" => 0.0
         }, nil}

      _ ->
        {previous, nil}
    end
  end

  def reduce(previous, state, true, freshness, at) do
    source = Monitoring.parse!(state["source_at"])
    time = DateTime.to_unix(source, :microsecond)

    if previous["last_us"] && time <= previous["last_us"] do
      {previous, nil}
    else
      current = advance(previous, state, source, time, freshness)
      record_event(previous, current, state, at)
    end
  end

  defp advance(previous, state, source, time, freshness) do
    health = state["health"]
    window = {state["generation"], state["session_id"]}

    continuing? =
      previous["expires_us"] && time < previous["expires_us"] &&
        window == {previous["generation"], previous["session_id"]}

    samples = [health | if(continuing?, do: previous["samples"], else: [])] |> Enum.take(20)
    rate = transition_rate(samples)
    starts = failure_starts(previous, health, time)
    reasons = reasons(previous["reasons"] || [], rate, samples, length(starts))
    expires = time + ceil(freshness * 1_000_000)
    changed? = previous["health"] && previous["health"] != health

    Map.merge(previous, %{
      "health" => health,
      "generation" => state["generation"],
      "session_id" => state["session_id"],
      "last_us" => time,
      "expires_us" => expires,
      "samples" => samples,
      "starts" => starts,
      "transition_rate" => rate,
      "failure_episodes" => length(starts),
      "last_transition_observation_id" =>
        if(changed?,
          do: state["observation_id"],
          else: previous["last_transition_observation_id"]
        ),
      "last_transition_at" =>
        if(changed?, do: Monitoring.iso(source), else: previous["last_transition_at"]),
      "reasons" => reasons,
      "active" => reasons != [],
      "status" => status(reasons, samples),
      "timeline" => timeline(previous, source, expires, health)
    })
  end

  defp status([_ | _], _), do: "flapping"
  defp status([], samples) when length(samples) >= 10, do: "stable"
  defp status([], _), do: "insufficient"

  defp transition_rate([_]), do: 0.0

  defp transition_rate(samples) do
    changes = Enum.count(Enum.zip(samples, tl(samples)), fn {a, b} -> a != b end)
    changes / (length(samples) - 1)
  end

  defp failure_starts(previous, health, time) do
    starts = Enum.take_while(previous["starts"] || [], &(&1 > time - @hour_us))

    if health != "OK" and previous["health"] in [nil, "OK"],
      do: Enum.take([time | starts], @max_starts),
      else: starts
  end

  defp reasons(previous, rate, samples, starts) do
    agreeing? = match?([health, health | _], samples)

    rapid =
      if length(samples) < 10,
        do: "rapid" in previous,
        else: rate >= 0.4 or ("rapid" in previous and (rate >= 0.2 or not agreeing?))

    recurring = starts >= 3 or ("recurring" in previous and (starts > 1 or not agreeing?))

    for {reason, true} <- [{"rapid", rapid}, {"recurring", recurring}], do: reason
  end

  defp timeline(previous, source, expires, health) do
    until = DateTime.from_unix!(expires, :microsecond) |> Monitoring.iso()
    segment = %{"at" => Monitoring.iso(source), "until" => until, "health" => health}

    case previous["timeline"] do
      [head | rest] ->
        if head["health"] == health and
             not DateTime.before?(Monitoring.parse!(head["until"]), source) do
          [%{head | "until" => until} | rest]
        else
          Enum.take([segment, close_segment(head, source) | rest], 64)
        end

      _ ->
        [segment]
    end
  end

  defp close_segment(segment, at) do
    until = Enum.min([at, Monitoring.parse!(segment["until"])], DateTime)
    clamped = Enum.max([Monitoring.parse!(segment["at"]), until], DateTime)
    %{segment | "until" => Monitoring.iso(clamped)}
  end

  defp record_event(previous, current, state, at) do
    case {previous["active"] == true, current["active"]} do
      {false, true} ->
        started =
          Map.merge(current, %{
            "since" => Monitoring.iso(at),
            "episode_id" => state["observation_id"]
          })

        {record(started, "started", at, state), :started}

      {true, false} ->
        {record(current, "ended", at, state), :ended}

      _ ->
        {current, nil}
    end
  end

  defp record(current, event, at, state) do
    entry = %{
      "event" => event,
      "at" => Monitoring.iso(at),
      "health" => current["health"],
      "observation_id" => state["observation_id"]
    }

    Map.put(current, "history", Enum.take([entry | current["history"] || []], 20))
  end
end
