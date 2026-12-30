# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.OutputSustainTest do
  use Mondek.DataCase, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Mondek.{
    ConditionIncident,
    Configuration,
    Inventory,
    MonitoringGap,
    MonitoringIncident,
    MonitoringLoss,
    ResultStream,
    SourceInventory,
    Sweeper
  }

  @endpoint MondekWeb.Endpoint
  @moduletag :empty_source_fixture
  @base ~U[2026-11-21 08:00:00.000000Z]
  @vectors Path.expand("../../../contracts/v1/output-sustain.json", __DIR__)
           |> File.read!()
           |> Jason.decode!()

  test "shared policy corpus and zero canonicalization preserve inventory replay" do
    for example <- @vectors["policy"] do
      declaration = declaration("link", %{})
      output = declaration["outputs"] |> hd() |> Map.merge(example["output"])
      payload = inventory([%{declaration | "outputs" => [output]}])
      assert Inventory.validate(payload) == :ok == example["valid"], example["name"]
    end

    assert {:ok, _} = Monitoring.inventory(inventory([declaration("link", %{})]), @base)
    zero = declaration("link", %{"sustain_seconds" => 0})
    source = Repo.one!(SourceInventory)
    Monitoring.change(source, %{payload: Map.put(source.payload, "checks", [zero])})
    assignment = Repo.one!(Assignment)
    Monitoring.change(assignment, %{outputs: zero["outputs"]})
    assert {:ok, _} = Monitoring.inventory(inventory([zero]), @base)
    newer = inventory([declaration("link", %{})]) |> Map.put("inventory_revision", 2)
    assert {:ok, _} = Monitoring.inventory(newer, @base)
    assert Repo.one!(Assignment).desired_generation == 1
  end

  test "pre-upgrade definitions with a previously ignored sustain field remain safe" do
    plain = declaration("link", %{})
    assert {:ok, _} = Monitoring.inventory(inventory([plain]), @base)
    assignment = Repo.one!(Assignment)
    configuration = Repo.one!(Configuration)
    arbitrary = declaration("link", %{"sustain_seconds" => "previously ignored"})

    Monitoring.change(configuration, %{
      definition: Map.put(configuration.definition, "outputs", arbitrary["outputs"])
    })

    assert {:ok, _} = activate([assignment], @base)
    first = sample_report(assignment, 1, @base, reported("health", "CRIT", @base, []))
    assert disposition(ingest(first, @base)) == "current"
    assert Repo.one!(Incident).opening_observation_id == first["id"]
  end

  test "durable application agrees with exact timing and impact vectors" do
    vectors = @vectors["qualification"]
    sequences = Enum.with_index(vectors["sequences"], 1)

    checks =
      for {_sequence, index} <- sequences do
        declaration("link-#{index}", %{"sustain_seconds" => vectors["sustain_seconds"]})
      end

    assert {:ok, _} = Monitoring.inventory(inventory(checks), @base)
    assignments = Map.new(Repo.all(Assignment), &{&1.source_key, &1})
    assert {:ok, _} = activate(Repo.all(Assignment), @base)

    for {sequence, index} <- sequences do
      assignment = assignments["link-#{index}"]
      stream = Repo.get_by!(ResultStream, assignment_id: assignment.id)

      Enum.reduce(Enum.with_index(sequence["samples"], 1), %{}, fn {sample, id}, reports ->
        receipt = tick(sample["receipt_us"])
        source = sample["source_us"] && tick(sample["source_us"])
        result = reported("health", sample["reported"], source, sample["impacts"] || [])
        report = sample_report(assignment, id, receipt, result)
        assert disposition(ingest(report, receipt)) == "current", sequence["name"]
        assert Repo.get!(Observation, report["id"]).payload == report
        reports = Map.put(reports, id, report["id"])
        detail = Mondek.Inspection.stream_detail(stream.id, receipt)
        qualification = detail["qualification"]

        assert get_in(List.last(qualification["pending"]), ["health"]) ==
                 sample["pending"]

        assert qualification["effective_health"] == sample["effective"]
        assert qualification["effective_observation_id"] == reports[sample["evidence"]]

        incident = Repo.get_by(Incident, stream_id: stream.id)

        if sample["effective"] in ["WARN", "CRIT"] do
          assert incident.health == sample["effective"]
          assert incident.latest_failure_observation_id == reports[sample["evidence"]]

          if sample["effective_impacts"],
            do: assert(Enum.map(incident.impacts, & &1["key"]) == sample["effective_impacts"])
        else
          if sample["effective"] == "OK",
            do: assert(incident.status == "closed"),
            else: refute(incident)
        end

        if index == 1 do
          case id do
            4 ->
              assert {:ok, _} =
                       reviewed_acknowledgement_fixture(incident.id, 60, "Known link", receipt)

            5 ->
              assert Monitoring.acknowledgement_active?(incident, receipt)

            6 ->
              refute Monitoring.acknowledgement_active?(incident, receipt)

            _ ->
              :ok
          end
        end

        reports
      end)
    end
  end

  test "partial collection qualifies a valid grouped output and never supplies the absent sibling" do
    condition = %{"namespace" => "network", "key" => "link", "label" => "Link"}
    grouped = %{"sustain_seconds" => 5, "condition" => condition}
    check = declaration("link", grouped)
    sibling = hd(check["outputs"]) |> Map.put("key", "sibling") |> Map.delete("condition")
    check = Map.update!(check, "outputs", &(&1 ++ [sibling]))
    assert {:ok, _} = Monitoring.inventory(inventory([check]), @base)
    assignment = Repo.one!(Assignment)
    assert {:ok, _} = activate([assignment], @base)

    for {id, seconds} <- [{1, 0}, {2, 5}] do
      stamp = tick(seconds * 1_000_000)
      results = reported("health", "CRIT", stamp, [])

      assert disposition(ingest(sample_report(assignment, id, stamp, results, false), stamp)) ==
               "current"

      assert Repo.aggregate(ConditionIncident, :count) == id - 1
    end

    assert Repo.one!(ConditionIncident).health == "CRIT"
    assert Repo.get_by!(ResultStream, result_key: "sibling").sustain["effective_health"] == nil
    assert Repo.get!(Assignment, assignment.id).observed_generation == nil
  end

  test "an expired candidate stays cleared after retention and a clock rollback" do
    check = declaration("link", %{"sustain_seconds" => 5})
    assert {:ok, _} = Monitoring.inventory(inventory([check]), @base)
    assignment = Repo.one!(Assignment)
    assert {:ok, _} = activate([assignment], @base)

    for {id, delta} <- [{1, 0}, {2, 2_000_000}] do
      stamp = tick(delta)

      assert disposition(
               ingest(
                 sample_report(assignment, id, stamp, reported("health", "WARN", stamp, [])),
                 stamp
               )
             ) == "current"
    end

    stream = Repo.one!(ResultStream)
    first = stream.sustain["warn"]["observation_id"]
    assert {:ok, _} = Sweeper.sweep(tick(11_999_999), 10)
    assert Repo.get!(ResultStream, stream.id).sustain["warn"]["observation_id"] == first
    assert {:ok, _} = Sweeper.sweep(tick(12_000_000), 10)
    refute Repo.get!(ResultStream, stream.id).sustain["warn"]

    rolled_back = tick(5_000_000)

    sample =
      sample_report(assignment, 3, rolled_back, reported("health", "WARN", rolled_back, []))

    assert disposition(ingest(sample, rolled_back)) == "current"
    refute Repo.one(Incident)
    assert Repo.get!(ResultStream, stream.id).sustain["warn"]["observation_id"] == sample["id"]
  end

  test "deferral retains measurement and qualification while the exact owner is current" do
    previous = Application.get_env(:mondek, :monitoring_loss_grace_seconds)
    Application.put_env(:mondek, :monitoring_loss_grace_seconds, 5)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:mondek, :monitoring_loss_grace_seconds, previous),
        else: Application.delete_env(:mondek, :monitoring_loss_grace_seconds)
    end)

    checks = [
      declaration("link", %{"sustain_seconds" => 5}),
      declaration("migration", %{}),
      declaration("side", %{})
    ]

    assert {:ok, _} = Monitoring.inventory(inventory(checks), @base)
    [link, owner, side] = Repo.all(from a in Assignment, order_by: a.source_key)
    assert {:ok, _} = activate([link, owner, side], @base)
    assert {:ok, _} = reviewed_maintenance_fixture(side.id, 3600, "Separate maintenance", @base)

    assert disposition(send_result(owner, 1, 1, "OK")) == "current"
    assert disposition(send_result(link, 1, 1, "OK")) == "current"
    assert disposition(send_result(side, 1, 1, "OK")) == "current"
    assert disposition(send_result(link, 2, 2, "CRIT")) == "current"
    assert disposition(send_result(side, 2, 3, "UNKNOWN")) == "current"
    stream = Repo.get_by!(ResultStream, assignment_id: link.id)
    assert stream.sustain["crit"]
    assert stream.sustain["effective_health"] == "OK"

    deferred = deferred_report(link, 3, 3, "migration")
    assert disposition(ingest(deferred, tick(3_000_000))) == "current"

    current = Repo.get!(ResultStream, stream.id)
    refute current.sustain["crit"]

    assert current.sustain["effective_observation_id"] ==
             stream.sustain["effective_observation_id"]

    assert current.current["confirmed_observation_id"] ==
             stream.current["confirmed_observation_id"]

    assert current.current["source_at"] == stream.current["source_at"]
    assert current.current["knowledge"] == "unavailable"
    assert current.current["deferral"]["owner_assignment_id"] == owner.id
    refute current.current["complete"]

    gap = Repo.get!(MonitoringGap, stream.id)
    assert {:ok, _} = MonitoringLoss.reconcile(tick(8_000_000))
    loss = Repo.one!(MonitoringIncident)
    firing = Repo.get_by!(Occurrence, monitoring_incident_id: loss.id)

    assert {:gated, ["maintenance", "deferral"], _} =
             MonitoringLoss.delivery_eligibility(firing, loss, tick(8_000_000))

    assert [%{name: "Planned maintenance"}] =
             MonitoringLoss.maintenance_windows(loss, tick(8_000_000))

    repeat = deferred_report(link, 4, 9, "migration")
    assert disposition(ingest(repeat, tick(9_000_000))) == "current"
    assert disposition(ingest(deferred, tick(9_000_000))) == "duplicate"
    assert Repo.get!(MonitoringGap, stream.id).ready_at == gap.ready_at

    revision = Repo.get!(Occurrence, firing.id).gate_revision
    assert disposition(send_result(owner, 2, 10, "UNKNOWN")) == "current"
    assert MonitoringLoss.delivery_eligibility(firing, loss, tick(10_000_000)) == :eligible
    assert Repo.get!(Occurrence, firing.id).gate_revision > revision

    assert disposition(send_result(link, 5, 11, "CRIT")) == "current"

    assert Repo.get!(ResultStream, stream.id).sustain["crit"]["received_at"] ==
             Monitoring.iso(tick(11_000_000))

    refute Repo.one(Incident)
  end

  test "self references and cycles have no eligible deferral owner" do
    checks = [declaration("first", %{}), declaration("second", %{})]
    assert {:ok, _} = Monitoring.inventory(inventory(checks), @base)
    [first, second] = Repo.all(from a in Assignment, order_by: a.source_key)
    assert {:ok, _} = activate([first, second], @base)

    for assignment <- [first, second],
        do: assert(disposition(send_result(assignment, 1, 1, "OK")) == "current")

    assert disposition(ingest(deferred_report(first, 2, 2, "first"), tick(2_000_000))) ==
             "current"

    stream = Repo.get_by!(ResultStream, assignment_id: first.id)
    refute stream.current["deferral"]["owner_stream_id"]

    assert disposition(ingest(deferred_report(first, 3, 3, "second"), tick(3_000_000))) ==
             "current"

    assert disposition(ingest(deferred_report(second, 2, 4, "first"), tick(4_000_000))) ==
             "current"

    rows = Repo.all(MonitoringGap)
    rows = Enum.map(rows, &Map.put(&1.details, "since_at", Monitoring.iso(&1.since_at)))

    assert Enum.all?(Mondek.DeferredOutput.covering_until(rows, tick(4_000_000)), fn {_, value} ->
             is_nil(value)
           end)
  end

  test "previously admitted observations with legacy deferral fields replay without authority changes" do
    assert {:ok, _} = Monitoring.inventory(inventory([declaration("link", %{})]), @base)
    link = Repo.one!(Assignment)
    assert {:ok, _} = activate([link], @base)
    stamp = tick(1_000_000)
    report = sample_report(link, 1, stamp, reported("health", "OK", stamp, []))
    assert disposition(ingest(report, stamp)) == "current"
    old = put_in(report, ["results", Access.at(0), "deferral"], nil)
    stored = Repo.get!(Observation, report["id"])
    Monitoring.change(stored, %{payload: old})

    assert disposition(ingest(old, stamp)) == "duplicate"
    changed = put_in(old, ["results", Access.at(0), "deferral"], "bad")
    assert disposition(ingest(changed, stamp)) == "conflict"
    fresh_id = %{old | "id" => Ecto.UUID.generate(), "sequence" => 2}
    assert disposition(ingest(fresh_id, stamp)) == "rejected"
    assert Repo.get!(Assignment, link.id).last_sequence == 1
  end

  test "fresh owner evidence and repeated claims cannot extend the original deferral cap" do
    checks = [declaration("link", %{}), declaration("migration", %{})]
    assert {:ok, _} = Monitoring.inventory(inventory(checks), @base)
    [link, owner] = Repo.all(from a in Assignment, order_by: a.source_key)
    assert {:ok, _} = activate([link, owner], @base)
    assert disposition(send_result(link, 1, 1, "OK")) == "current"
    assert disposition(send_result(owner, 1, 1, "OK")) == "current"

    assert disposition(ingest(deferred_report(link, 2, 3, "migration"), tick(3_000_000))) ==
             "current"

    later = tick(300_000_000)
    assert {:ok, _} = activate([link, owner], later)
    assert disposition(send_result(owner, 2, 300, "OK")) == "current"
    # The owner has a prior stale-gap deadline. Only the deferred output is due.
    assert disposition(ingest(deferred_report(link, 3, 301, "migration"), tick(301_000_000))) ==
             "current"

    assert {:ok, _} = MonitoringLoss.reconcile(tick(302_000_000))

    loss = Repo.one!(MonitoringIncident)
    firing = Repo.get_by!(Occurrence, monitoring_incident_id: loss.id)
    deadline = tick(303_000_000)

    assert MonitoringLoss.delivery_eligibility(firing, loss, tick(302_000_000)) ==
             {:gated, ["deferral"], deadline}

    assert MonitoringLoss.delivery_eligibility(firing, loss, deadline) == :eligible
  end

  test "a delayed first upload cannot revive its expired deferral claim" do
    checks = [declaration("link", %{}), declaration("migration", %{})]
    assert {:ok, _} = Monitoring.inventory(inventory(checks), @base)
    [link, owner] = Repo.all(from a in Assignment, order_by: a.source_key)
    assert {:ok, _} = activate([link, owner], @base)
    assert disposition(send_result(link, 1, 1, "OK")) == "current"
    buffered = deferred_report(link, 2, 2, "migration")

    receipt = tick(310_000_000)
    assert {:ok, _} = activate([link, owner], receipt)
    assert disposition(send_result(owner, 1, 310, "OK")) == "current"
    assert disposition(ingest(buffered, receipt)) == "current"

    stream = Repo.get_by!(ResultStream, assignment_id: link.id)
    gap = Repo.get!(MonitoringGap, stream.id)
    row = Map.put(gap.details, "since_at", Monitoring.iso(gap.since_at))
    assert gap.since_at == receipt
    assert row["deferral"]["owner_assignment_id"] == owner.id
    assert Mondek.DeferredOutput.covering_until([row], receipt) == %{stream.id => nil}
  end

  test "a changed desired freshness leaves authorized continuity intact until adoption" do
    check = declaration("link", %{"sustain_seconds" => 5})
    payload = inventory([check])
    assert {:ok, _} = Monitoring.inventory(payload, @base)
    old = Repo.one!(Assignment)
    assert {:ok, _} = activate([old], @base)
    first = sample_report(old, 1, @base, reported("health", "WARN", @base, []))
    assert disposition(ingest(first, @base)) == "current"

    updated =
      payload
      |> Map.put("inventory_revision", 2)
      |> put_in(["checks", Access.at(0), "freshness_seconds"], 1)

    assert {:ok, _} = Monitoring.inventory(updated, tick(1_000_000))

    pending =
      sample_report(old, 2, tick(4_000_000), reported("health", "WARN", tick(2_000_000), []))

    assert disposition(ingest(pending, tick(4_000_000))) == "current"
    stream = Repo.one!(ResultStream)
    assert stream.sustain["warn"]["observation_id"] == first["id"]
    assert stream.current["knowledge"] == "stale"

    # The qualified previous-generation timer cannot cross the new authority fence.
    new = Repo.one!(Assignment)
    assert {:ok, _} = activate([new], tick(4_000_000))

    assert Mondek.Inspection.stream_detail(stream.id, tick(4_000_000))["qualification"]["pending"] ==
             []

    fenced =
      sample_report(old, 3, tick(5_000_000), reported("health", "WARN", tick(5_000_000), []))

    assert disposition(ingest(fenced, tick(5_000_000))) == "historical"
    assert disposition(ingest(first, tick(5_000_000))) == "duplicate"

    fresh =
      sample_report(new, 4, tick(5_000_000), reported("health", "WARN", tick(5_000_000), []))

    assert disposition(ingest(fresh, tick(5_000_000))) == "current"
    assert Repo.get!(ResultStream, stream.id).sustain["warn"]["observation_id"] == fresh["id"]
    refute Repo.one(Incident)
  end

  test "disabling sustain keeps prior qualified evidence until a fresh authorized result" do
    check = declaration("link", %{"sustain_seconds" => 5})
    payload = inventory([check])
    assert {:ok, _} = Monitoring.inventory(payload, @base)
    old = Repo.one!(Assignment)
    assert {:ok, _} = activate([old], @base)

    for {id, verdict, stamp} <- [{1, "OK", @base}, {2, "CRIT", tick(1_000_000)}] do
      assert disposition(
               ingest(
                 sample_report(old, id, stamp, reported("health", verdict, stamp, [])),
                 stamp
               )
             ) == "current"
    end

    stream = Repo.one!(ResultStream)
    assert stream.sustain["effective_health"] == "OK"

    assert {:ok, _} =
             Monitoring.inventory(
               payload
               |> Map.put("inventory_revision", 2)
               |> Map.put("checks", [declaration("link", %{})]),
               tick(2_000_000)
             )

    new = Repo.one!(Assignment)
    assert {:ok, _} = activate([new], tick(3_000_000))
    unavailable = sample_report(new, 3, tick(3_000_000), reported("health", "UNKNOWN", nil, []))
    assert disposition(ingest(unavailable, tick(3_000_000))) == "current"
    qualified = Mondek.Inspection.stream_detail(stream.id, tick(3_000_000))["qualification"]
    assert qualified["effective_health"] == "OK"
    assert qualified["pending"] == []
    refute Repo.one(Incident)

    fresh =
      sample_report(new, 4, tick(4_000_000), reported("health", "CRIT", tick(4_000_000), []))

    assert disposition(ingest(fresh, tick(4_000_000))) == "current"
    assert Repo.one!(Incident).opening_observation_id == fresh["id"]
    assert Repo.get!(ResultStream, stream.id).sustain == %{}
  end

  test "session replacement fences pending continuity while retaining qualified evidence" do
    check = declaration("link", %{"sustain_seconds" => 5})
    assert {:ok, _} = Monitoring.inventory(inventory([check]), @base)
    assignment = Repo.one!(Assignment)
    assert {:ok, _} = activate([assignment], @base)
    healthy = sample_report(assignment, 1, @base, reported("health", "OK", @base, []))
    assert disposition(ingest(healthy, @base)) == "current"

    pending =
      sample_report(
        assignment,
        2,
        tick(1_000_000),
        reported("health", "WARN", tick(1_000_000), [])
      )

    assert disposition(ingest(pending, tick(1_000_000))) == "current"
    stream = Repo.one!(ResultStream)

    session = %{"session_id" => Ecto.UUID.generate()}

    assert {:ok, _} =
             Monitoring.control(
               control(Map.merge(session, %{"boot" => 2, "prepared" => %{assignment.id => 1}})),
               tick(4_000_000)
             )

    qualified = Mondek.Inspection.stream_detail(stream.id, tick(4_000_000))["qualification"]
    assert qualified["pending"] == []
    assert qualified["effective_observation_id"] == healthy["id"]

    missing_runner =
      Mondek.OutputSustain.public(
        Repo.get!(ResultStream, stream.id),
        assignment,
        nil,
        tick(4_000_000)
      )

    assert missing_runner["pending"] == []
    assert missing_runner["effective_observation_id"] == healthy["id"]

    next =
      sample_report(
        assignment,
        3,
        tick(6_000_000),
        reported("health", "WARN", tick(6_000_000), [])
      )
      |> Map.merge(session)

    assert disposition(Monitoring.ingest(envelope([next], session), tick(6_000_000))) == "current"
    assert Repo.get!(ResultStream, stream.id).sustain["warn"]["observation_id"] == next["id"]
    refute Repo.one(Incident)
  end

  test "both retention limits preserve active candidate and effective observation references" do
    previous = Application.get_env(:mondek, :retention)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:mondek, :retention, previous),
        else: Application.delete_env(:mondek, :retention)
    end)

    check = declaration("link", %{"sustain_seconds" => 5})
    assert {:ok, _} = Monitoring.inventory(inventory([check]), @base)
    assignment = Repo.one!(Assignment)
    assert {:ok, _} = activate([assignment], @base)

    for {id, verdict} <- [{1, "OK"}, {2, "WARN"}, {3, "WARN"}, {4, "WARN"}] do
      stamp = tick(id * 1_000_000)

      assert disposition(
               ingest(
                 sample_report(assignment, id, stamp, reported("health", verdict, stamp, [])),
                 stamp
               )
             ) == "current"
    end

    stream = Repo.one!(ResultStream)

    for policy <- [
          %{receipt_days: 0, max_observations: 100},
          %{receipt_days: 7, max_observations: 1}
        ] do
      Application.put_env(:mondek, :retention, Map.put(policy, :history_days, 30))
      assert {:ok, _} = Sweeper.sweep(tick(5_000_000), 10)
      assert Repo.get!(Observation, stream.sustain["warn"]["observation_id"])
      assert Repo.get!(Observation, stream.sustain["effective_observation_id"])
      assert Repo.aggregate(Observation, :count) == 3
    end
  end

  defp defer_start(output \\ %{}) do
    check =
      declaration("link", Map.put(output, "sustain_seconds", 2))
      |> Map.put("freshness_seconds", 15)

    mode = if output["urgency"], do: :urgency_v1, else: :ordinary
    assert {:ok, _} = Inventory.reconcile(inventory([check]), @base, mode)
    assignment = Repo.one!(Assignment)
    assert {:ok, _} = activate([assignment], @base)

    for {second, health} <- [
          {0, "CRIT"},
          {2, "CRIT"},
          {3, "OK"},
          {4, "CRIT"},
          {6, "CRIT"},
          {7, "OK"},
          {8, "CRIT"}
        ] do
      assert disposition(send_result(assignment, second + 1, second, health)) == "current"
    end

    assert Repo.one!(ResultStream).flap_delivery["deferred"] == "started"
    assignment
  end

  defp replace_callback do
    original = Application.fetch_env!(:mondek, :webhook_url)
    on_exit(fn -> Application.put_env(:mondek, :webhook_url, original) end)
    Application.put_env(:mondek, :webhook_url, original <> "/replacement")
    original
  end

  defp qualified_notices(assignment, second) do
    for t <- [second, second + 1, second + 8] do
      assert disposition(send_result(assignment, t + 1, t, "CRIT")) == "current"
    end

    Repo.all(
      from o in Occurrence,
        where: o.inserted_at >= ^tick(second * 1_000_000) and not is_nil(o.incident_id)
    )
  end

  defp deferred_project(dir) do
    Mondek.NotificationFanout.configure(dir, "https://example.invalid", ~w(a b c d))
    Mondek.NotificationPolicyFixture.reset!()
    on_exit(&Mondek.NotificationPolicyFixture.reset!/0)
    runner = control()["installation_id"]

    manifest = %{
      "version" => 1,
      "operator" => %{"recipient" => "ops", "destination" => "c"},
      "defaults" => %{"warn" => "routine", "crit" => "routine"},
      "recipients" => [%{"id" => "ops", "destinations" => ~w(c d), "fallback" => "c"}],
      "mappings" => [
        %{
          "id" => "link",
          "recipient" => "ops",
          "match" => %{"kind" => "health", "runner_id" => runner, "source_id" => "network"}
        },
        %{
          "id" => "runner",
          "recipient" => "ops",
          "match" => %{"kind" => "runner", "runner_id" => runner}
        }
      ],
      "routes" => [
        %{
          "id" => "primary",
          "recipient" => "ops",
          "priority" => 1,
          "match" => %{"kind" => "health"},
          "destinations" => ["c"]
        }
      ]
    }

    install_policy(manifest, 0)
    manifest
  end

  defp install_policy(manifest, revision, opts \\ []) do
    assert {:ok, %{valid: true} = preview} =
             Mondek.NotificationProjectPreview.review(%{"manifest" => manifest})

    assert {:ok, next} =
             Mondek.NotificationPolicy.install(
               manifest,
               preview.review_token,
               revision,
               "operator",
               opts
             )

    assert next == revision + 1
  end

  defp staged_boundary(id) do
    [[event]] =
      Repo.query!(
        "SELECT event_id::text FROM notification_decision_work WHERE evidence#>>'{boundary,deferred_event_id}'=$1",
        [id]
      ).rows

    assert {:ok, staged} = Mondek.NotificationQualification.stage(event)

    for row <- Enum.sort_by(staged, & &1.destination) do
      assert {:ok, {_, attempt, bytes}} = Mondek.NotificationQualification.admit(row.id)
      assert {:ok, _} = Mondek.NotificationQualification.finish(attempt.id, :accepted)
      {row.destination, Jason.decode!(bytes)}
    end
  end

  @tag :tmp_dir
  test "a named deferred start keeps the prior route while the new failure takes the new route",
       %{tmp_dir: dir} do
    manifest = deferred_project(dir)
    assignment = defer_start()
    id = Repo.one!(ResultStream).flap_delivery["deferred_event_id"]
    assert {:ok, []} = Mondek.NotificationQualification.stage(id)
    install_policy(put_in(manifest, ["routes", Access.at(0), "destinations"], ["d"]), 1)
    assert qualified_notices(assignment, 10) != []

    assert [
             {"webhook:c", %{"kind" => "flapping_started", "flap_event" => "started"}},
             {"webhook:d", %{"kind" => "firing", "flap_event" => "active"}}
           ] = staged_boundary(id)
  end

  @tag :tmp_dir
  test "live deferred boundaries use the prior override while the firing honors source timing", %{
    tmp_dir: dir
  } do
    on_exit(fn -> Mondek.NotificationTransactions.reserve(false) end)

    project =
      deferred_project(dir)
      |> put_in(["recipients", Access.at(0), "interrupting"], ["c"])
      |> put_in(["defaults", "crit"], "immediate")

    override = %{
      "id" => "urgent",
      "priority" => 1,
      "source_id" => "network",
      "check_key" => "link",
      "crit" => "immediate"
    }

    install_policy(Map.put(project, "overrides", [override]), 1, live: true)
    assignment = defer_start(%{"urgency" => %{"crit" => "routine"}})
    id = Repo.one!(ResultStream).flap_delivery["deferred_event_id"]

    install_policy(put_in(project, ["routes", Access.at(0), "destinations"], ["d"]), 2,
      live: true
    )

    assert disposition(send_result(assignment, 11, 10, "CRIT")) == "current"

    assert [
             {"webhook:c", %{"kind" => "flapping_started", "urgency" => "immediate"}},
             {"webhook:d", %{"kind" => "firing", "urgency" => "routine"}}
           ] = staged_boundary(id)
  end

  @tag :tmp_dir
  test "a choice on the new failure cannot replace the earlier deferred boundary", %{tmp_dir: dir} do
    on_exit(fn -> Mondek.NotificationTransactions.reserve(false) end)
    project = deferred_project(dir)
    assignment = defer_start()
    id = Repo.one!(ResultStream).flap_delivery["deferred_event_id"]
    project = put_in(project, ["routes", Access.at(0), "match", "urgency"], "routine")
    install_policy(put_in(project, ["routes", Access.at(0), "destinations"], ["d"]), 1)
    assert qualified_notices(assignment, 10) != []

    [[event]] =
      Repo.query!(
        "SELECT event_id::text FROM notification_decision_work WHERE evidence#>>'{boundary,deferred_event_id}'=$1",
        [id]
      ).rows

    omit = %{"recipient" => "ops", "destination" => "d", "disposition" => "until_change"}

    group = %{
      "id" => "network",
      "routes" => ["primary"],
      "selectable" => [],
      "alternatives" => [%{"id" => "silent", "sends" => [], "omissions" => [omit]}]
    }

    assert {:ok, [boundary]} =
             Mondek.NotificationStagingWorker.stage_choices(event, [group], 0, 1)

    assert boundary.destination == "webhook:c"
    assert boundary.projection["revision"] == 1
    [[selection]] = Repo.query!("SELECT id FROM notification_selections").rows

    assert {:ok, :ok} =
             Repo.transaction(fn -> Mondek.NotificationSelection.choose!(selection, nil) end)

    assert [
             {"webhook:c", %{"kind" => "flapping_started", "flap_event" => "started"}},
             {"webhook:d", %{"kind" => "firing", "flap_event" => "active"}}
           ] = staged_boundary(id)
  end

  @tag :tmp_dir
  test "an unchanged failure keeps its deferred end only on the boundary route", %{tmp_dir: dir} do
    manifest = deferred_project(dir)
    assignment = defer_start()

    for {second, health} <- [{10, "CRIT"}, {11, "WARN"}, {3700, "CRIT"}, {3701, "CRIT"}] do
      assert disposition(send_result(assignment, second + 1, second, health)) == "current"
    end

    state = Repo.one!(ResultStream).flap_delivery
    assert state["deferred"] == "ended"
    install_policy(put_in(manifest, ["routes", Access.at(0), "destinations"], ["d"]), 1)
    assert disposition(send_result(assignment, 3703, 3702, "WARN")) == "current"

    assert [{"webhook:c", %{"kind" => "flapping_ended", "flap_event" => "ended"}}] =
             staged_boundary(state["deferred_event_id"])
  end

  @tag :tmp_dir
  test "qualification leaves the original deferred boundary with its native owner", %{
    tmp_dir: dir
  } do
    deferred_project(dir)
    assignment = defer_start()
    id = Repo.one!(ResultStream).flap_delivery["deferred_event_id"]
    assert qualified_notices(assignment, 10) != []

    assert [["firing", "started", ^id]] =
             Repo.query!("""
             SELECT evidence#>>'{boundary,kind}',evidence#>>'{boundary,flap_event}',
                    evidence#>>'{boundary,deferred_event_id}' FROM notification_decision_work
             WHERE evidence#>>'{boundary,deferred_event_id}' IS NOT NULL
             """).rows

    assert {:ok, _} = Mondek.NotificationComparison.tick()

    for job <- Repo.all(from j in Oban.Job, where: j.worker == "Mondek.NotificationComparison") do
      assert :ok = Mondek.NotificationComparison.perform(job)
    end

    assert %{
             policy_choices: %{"status" => "not_compared", "reason" => "deferred_flap_boundary"},
             comparison: [
               %{actions: [%{"status" => "not_compared", "reason" => "deferred_flap_boundary"}]}
             ]
           } = Mondek.NotificationComparison.report(id)

    assert [{"webhook:c", %{"kind" => "firing", "flap_event" => "started"}}] = staged_boundary(id)
  end

  @tag :tmp_dir
  test "deferred starts survive a reload and overlap with a newly selected firing only once", %{
    tmp_dir: dir
  } do
    Mondek.NotificationFanout.configure(dir)
    assignment = defer_start()
    state = Repo.one!(ResultStream).flap_delivery
    assert map_size(state["deferred_targets"]) == 2
    Mondek.NotificationFanout.select(~w(b c))
    notices = qualified_notices(assignment, 10) |> Enum.sort_by(& &1.destination)
    assert [a, b, c] = notices
    assert Enum.map(notices, & &1.destination) == ~w(webhook:a webhook:b webhook:c)
    assert a.payload["flapping"]["event"] == "started"
    assert b.payload["flapping"]["event"] == "started"
    assert c.payload["flapping"]["event"] == "active"
    linked = Mondek.NotificationEvent.details(state["deferred_event_id"])
    assert MapSet.new(linked, & &1["occurrence_id"]) == MapSet.new([a.id, b.id])

    [[qualified]] =
      Repo.query!(
        "SELECT id::text FROM notification_events WHERE kind='individual' AND replay_key=$1",
        [b.payload["observation_id"]]
      ).rows

    links = Mondek.NotificationEvent.details(qualified)
    assert MapSet.new(links, & &1["occurrence_id"]) == MapSet.new([b.id, c.id])
    assert a.kind == "flapping_started"
    assert b.kind == c.kind and c.kind == "firing"
    refute Repo.one!(ResultStream).flap_delivery["deferred_targets"]

    [[boundary]] =
      Repo.query!("SELECT replay_key FROM notification_events WHERE id=$1", [
        Ecto.UUID.dump!(state["deferred_event_id"])
      ]).rows

    assert boundary != b.payload["observation_id"]
    assert {:ok, _} = Mondek.RetentionSweeper.sweep(DateTime.add(@base, 90, :day))
    assert Repo.get(Observation, boundary)
  end

  @tag :tmp_dir
  test "retention protects a waiting boundary and a pause ends it without a false hold", %{
    tmp_dir: dir
  } do
    Mondek.NotificationFanout.configure(dir)
    assignment = defer_start()
    stream = Repo.one!(ResultStream)
    event = stream.flap_delivery["deferred_event_id"]
    assert Enum.all?(Mondek.NotificationEvent.details(event), &(&1["outcome"] == "deferred"))
    future = DateTime.add(@base, 90, :day)
    assert Mondek.NotificationEvent.prune!(future, 100) == 0
    adapter = Application.fetch_env!(:mondek, :notification_adapter)
    on_exit(fn -> Application.put_env(:mondek, :notification_adapter, adapter) end)
    Application.put_env(:mondek, :notification_adapter, :off)
    assert disposition(send_result(assignment, 11, 10, "CRIT")) == "current"
    links = Mondek.NotificationEvent.details(event)
    assert length(links) == 4

    assert Enum.all?(
             links,
             &(&1["outcome"] == "skipped" and &1["original_outcome"] == "deferred")
           )

    assert Mondek.NotificationEvent.prune!(future, 100) == 1
    assert Mondek.NotificationEvent.details(event) == []
  end

  @tag :tmp_dir
  test "a deferred end stays linked to the attempted receiver after two route changes", %{
    tmp_dir: dir
  } do
    Mondek.NotificationFanout.configure(dir)
    assignment = defer_start()
    assert disposition(send_result(assignment, 11, 10, "CRIT")) == "current"

    a =
      Repo.one!(
        from o in Occurrence,
          where: o.destination == "webhook:a" and o.inserted_at == ^tick(10_000_000)
      )

    assert {:ok, {_, _}} = Mondek.NotificationWorker.begin_attempt(a.id, tick(10_000_000))
    Mondek.NotificationFanout.select(["b"])

    for {second, health} <- [{11, "OK"}, {3700, "CRIT"}, {3701, "CRIT"}] do
      assert disposition(send_result(assignment, second + 1, second, health)) == "current"
    end

    state = Repo.one!(ResultStream).flap_delivery
    assert state["deferred"] == "ended"
    assert map_size(state["deferred_targets"]) == 2
    Mondek.NotificationFanout.select(~w(b c))

    [original, both, current] =
      qualified_notices(assignment, 3702) |> Enum.sort_by(& &1.destination)

    assert original.kind == "flapping_ended"
    assert both.payload["flapping"]["event"] == "ended"
    assert current.kind == "update"
    refute current.payload["flapping"]
    links = Mondek.NotificationEvent.details(state["deferred_event_id"])
    assert MapSet.new(links, & &1["occurrence_id"]) == MapSet.new([original.id, both.id])
  end

  @tag :tmp_dir
  test "legacy deferred state authorizes only the original boundary", %{tmp_dir: dir} do
    Mondek.NotificationFanout.configure(dir)
    Mondek.NotificationFanout.select(["a"])
    assignment = defer_start()
    stream = Repo.one!(ResultStream)
    [target] = Map.values(stream.flap_delivery["deferred_targets"])

    legacy =
      stream.flap_delivery
      |> Map.drop(~w(deferred_targets deferred_event_id))
      |> Map.put("deferred_target", target)

    Monitoring.change(stream, %{flap_delivery: legacy})
    Mondek.NotificationFanout.select(~w(a b))
    [a, b] = qualified_notices(assignment, 10) |> Enum.sort_by(& &1.destination)
    assert a.payload["flapping"]["event"] == "started"
    assert b.payload["flapping"]["event"] == "active"
  end

  test "a removed start webhook cannot take a newly qualified firing away from the active callback" do
    previous = Application.get_env(:mondek, :webhook)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:mondek, :webhook, previous),
        else: Application.delete_env(:mondek, :webhook)
    end)

    Application.put_env(:mondek, :webhook, %{
      active: "old",
      destinations: %{"old" => %{url: "https://old.invalid", template: nil}}
    })

    assignment = defer_start()
    Application.delete_env(:mondek, :webhook)

    pid =
      start_supervised!(
        {Bandit,
         plug: {Mondek.TestWebhook, [owner: self(), status: 204]}, port: 0, ip: {127, 0, 0, 1}}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    active = "http://127.0.0.1:#{port}/webhook"
    original = Application.fetch_env!(:mondek, :webhook_url)
    on_exit(fn -> Application.put_env(:mondek, :webhook_url, original) end)
    Application.put_env(:mondek, :webhook_url, active)
    notices = qualified_notices(assignment, 10)
    assert length(notices) == 2
    old = Enum.find(notices, &(&1.destination == "webhook:old"))
    assert old.payload["flapping"]["event"] == "started"
    assert {:error, :webhook_configuration_unavailable} = Mondek.NotificationDelivery.deliver(old)
    current = Enum.find(notices, &(&1.destination == active))
    assert current.kind == "firing"
    assert current.payload["health"] == "CRIT"
    assert current.payload["flapping"]["event"] == "active"

    job =
      Repo.one!(from j in Oban.Job, where: fragment("?->>'occurrence_id'", j.args) == ^current.id)

    assert :ok = Mondek.NotificationWorker.perform(job)
    assert_receive {:webhook, payload, true}
    assert payload == current.payload
    assert Repo.reload!(current).status == "delivered"
  end

  test "flapping ends on qualified failure without reporting the previous OK during sustain" do
    assignment = defer_start()

    for {second, health} <- [{10, "CRIT"}, {11, "OK"}, {3700, "CRIT"}, {3701, "CRIT"}] do
      assert disposition(send_result(assignment, second + 1, second, health)) == "current"
    end

    refute Repo.one!(ResultStream).flapping["active"]
    assert Repo.one!(ResultStream).flap_delivery["deferred"] == "ended"

    refute Repo.exists?(
             from o in Occurrence, where: fragment("?->'flapping'->>'event' = 'ended'", o.payload)
           )

    original = replace_callback()
    notices = qualified_notices(assignment, 3702)
    assert length(notices) == 2
    old = Enum.find(notices, &(&1.destination == original))
    assert %{"flapping" => %{"event" => "ended", "health" => "CRIT"}} = old.payload
    current = Enum.find(notices, &(&1.destination == original <> "/replacement"))
    assert current.kind == "update"
    assert current.payload["health"] == "CRIT"
    refute current.payload["flapping"]
  end

  test "a deferred end with unchanged failure stays with the boundary owner" do
    assignment = defer_start()

    for {second, health} <- [{10, "CRIT"}, {11, "WARN"}, {3700, "CRIT"}, {3701, "CRIT"}] do
      assert disposition(send_result(assignment, second + 1, second, health)) == "current"
    end

    assert Repo.one!(ResultStream).flap_delivery["deferred"] == "ended"
    original = replace_callback()

    assert disposition(send_result(assignment, 3703, 3702, "WARN")) == "current"

    assert [%{destination: ^original, kind: "flapping_ended"}] =
             Repo.all(
               from o in Occurrence,
                 where: o.inserted_at == ^tick(3702_000_000) and not is_nil(o.incident_id)
             )
  end

  test "a deferred start and new firing for the same destination share one notice" do
    assignment = defer_start()
    assert [%{kind: "firing"} = notice] = qualified_notices(assignment, 10)
    assert notice.payload["flapping"]["event"] == "started"
  end

  test "result fly-over and full page show the same qualified and raw state" do
    now = DateTime.utc_now()
    check = declaration("link", %{"sustain_seconds" => 5}) |> Map.put("freshness_seconds", 600)
    assert {:ok, _} = Monitoring.inventory(inventory([check]), now)
    assignment = Repo.one!(Assignment)
    assert {:ok, _} = activate([assignment], now)
    first = sample_report(assignment, 1, now, reported("health", "CRIT", now, []))
    assert disposition(ingest(first, now)) == "current"
    stream = Repo.one!(ResultStream)

    for path <- ["/results/#{stream.id}", "/results/#{stream.id}/full"] do
      {:ok, view, _} = live(build_conn(), path)
      assert has_element?(view, ".preview-result-measurement", "Critical")
      assert has_element?(view, "[id$='result-qualified-health']", "Awaiting qualification")
      assert has_element?(view, "[data-sustain-severity='CRIT']", "Critical · 5 s")
      assert has_element?(view, "[data-result-notifications]", "Waiting for qualification")
      assert has_element?(view, "[data-result-notifications]", "Critical needs 5 seconds")
      assert has_element?(view, "[data-result-notifications]", "No incident has qualified yet")
    end

    conn = get(build_conn(), "/api/v1/results/#{stream.id}/inspection")

    assert %{"current" => %{"health" => "CRIT"}, "qualification" => %{"effective_health" => nil}} =
             json_response(conn, 200)["data"]["stream"]
  end

  test "result fly-over and full page show the reason and exact owner of a deferral" do
    now = DateTime.utc_now()
    checks = [declaration("link", %{}), declaration("migration", %{})]
    assert {:ok, _} = Monitoring.inventory(inventory(checks), now)
    [link, owner] = Repo.all(from a in Assignment, order_by: a.source_key)
    assert {:ok, _} = activate([link, owner], now)
    result = hd(deferred_report(link, 1, 1, "migration")["results"])
    assert disposition(ingest(sample_report(link, 1, now, [result]), now)) == "current"
    assert Repo.get!(Assignment, link.id).observed_generation == nil
    stream = Repo.get_by!(ResultStream, assignment_id: link.id)

    for path <- ["/results/#{stream.id}", "/results/#{stream.id}/full"] do
      {:ok, view, _} = live(build_conn(), path)
      assert has_element?(view, "[data-output-deferral]", "Migration owns evaluation")
      assert has_element?(view, "[data-output-deferral]", "Owner check migration · output health")
    end
  end

  defp tick(microseconds), do: DateTime.add(@base, microseconds, :microsecond)

  defp send_result(assignment, sequence, seconds, health) do
    at = tick(seconds * 1_000_000)
    ingest(sample_report(assignment, sequence, at, reported("health", health, at, [])), at)
  end

  defp deferred_report(assignment, sequence, seconds, owner) do
    at = tick(seconds * 1_000_000)

    sample_report(assignment, sequence, at, [
      %{
        "key" => "health",
        "health" => "UNKNOWN",
        "summary" => "Migration owns evaluation",
        "source_at" => nil,
        "value" => nil,
        "deferral" => %{"check_key" => owner, "output_key" => "health"}
      }
    ])
  end

  defp declaration(key, attrs) do
    %{
      "key" => key,
      "label" => key,
      "definition_revision" => String.duplicate("b", 64),
      "params_owner" => "source",
      "parameter_schema" => %{"fields" => %{}},
      "params" => %{},
      "interval_seconds" => 1,
      "timeout_seconds" => 1,
      "freshness_seconds" => @vectors["qualification"]["freshness_seconds"],
      "outputs" => [
        Map.merge(
          %{
            "key" => "health",
            "label" => "Link health",
            "target" => %{"key" => key, "kind" => "host", "label" => key}
          },
          attrs
        )
      ]
    }
  end

  defp inventory(checks) do
    Map.merge(control(), %{
      "runner_label" => "Link observer",
      "source_id" => "network",
      "source_revision" => String.duplicate("a", 64),
      "inventory_revision" => 1,
      "complete" => true,
      "checks" => checks
    })
  end

  defp activate(assignments, stamp) do
    prepared = Map.new(assignments, &{&1.id, &1.desired_generation})
    Monitoring.control(control(%{"prepared" => prepared, "active" => %{}}), stamp)
  end

  defp reported(_, nil, _, _), do: []

  defp reported(key, health, source, impacts) do
    [
      %{
        "key" => key,
        "health" => health,
        "summary" => "Link sample",
        "source_at" => source && DateTime.to_iso8601(source),
        "impacts" => Enum.map(impacts, &%{"key" => &1, "label" => &1})
      }
    ]
  end

  defp sample_report(a, sequence, receipt, results, complete \\ true) do
    source = results |> List.first(%{}) |> Map.get("source_at")

    evaluation =
      if source && DateTime.after?(Monitoring.parse!(source), receipt),
        do: source,
        else: DateTime.to_iso8601(receipt)

    report(%{
      "id" => Ecto.UUID.generate(),
      "sequence" => sequence,
      "assignment_id" => a.id,
      "generation" => a.desired_generation,
      "started_at" => evaluation,
      "evaluated_at" => evaluation,
      "complete" => complete and results != [],
      "results" => results
    })
  end
end
