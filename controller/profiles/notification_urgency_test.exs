# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
Code.require_file("notification_inventory_fixture.exs", __DIR__)
# Run only against the disposable test database in docs/NOTIFICATION-CAPACITY.md.
true = Mondek.Repo.config()[:database] in ~w(mondek_urgency_profile mondek_urgency_baseline)
nil = System.get_env("MONDEK_NOTIFICATION_CONFIG_FILE")

defmodule NotificationUrgencyProfile do
  use Mondek.DataCase, async: false

  alias Mondek.{
    ConditionFact,
    ConditionIncident,
    NotificationEvent,
    NotificationPolicy,
    NotificationProjectPreview,
    NotificationReviewInventory,
    NotificationRoutingHealth,
    ResultStream
  }

  @moduletag tmp_dir: true, timeout: 240_000

  test "routing scan, reviewed apply and shared evidence capture", %{tmp_dir: dir} do
    Mondek.NotificationFanout.configure(dir, "http://127.0.0.1:1")
    {:ok, _} = connect()
    Mondek.NotificationComparisonFixture.install!()
    manifest = NotificationPolicy.snapshot!(1).manifest
    mode = System.get_env("PROFILE_URGENCY", "plain")
    NotificationInventoryFixture.seed(mode, 4996)
    scopes = NotificationReviewInventory.boundary().scopes
    assert length(scopes) == 5000

    if mode != "plain" do
      expected = if mode == "pending", do: "immediate", else: "routine"

      assert 4996 ==
               Enum.count(scopes, fn scope ->
                 source = scope[:source_urgency]

                 source && source.current["check"]["warn"] == expected &&
                   source.desired["output"]["crit"] == "immediate" &&
                   source.pending == (mode == "pending")
               end)
    end

    :ok = :telemetry.attach(__MODULE__, [:mondek, :repo, :query], &__MODULE__.query/4, self())
    on_exit(fn -> :telemetry.detach(__MODULE__) end)

    for i <- 0..7 do
      policy =
        put_in(
          manifest,
          ["defaults", "warn"],
          if(rem(i, 2) == 0, do: "routine", else: "unspecified")
        )

      {:ok, %{valid: true, review_token: token, revision: revision}} =
        NotificationProjectPreview.review(%{"manifest" => policy})

      measure("apply", i, fn ->
        {:ok, next} = NotificationPolicy.install(policy, token, revision, "profile", live: true)
        true = next == revision + 1
      end)

      measure("scan", i, fn -> :ok = NotificationRoutingHealth.perform(nil) end)
      0 = NotificationRoutingHealth.status().count
    end

    group =
      Repo.insert!(%ConditionIncident{
        namespace: "test.storage",
        key: "orders",
        label: "Orders",
        health: "WARN",
        opened_at: at()
      })

    streams = Repo.all(from s in ResultStream, where: like(s.label, "Service %"), limit: 500)

    for {skip, count} <- [{0, 1}, {1, 50}, {50, 500}] do
      for s <- Enum.slice(streams, skip, count - skip), do: member(s, group, skip == 0)

      for i <- 0..7 do
        measure("shared-#{count}", i, fn ->
          {:ok, id} =
            Repo.transaction(fn ->
              NotificationEvent.record!("condition", group.id, Ecto.UUID.generate(), at(), [])
            end)

          assert is_binary(id)
        end)
      end

      [[^count]] =
        Repo.query!(
          "SELECT jsonb_array_length(evidence#>'{facts,0,supporters}') FROM notification_decision_work JOIN notification_condition_heads USING(event_id)"
        ).rows
    end

    # Remove the runner scope after timing so only the extra health row can
    # trigger overflow. A query truncated at 5,000 would miss it.
    Repo.update_all(Assignment, set: [runner_id: nil])
    stream = hd(streams)

    for key <- ["last", "overflow"] do
      Repo.insert!(%ResultStream{
        assignment_id: stream.assignment_id,
        result_key: key,
        label: key,
        target: stream.target
      })

      if key == "last", do: assert(length(NotificationReviewInventory.boundary().scopes) == 5000)
    end

    assert {:ok, %{scopes: :overflow}} = NotificationReviewInventory.routing_health()

    for live <- [false, true] do
      assert_raise ArgumentError, "Preview supports at most 5000 scopes", fn ->
        NotificationReviewInventory.boundary(live)
      end
    end
  end

  defp member(s, group, first) do
    o =
      Repo.insert!(%Observation{
        id: Ecto.UUID.generate(),
        assignment_id: s.assignment_id,
        installation_id: control()["installation_id"],
        session_id: control()["session_id"],
        generation: 1,
        sequence: 1,
        started_at: at(),
        evaluated_at: at(),
        received_at: at(),
        payload: %{},
        disposition: "current"
      })

    Monitoring.change(s, %{
      sustain: %{"effective_observation_id" => o.id, "effective_health" => "WARN"},
      current: %{"confirmed_generation" => 1}
    })

    incident =
      Repo.insert!(%Incident{
        assignment_id: s.assignment_id,
        stream_id: s.id,
        result_key: s.result_key,
        health: "WARN",
        condition_incident_id: group.id,
        opening_generation: 1,
        opening_observation_id: o.id,
        latest_failure_observation_id: o.id,
        latest_observation_id: o.id,
        opened_at: at()
      })

    if first,
      do:
        Repo.insert!(%ConditionFact{
          condition_incident_id: group.id,
          kind: "severity",
          key: "WARN",
          label: "Warning",
          opened_at: at(),
          opening_observation_id: o.id,
          opening_incident_id: incident.id
        })
  end

  def query(_, measurements, %{query: sql}, owner) when owner == self() do
    Process.put(:queries, Process.get(:queries, 0) + 1)
    Process.put(:db, Process.get(:db, 0) + measurements.query_time)

    cond do
      sql =~ "pg_advisory_xact_lock(774022)" ->
        Process.put(:gate, System.monotonic_time())
        Process.put(:locks, Process.get(:locks, 0) + 1)

      start = Process.get(:gate) ->
        if sql == "commit" do
          Process.put(:locked, System.monotonic_time() - start)
          Process.delete(:gate)
        end

        sample = {sql, measurements.query_time, Map.get(measurements, :decode_time, 0)}
        Process.put(:samples, [sample | Process.get(:samples, [])])

      true ->
        :ok
    end
  end

  def query(_, _, _, _), do: :ok

  defp measure(name, i, fun) do
    for key <- [:queries, :db, :locked, :gate, :locks, :samples], do: Process.delete(key)
    start = System.monotonic_time()
    fun.()
    elapsed = System.monotonic_time() - start
    timing = if name == "apply", do: gate_timing()

    if i > 0,
      do:
        IO.puts(
          "MEASURE " <>
            Jason.encode!(%{
              name: name,
              ms: ms(elapsed),
              database_ms: ms(Process.get(:db)),
              queries: Process.get(:queries),
              locked_ms: ms(Process.get(:locked, 0)),
              gate: timing
            })
        )
  end

  # Classify statements after the timed operation. Query times include transport.
  defp gate_timing do
    assert Process.get(:locks) == 1
    assert is_nil(Process.get(:gate))
    [{"commit", commit, decode} | queries] = Process.get(:samples)

    # Match the inventory in the plain 0.0.20 baseline as well as today's projection.
    {[{_, inventory, _}], other} =
      Enum.split_with(queries, fn {sql, _, _} ->
        sql =~ ~s(FROM "result_streams") and sql =~ ~s(JOIN "correlation_memberships")
      end)

    other_time = Enum.sum_by(other, &elem(&1, 1))
    decode_time = decode + Enum.sum_by(queries, &elem(&1, 2))
    remaining = Process.get(:locked) - inventory - other_time - commit - decode_time
    assert remaining >= 0

    %{
      inventory_ms: ms(inventory),
      other_queries_ms: ms(other_time),
      commit_ms: ms(commit),
      decode_ms: ms(decode_time),
      remaining_ms: ms(remaining)
    }
  end

  defp ms(t), do: System.convert_time_unit(t, :native, :microsecond) / 1000
end
