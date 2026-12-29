# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# Run only against the isolated database in docs/NOTIFICATION-CAPACITY.md.
"mondek_expiry_profile" = Mondek.Repo.config()[:database]

defmodule NotificationExpiryProfile do
  use Mondek.DataCase, async: false
  import Mondek.ContextExpiryFixtures
  alias Mondek.{ContextExpiry, ContextEvidence}

  @plans System.get_env("MONDEK_EXPIRY_PLANS") == "1"
  @modes if @plans, do: [:many], else: [:serialized, :overlap, :many]
  for i <- 0..20, mode <- @modes, mode != :many or i <= if(@plans, do: 3, else: 7) do
    @tag multiple: mode == :many, mode: mode, iteration: i
    test "#{mode} scan #{i}", %{mode: mode, iteration: i} do
      if mode == :many do
        # On an empty disposable database compare initial, empty-table,
        # one-episode and complete statistics, in this order with seed zero.
        if @plans and i == 1, do: analyze!()

        for batch <- 1..10 do
          shared(500, batch)
          if @plans and i == 2 and batch == 1, do: analyze!()
        end

        if @plans and i == 3, do: analyze!()
      else
        shared(512)
      end

      {stream, payload, now} = refresh()

      group_id =
        Repo.one!(
          from i in Incident, where: i.stream_id == ^stream.id, select: i.condition_incident_id
        )

      owner = self()
      key = make_ref()
      :ok = :telemetry.attach(key, [:mondek, :repo, :query], &__MODULE__.observe/4, {owner, key})
      on_exit(fn -> :telemetry.detach(key) end)

      scan =
        Task.async(fn ->
          Process.put(:expiry_probe, key)
          {us, {:ok, 512}} = :timer.tc(fn -> ContextExpiry.tick(at()) end)
          finished = System.monotonic_time(:microsecond)

          if @plans,
            do: IO.puts("QUERY_US " <> Jason.encode!(Enum.reverse(Process.get(:timings))))

          {us, Process.get(:queries), finished}
        end)

      assert_receive {^key, locked}, 5000
      before = if mode == :serialized, do: Task.await(scan)
      Process.put(:admitting, key)
      started = System.monotonic_time(:microsecond)
      {us, result} = :timer.tc(fn -> Monitoring.ingest(payload, now, :context_v1) end)
      Process.delete(:admitting)
      assert is_integer(Process.get(:assignment_query))
      {elapsed, count, finished} = before || Task.await(scan)
      assert disposition(result) == "current"
      assert count < 30
      assert started < finished == (mode != :serialized)

      assert Repo.aggregate(
               from(t in ContextEvidence.Transition, where: t.kind == "expired"),
               :count
             ) == 512

      assert Repo.one!(from e in ContextEvidence, where: e.stream_id == ^stream.id).value ==
               "verified"

      assert [[revision]] =
               Repo.query!("SELECT revision FROM context_reassessments WHERE episode_id=$1", [
                 Ecto.UUID.dump!(group_id)
               ]).rows

      if mode == :many,
        do:
          assert(
            [[10]] ==
              Repo.query!("SELECT count(*) FROM context_reassessments WHERE revision > 0").rows
          )

      assert revision == 2
      refute Repo.exists?(Attempt)

      IO.puts(
        "EXPIRY " <>
          Jason.encode!(%{
            mode: mode,
            iteration: i,
            scan_ms: elapsed / 1000,
            assignment_query_ms:
              System.convert_time_unit(Process.get(:assignment_query), :native, :microsecond) /
                1000,
            admission_ms: us / 1000,
            queries: count,
            after_lock_ms: (started - locked) / 1000,
            remaining_scan_ms: max(0, finished - started) / 1000
          })
      )
    end
  end

  defp analyze! do
    Repo.query!(
      "ANALYZE incidents,context_reassessments,notification_decision_work,condition_facts,output_context_evidence,result_streams,assignments"
    )
  end

  # Ecto emits after the query. Signal the writer without pausing the scan.
  def observe(_, times, %{query: query} = metadata, {owner, key}) do
    if Process.get(:admitting) == key and metadata[:source] == "assignments" and
         String.contains?(query, "FOR UPDATE") do
      if is_nil(Process.get(:assignment_query)),
        do: Process.put(:assignment_query, times.query_time)
    end

    if Process.get(:expiry_probe) == key do
      if @plans,
        do:
          Process.put(:timings, [
            System.convert_time_unit(times.query_time, :native, :microsecond)
            | Process.get(:timings, [])
          ])

      Process.put(:queries, Process.get(:queries, 0) + 1)

      if String.contains?(query, "pg_try_advisory_xact_lock(931741"),
        do: send(owner, {key, System.monotonic_time(:microsecond)})
    end
  end
end
