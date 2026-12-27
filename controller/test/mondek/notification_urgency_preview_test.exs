# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationUrgencyPreviewTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO

  alias Mix.Tasks.Mondek.Urgency.Preview
  alias Mondek.NotificationUrgencyPreview, as: Simulation

  @fixtures Path.expand("../../../examples/notification-urgency", __DIR__)
  @policy Path.join(@fixtures, "project.json")
  @scenario Path.join(@fixtures, "scenario.json")

  defp sample, do: @scenario |> File.read!() |> Jason.decode!()
  defp project, do: @policy |> File.read!() |> Jason.decode!()

  test "offline health examples still require valid selector keys" do
    for field <- ~w(source_id check_key output_key impact_key) do
      scenario = put_in(sample(), ["facts", Access.at(0), field], String.duplicate("x", 513))
      assert_raise ArgumentError, fn -> Simulation.preview!(project(), scenario) end
    end
  end

  test "loss rules and facts require textual installation UUIDs" do
    for invalid <- ["east", "1234567890123456", String.duplicate("x", 36)] do
      policy = put_in(project(), ["loss_overrides", Access.at(0), "runner_id"], invalid)

      scenario = %{
        sample()
        | "facts" => [%{"id" => "gap", "runner_id" => invalid, "recipients" => ["database"]}]
      }

      assert_raise ArgumentError, ~r/installation UUID/, fn ->
        Simulation.preview!(policy, sample())
      end

      assert_raise ArgumentError, ~r/installation UUID/, fn ->
        Simulation.preview!(project(), scenario)
      end
    end
  end

  test "Immediate WARN warns on escalation unless CRIT is also Immediate" do
    fact = %{hd(sample()["facts"]) | "severity" => "CRIT", "recipients" => ["on-call"]}
    scenario = %{sample() | "facts" => [fact]}

    for {crit, path} <- [
          {"routine", "routine"},
          {"unspecified", "fallback"},
          {"immediate", "immediate"}
        ] do
      policy = %{"version" => 1, "defaults" => %{"warn" => "immediate", "crit" => crit}}

      assert [%{"warnings" => warnings, "routes" => [%{path: ^path}]}] =
               Simulation.preview!(policy, scenario).facts

      if crit == "immediate" do
        assert warnings == []
      else
        assert [warning] = warnings
        assert warning =~ "stop retrying"
      end
    end
  end

  test "the runnable example explains every fact and recipient, with no change to dispatch" do
    result = capture_io(fn -> Preview.run([@policy, @scenario]) end) |> Jason.decode!()
    assert result["status"] == "Preview only · not active"
    assert result["audience"] =~ "Simulated"
    facts = Map.new(result["facts"], &{&1["id"], &1})

    for {id, destinations} <- [
          {"backup-warning", ~w(db-mail duty-mail)},
          {"backup-overdue", ~w(db-mail duty-mail)},
          {"restore-warning", ~w(db-page duty-page)},
          {"restore-critical", ~w(db-mail duty-mail)},
          {"lost-last-backup", ~w(db-page duty-page)},
          {"network-down", ["duty-page"]},
          {"network-warning", ["duty-mail"]},
          {"east-missing", ["duty-page"]},
          {"audit", ["duty-inbox"]}
        ] do
      routes = facts[id]["routes"]
      assert Enum.map(routes, & &1["destination"]) == destinations
      assert Enum.all?(routes, &(&1["status"] == "direct"))
    end

    assert facts["backup-overdue"]["condition"] == facts["restore-warning"]["condition"]
    assert facts["restore-warning"]["fields"]["warn"]["rule_id"] == "restore-warning"
    assert facts["restore-warning"]["fields"]["crit"]["rule_id"] == "daily-backups"
    assert [warning] = facts["restore-critical"]["warnings"]
    assert warning =~ "stop retrying"

    assert [%{"loss" => %{"rule_id" => "east-offline"}, "protected" => true}] =
             facts["east-missing"]["routes"]

    assert facts["lost-last-backup"]["fields"]["crit"]["rule_id"] == "last-backup"

    assert [_, %{"urgency" => "immediate", "interrupting" => true}] =
             facts["lost-last-backup"]["routes"]

    assert facts["network-down"]["fields"]["crit"]["origin"] == "installation_default"
    assert [%{"path" => "fallback", "urgency" => "unspecified"}] = facts["audit"]["routes"]
  end

  test "an impact without an override leaves unspecified on the recipient fallback" do
    [_, ops] = sample()["recipients"]
    fact = Enum.find(sample()["facts"], &(&1["id"] == "lost-last-backup"))
    scenario = %{sample() | "facts" => [%{fact | "recipients" => [ops["id"]]}]}

    assert [%{"routes" => [%{destination: "duty-inbox", path: "fallback"}]}] =
             Simulation.preview!(%{"version" => 1}, scenario).facts
  end

  test "missing or noninterrupting Immediate paths are visible blocks without fallback" do
    scenario = sample()
    [db, ops] = scenario["recipients"]
    modified = [Map.delete(db, "immediate"), put_in(ops, ["immediate", "interrupting"], false)]
    preview = Simulation.preview!(project(), %{scenario | "recipients" => modified})

    assert [
             %{status: "blocked", reason: "missing_path"},
             %{status: "blocked", reason: "requires_interrupting_destination"}
           ] =
             Enum.find(preview.facts, &(&1["id"] == "restore-warning"))["routes"]
  end

  test "healthy and unknown examples never page, protected Routine remains Routine" do
    base = hd(sample()["facts"])

    facts =
      for severity <- ~w(OK UNKNOWN WARN),
          do: %{base | "severity" => severity, "id" => severity, "recipients" => ["database"]}

    scenario = put_in(sample(), ["recipients", Access.at(0), "routine", "protected"], true)

    assert [
             %{"routes" => [%{status: "no_health_page"}]},
             %{"routes" => [%{status: "no_health_page"}]},
             %{"routes" => [%{protected: true, urgency: "routine", status: "direct"}]}
           ] = Simulation.preview!(project(), %{scenario | "facts" => facts}).facts
  end

  test "reject ambiguous, malformed and unrecognized scenario input" do
    sample = sample()
    fact = hd(sample["facts"])

    for facts <- [
          [fact, fact],
          [%{fact | "recipients" => ["absent"]}],
          [Map.put(fact, "runner_id", "east")],
          [%{fact | "severity" => "err"}],
          [Map.put(fact, "output_urgency", %{"crit" => "unspecified"})]
        ] do
      assert_raise ArgumentError, fn ->
        Simulation.preview!(project(), %{sample | "facts" => facts})
      end
    end
  end

  @tag :tmp_dir
  test "command rejects duplicate fields, oversized files and private transport data without echoing contents",
       %{tmp_dir: dir} do
    path = Path.join(dir, "bad.json")
    on_exit(fn -> File.rm!(path) end)

    for content <- [
          ~s({"version":1,"defaults":{"warn":"routine","warn":"immediate"}}),
          ~s({"version":1,"token":"private-secret"}),
          "private-secret",
          String.duplicate(" ", 262_144) <> ~s({"version":1})
        ] do
      File.write!(path, content)
      error = assert_raise Mix.Error, fn -> Preview.run([path, @scenario]) end
      refute Exception.message(error) =~ "private-secret"
    end
  end
end
