# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"mondek_expiry_profile" = Mondek.Repo.config()[:database]
Code.require_file("notification_ingestion.exs", __DIR__)

defmodule NotificationMassExpiryProfile do
  use Mondek.DataCase, async: false
  alias Mondek.{ContextExpiry, ContextEvidence}

  @mode System.get_env("MONDEK_EXPIRY_SERIES")
  @trials Map.fetch!(%{nil => 3, "1" => 10, "control" => 15, "qualify" => 15}, @mode)
  for i <- 1..@trials do
    @tag trial: i
    test "multi-page expiry #{i}", %{trial: trial} do
      for batch <- 1..10, do: Mondek.ContextExpiryFixtures.shared(500, batch)
      probe = NotificationIngestion.seed!()
      assert Repo.aggregate(ContextEvidence, :count) == 5000
      key = make_ref()
      :ok = :telemetry.attach(key, [:mondek, :repo, :query], &__MODULE__.observe/4, {self(), key})
      on_exit(fn -> :telemetry.detach(key) end)

      table =
        if @mode in ["qualify", "control"] do
          table = :ets.new(:report_queries, [:public, :duplicate_bag])
          :ok = :telemetry.attach(table, [:mondek, :repo, :query], &__MODULE__.timing/4, table)
          on_exit(fn -> :telemetry.detach(table) end)
          table
        end

      sampler = if table, do: Task.async(fn -> sample([]) end)
      background = NotificationIngestion.start(probe)
      started = System.monotonic_time(:millisecond)

      if @mode == "control" do
        Process.sleep(750)
      else
        try do
          scanner = start_supervised!(ContextExpiry)
          await_expiry(started + 30_000)
          # PostgreSQL may expose the final commit before the worker emits its timing.
          # Finish that callback before shutting down the registered process.
          :sys.get_state(scanner)
        after
          stop_supervised!(ContextExpiry)
        end
      end

      elapsed = System.monotonic_time(:millisecond) - started
      results = NotificationIngestion.stop(background)

      diagnostics =
        if sampler do
          send(sampler.pid, :stop)
          snapshots = Task.await(sampler)
          :ok = :telemetry.detach(table)
          timings = :ets.lookup(table, background.pid)
          assert timings != []
          {timings, snapshots}
        end

      stats =
        Map.drop(results, [:samples])
        |> Map.put(:report_ms, Enum.map(results.samples, & &1.latency_ms))

      assert stats.errors == 0
      assert stats.requests > 0

      pages =
        if @mode == "control" do
          refute Repo.exists?(ContextEvidence.Transition)
          []
        else
          assert Repo.aggregate(
                   from(t in ContextEvidence.Transition, where: t.kind == "expired"),
                   :count
                 ) == 5000

          assert [[10]] =
                   Repo.query!("SELECT count(*) FROM context_reassessments WHERE revision > 0").rows

          for _ <- 1..10 do
            assert_receive {^key, first, last}
            {first, last}
          end
        end

      refute Repo.exists?(Attempt)
      refute_received {^key, _, _}
      durations = for {first, last} <- pages, do: (last - first) / 1000

      slow =
        for {sample, index} <- Enum.with_index(results.samples, 1), sample.latency_ms >= 50 do
          overlapping =
            for {{first, last}, page} <- Enum.with_index(pages, 1),
                first < sample.finished_us,
                last > sample.started_us,
                do: page

          Map.merge(%{position: index, pages: overlapping}, delays(sample, diagnostics))
        end

      IO.puts(
        "MASS " <>
          Jason.encode!(
            Map.merge(stats, %{
              trial: trial,
              elapsed_ms: elapsed,
              page_transaction_ms: durations,
              slow: slow,
              series: @mode
            })
          )
      )
    end
  end

  def observe(_, _, %{query: query}, {owner, key}) when query in ["begin", "commit"] do
    if Process.whereis(ContextExpiry) == self() do
      now = System.monotonic_time(:microsecond)

      case query do
        "begin" -> Process.put(key, now)
        "commit" -> send(owner, {key, Process.delete(key), now})
      end
    end
  end

  def observe(_, _, _, _), do: :ok

  # Retain durations only. The profile never needs SQL text or parameters.
  def timing(_, %{query_time: time}, _, table) do
    :ets.insert(
      table,
      {self(), System.monotonic_time(:microsecond),
       System.convert_time_unit(time, :native, :microsecond)}
    )
  end

  def timing(_, _, _, _), do: :ok

  defp sample(acc) do
    before = System.monotonic_time(:microsecond)

    [[waiting]] =
      Repo.query!(
        "SELECT count(*) FROM pg_stat_activity WHERE datname=current_database() AND wait_event_type='Lock'"
      ).rows

    after_query = System.monotonic_time(:microsecond)

    receive do
      :stop -> acc
    after
      10 ->
        resumed = System.monotonic_time(:microsecond)
        sample([{before, resumed, waiting, max(0, resumed - after_query - 10_000)} | acc])
    end
  end

  defp delays(_, nil), do: %{}

  defp delays(s, {timings, snapshots}) do
    queries = for {_, at, us} <- timings, at >= s.started_us and at <= s.finished_us, do: us

    overlaps =
      for {first, last, waiting, gap} <- snapshots,
          first < s.finished_us and last > s.started_us,
          do: {waiting, gap}

    gap = Enum.max(Enum.map(overlaps, &elem(&1, 1)), fn -> nil end)

    %{
      queries: length(queries),
      query_ms: Enum.sum(queries) / 1000,
      longest_query_ms: Enum.max(queries, fn -> 0 end) / 1000,
      checkout_ms: s.checkout_ms,
      activation_ms: s.activation_ms,
      loss_lock_ms: s.loss_lock_ms,
      lock_samples: Enum.count(overlaps, fn {n, _} -> n > 0 end),
      samples: length(overlaps),
      sampler_lateness_ms: if(gap, do: gap / 1000)
    }
  end

  defp await_expiry(limit) do
    assert System.monotonic_time(:millisecond) < limit

    if Repo.aggregate(from(t in ContextEvidence.Transition, where: t.kind == "expired"), :count) <
         5000 do
      Process.sleep(20)
      await_expiry(limit)
    end
  end
end
