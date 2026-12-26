# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule NotificationBurstGate do
  @moduledoc """
  Compare paired burst_profile logs from an isolated test database.
  See docs/NOTIFICATION-CAPACITY.md for the workload and thresholds.
  """
  import Mondek.BurstProfile, only: [p95: 1]

  def run(paths) do
    rows = Enum.flat_map(paths, &load/1)
    if rows == [], do: raise("no burst profiles")
    failures = rows |> Enum.group_by(& &1["size"]) |> Enum.flat_map(&compare/1)
    if failures != [], do: raise("burst profile requires review: #{inspect(failures)}")
    IO.puts("Pooled thresholds passed. Review any individual outliers before cutover.")
  end

  defp load(path) do
    lines = File.stream!(path)

    rows =
      for line <- lines,
          [_, json] <- [String.split(line, "Burst reports ", parts: 2)],
          do: Jason.decode!(json)

    unless Enum.any?(lines, &String.starts_with?(&1, "Result: #{length(rows)} passed,")) do
      raise "missing or failed profile results in #{path}"
    end

    rows
  end

  defp compare({size, rows}) do
    groups = Enum.group_by(rows, &{&1["layout"], &1["dispatch"]})
    runs = rows |> Enum.map(& &1["run"]) |> Enum.uniq()

    repetitions =
      String.to_integer(System.get_env("MONDEK_BURST_RUNS", Integer.to_string(length(runs))))

    expected = for run <- 1..repetitions, owner <- [0, -1, "none"], do: {run, owner}
    if length(runs) < 3 or map_size(groups) != 4, do: raise("need nine runs per cell at #{size}")

    cells =
      for layout <- ["independent", "single"], dispatch <- [false, true], into: %{} do
        cell = Map.fetch!(groups, {layout, dispatch})

        if Enum.sort(Enum.map(cell, &{&1["run"], &1["owner"]})) != Enum.sort(expected),
          do: raise("incomplete or duplicate scenarios at #{size} #{layout}")

        label = "#{size} #{layout} " <> if(dispatch, do: "dispatch", else: "baseline")
        {{layout, dispatch}, summarize(label, cell)}
      end

    baseline = cells[{"single", false}].latency

    Enum.flat_map(cells, fn {{layout, dispatch}, cell} ->
      checks = [
        {"independent p95", layout == "independent" and cell.latency > 50},
        {"upload p95 delta", layout == "single" and dispatch and cell.latency > baseline + 25},
        {"upload locking queries", layout == "single" and dispatch and cell.max_lock > 100_000},
        {"worker lock p95", Enum.any?(cell.locks, &(&1 > 100_000))}
      ]

      for {reason, true} <- checks, do: {size, layout, dispatch, reason}
    end)
  end

  defp summarize(label, rows) do
    reports = Enum.flat_map(rows, & &1["reports"])

    if Enum.any?(rows, fn row ->
         Enum.sum_by(row["reports"], & &1["count"]) != 99 or
           (row["layout"] == "independent" and length(row["reports"]) != 99) or
           (row["dispatch"] and
              not Enum.all?(["freeze", "settle"], fn phase ->
                Enum.any?(
                  row["timings"],
                  &(&1["phase"] == phase and &1["outcome"] in ["commit", "COMMIT"])
                )
              end))
       end),
       do: raise("missing reports or commits in #{label}")

    latency = p95(Enum.map(reports, & &1["latency_ms"]))
    max_lock = reports |> Enum.map(&(&1["assignment_us"] + &1["runner_us"])) |> Enum.max()

    IO.puts(
      "#{label} #{length(reports)} requests, pooled p95 #{latency} ms, max locking queries #{max_lock / 1000} ms"
    )

    longest_freeze =
      for row <- rows,
          sample <- row["timings"],
          sample["phase"] == "freeze" and sample["outcome"] in ["commit", "COMMIT"],
          reduce: 0 do
        duration -> max(duration, sample["lock_us"])
      end

    for row <- rows do
      value = p95(Enum.map(row["reports"], & &1["latency_ms"]))

      IO.puts(
        "  run #{row["run"]} owner #{row["owner"]} p95 #{value} ms, delivery #{row["delivery_ms"]} ms"
      )

      if value > 50 and row["layout"] == "independent" do
        slow = Enum.filter(row["reports"], &(&1["latency_ms"] > 50))

        evidence =
          for [at, kind, value] <- row["observations"],
              from = if(kind == "waits", do: at, else: at - value),
              Enum.any?(slow, fn r -> at >= r["due"] and from <= r["due"] + r["latency_ms"] end),
              do: {at, kind, value}

        detail = if evidence == [], do: "unexplained", else: inspect(evidence)
        IO.puts("    overlapping samples (review required) #{detail}")
      end

      for sample <- row["timings"],
          sample["lock_us"] > 100_000 or
            (sample["phase"] == "freeze" and sample["lock_us"] == longest_freeze) do
        IO.puts("    worker interval #{inspect(Map.drop(sample, ["statements"]))}")
        explain(sample, row["observations"])
      end
    end

    locks =
      for {phase, samples} <-
            rows |> Enum.flat_map(& &1["timings"]) |> Enum.group_by(&{&1["phase"], &1["outcome"]}) do
        duration = p95(Enum.map(samples, & &1["lock_us"]))
        IO.puts("  #{inspect(phase)} n=#{length(samples)} p95 #{duration / 1000} ms")
        duration
      end

    %{latency: latency, max_lock: max_lock, locks: locks}
  end

  # A wait can concern another backend even if its timestamp overlaps the worker.
  defp explain(%{"statements" => statements, "start_us" => start, "backend" => pid}, observations) do
    finish = List.last(statements)["end_us"]
    queries = Enum.sort_by(statements, & &1["total_us"], :desc) |> Enum.take(3)
    IO.puts("    longest statements (us) #{inspect(queries)}")

    {gaps, _} =
      Enum.map_reduce(statements, start, fn query, previous ->
        gap = query["end_us"] - query["total_us"] - previous
        {{gap, query["ordinal"]}, query["end_us"]}
      end)

    {gap, ordinal} = Enum.max(gaps)
    IO.puts("    largest gap #{gap} us before statement #{ordinal}")

    for [at, kind, value] <- observations do
      if kind == "waits" do
        for [waiter, event, blockers] <- value,
            waiter == pid or pid in blockers,
            at * 1000 <= finish and (at + 1) * 1000 >= start do
          role = if waiter == pid, do: "waiting", else: "blocking"
          IO.puts("    #{at} ms worker #{role} (#{event})")
        end
      else
        if at * 1000 >= start and (at - value) * 1000 <= finish,
          do: IO.puts("    #{kind} gap #{value} ms ending at #{at} ms")
      end
    end
  end

  defp explain(_, observations), do: IO.puts("    scenario observations #{inspect(observations)}")
end

NotificationBurstGate.run(System.argv())
