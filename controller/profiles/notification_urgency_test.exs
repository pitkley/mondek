# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# Run only against the disposable test database in docs/NOTIFICATION-CAPACITY.md.
true = Mondek.Repo.config()[:database] in ~w(mondek_urgency_profile mondek_urgency_baseline)
nil = System.get_env("MONDEK_NOTIFICATION_CONFIG_FILE")

defmodule NotificationUrgencyProfile do
  use Mondek.DataCase, async: false

  alias Mondek.{
    ConditionFact,
    ConditionIncident,
    Configuration,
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
    seed(mode)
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

  defp seed(mode) do
    true = mode in ~w(plain declared pending)
    template = Repo.one!(from a in Assignment, where: a.expected_keys == ["capacity"])

    fields =
      for n <- 1..16,
          into: %{},
          do:
            {"limit_#{n}",
             %{
               "type" => "integer",
               "label" => "Threshold #{n}",
               "minimum" => 0,
               "maximum" => 10000
             }}

    params = Map.new(fields, fn {name, _} -> {name, 80} end)

    for indexes <- Enum.chunk_every(1..4996, 250) do
      rows =
        for n <- indexes do
          id = Ecto.UUID.generate()

          a = %{
            template
            | id: id,
              source_key: id,
              label: "Service #{n}",
              parameter_schema: %{"fields" => fields},
              params: params,
              source_defaults: params
          }

          if mode == "plain" do
            a
          else
            Map.merge(a, %{
              urgency_admitted: true,
              check_urgency: %{"warn" => "routine"},
              outputs: [Map.put(hd(a.outputs), "urgency", %{"crit" => "immediate"})],
              desired_generation: if(mode == "pending", do: 2, else: 1)
            })
          end
        end

      Repo.insert_all(Assignment, Enum.map(rows, &Map.take(&1, Assignment.__schema__(:fields))))

      Repo.insert_all(
        Configuration,
        for a <- rows, g <- 1..a.desired_generation do
          defn = Mondek.Inventory.definition(a)

          defn =
            if g == a.desired_generation,
              do: defn,
              else: Map.put(defn, "urgency", %{"warn" => "immediate"})

          %{assignment_id: a.id, generation: g, params: params, definition: defn, saved_at: at()}
        end
      )

      Repo.insert_all(
        ResultStream,
        for(
          a <- rows,
          do: %{
            assignment_id: a.id,
            admission_generation: 1,
            result_key: "capacity",
            label: a.label,
            target: hd(a.outputs)["target"]
          }
        )
      )
    end

    for table <- ~w(assignments configurations result_streams),
        do: Repo.query!("ANALYZE " <> table)
  end

  def query(_, measurements, %{query: sql}, owner) when owner == self() do
    Process.put(:queries, Process.get(:queries, 0) + 1)
    Process.put(:db, Process.get(:db, 0) + measurements.query_time)
    if sql =~ "pg_advisory_xact_lock(774022)", do: Process.put(:gate, System.monotonic_time())

    if sql == "commit" && Process.get(:gate),
      do: Process.put(:locked, System.monotonic_time() - Process.delete(:gate))
  end

  def query(_, _, _, _), do: :ok

  defp measure(name, i, fun) do
    for key <- [:queries, :db, :locked, :gate], do: Process.delete(key)
    start = System.monotonic_time()
    fun.()
    elapsed = System.monotonic_time() - start
    if name == "apply", do: assert(is_integer(Process.get(:locked)))

    if i > 0,
      do:
        IO.puts(
          "MEASURE " <>
            Jason.encode!(%{
              name: name,
              ms: ms(elapsed),
              database_ms: ms(Process.get(:db)),
              queries: Process.get(:queries),
              locked_ms: ms(Process.get(:locked, 0))
            })
        )
  end

  defp ms(t), do: System.convert_time_unit(t, :native, :microsecond) / 1000
end
