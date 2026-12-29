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
      background = NotificationIngestion.start(probe)
      started = System.monotonic_time(:millisecond)

      if @mode == "control" do
        Process.sleep(750)
      else
        try do
          start_supervised!(ContextExpiry)
          await_expiry(started + 30_000)
        after
          stop_supervised!(ContextExpiry)
        end
      end

      elapsed = System.monotonic_time(:millisecond) - started
      results = NotificationIngestion.stop(background)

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

          %{position: index, pages: overlapping}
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

  defp await_expiry(limit) do
    assert System.monotonic_time(:millisecond) < limit

    if Repo.aggregate(from(t in ContextEvidence.Transition, where: t.kind == "expired"), :count) <
         5000 do
      Process.sleep(20)
      await_expiry(limit)
    end
  end
end
