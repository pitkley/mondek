# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationDecisionTest do
  use ExUnit.Case, async: true
  alias Mondek.{NotificationDecision, NotificationProject, NotificationRoutingPreview}

  @runner "41c9ee22-9179-4ba5-a6c8-d762673b5eda"
  @source %{"kind" => "health", "runner_id" => @runner, "source_id" => "system"}
  @routine %{
    "id" => "a",
    "selector" => Map.merge(@source, %{"check_key" => "one", "output_key" => "age"}),
    "eligible" => true
  }
  @urgent %{
    "id" => "private-stream",
    "selector" => Map.merge(@source, %{"check_key" => "private-db", "output_key" => "age"}),
    "eligible" => true
  }
  @warn %{"id" => "warning", "severity" => "WARN", "supporters" => [@routine, @urgent]}
  @override %{
    "id" => "private-policy",
    "source_id" => "system",
    "check_key" => "private-db",
    "priority" => 1,
    "warn" => "immediate"
  }
  @page %{
    "id" => "page",
    "priority" => 10,
    "recipient" => "ops",
    "match" => %{"kind" => "health", "urgency" => "immediate"},
    "destinations" => ["pager"]
  }
  @grant %{"id" => "all", "recipient" => "ops", "match" => @source}
  @limited %{
    "id" => "partial",
    "recipient" => "reports",
    "match" => Map.put(@source, "check_key", "one")
  }
  @available MapSet.new(~w(pager mail inbox))
  @manifest %{
    "version" => 1,
    "recipients" => [
      %{
        "id" => "ops",
        "destinations" => ~w(mail pager),
        "interrupting" => ["pager"],
        "fallback" => "mail"
      },
      %{"id" => "reports", "destinations" => ["inbox"], "fallback" => "inbox"}
    ],
    "operator" => %{"recipient" => "ops", "destination" => "mail"},
    "defaults" => %{"warn" => "routine", "crit" => "routine"},
    "overrides" => [@override],
    "mappings" => [@grant, @limited],
    "routes" => [@page]
  }

  defp project(changes \\ %{}), do: NotificationProject.compile!(Map.merge(@manifest, changes))

  defp decide(facts, project \\ project()),
    do: NotificationDecision.evaluate(project, project, facts, @available)

  test "health scheduling considers all mapped supporters and shares impact precedence" do
    supporter = @urgent |> Map.put("eligible", false) |> Map.put("impact_key", "write")
    fact = %{@warn | "supporters" => [@routine, supporter]}
    evidence = %{"facts" => [%{@warn | "supporters" => [@routine]}, fact]}
    immediate = &NotificationDecision.immediate_health?/2
    assert immediate.(project(), evidence)
    refute immediate.(project(%{"mappings" => [@limited]}), evidence)
    refute immediate.(project(), Map.put(evidence, "purpose", "closure"))
    refute immediate.(project(), Map.put(evidence, "boundary", %{"kind" => "flapping_recovery"}))
    refute immediate.(project(), %{"facts" => [%{@warn | "severity" => "OK"}]})

    override = Map.merge(@override, %{"output_key" => "age", "impact_key" => "write"})
    impact = project(%{"overrides" => [override]})
    assert immediate.(impact, evidence)
    refute immediate.(impact, %{"facts" => [@warn]})
  end

  test "only authorized, eligible contributors compete for the same fact" do
    assert [ops, reports] = decide([@warn])

    assert %{
             recipient: "ops",
             preference: %{urgency: "immediate", rule_id: "private-policy"},
             supporter_ids: ["a", "private-stream"],
             destinations: ["pager"],
             rule_id: "page"
           } = ops

    refute ops.exact_case_eligible

    assert %{
             recipient: "reports",
             preference: %{urgency: "routine"},
             supporter_ids: ["a"],
             destinations: ["inbox"]
           } = reports

    refute Jason.encode!(reports) =~ "private"
    only = %{@warn | "supporters" => [@routine]}
    assert [routine, ^reports] = decide([only])
    assert routine.destinations == ["mail"]
    assert routine.exact_case_eligible

    for changes <- [%{"eligible" => false}, %{"denied" => ["ops"]}] do
      partial = %{@warn | "supporters" => [Map.merge(@urgent, changes), @routine]}
      assert [narrowed, ^reports] = decide([partial])
      assert Map.delete(narrowed, :gate_supporter_ids) == Map.delete(routine, :gate_supporter_ids)

      assert narrowed.gate_supporter_ids ==
               if(changes["denied"], do: ["a"], else: ["a", "private-stream"])
    end

    hidden = %{@warn | "supporters" => [Map.put(@urgent, "denied", ["ops"])]}
    assert decide([hidden]) == []
    held = %{@warn | "supporters" => [%{@urgent | "eligible" => false}]}

    assert [
             %{
               status: "held",
               preference: nil,
               supporter_ids: [],
               gate_supporter_ids: ["private-stream"],
               destinations: []
             }
           ] =
             decide([held])
  end

  test "separate severities and impact supporters cannot produce an invented Immediate CRIT" do
    crit = %{@warn | "id" => "crit", "severity" => "CRIT", "supporters" => [@routine]}
    warn = %{@warn | "supporters" => [@urgent]}
    assert [critical, _, warning] = decide([warn, crit])

    assert %{severity: "CRIT", preference: %{urgency: "routine"}, destinations: ["mail"]} =
             critical

    assert %{severity: "WARN", preference: %{urgency: "immediate"}, destinations: ["pager"]} =
             warning

    impact = %{
      "id" => "shared-impact",
      "impact_key" => "backup",
      "supporters" => [
        Map.put(@routine, "severity", "CRIT"),
        Map.put(@urgent, "severity", "WARN")
      ]
    }

    assert [
             %{severity: "WARN", destinations: ["pager"]},
             %{severity: "CRIT", destinations: ["inbox"]}
           ] =
             decide([impact])
  end

  test "qualified impact and availability agree with inventory preview for that supporter" do
    rule =
      Map.merge(@override, %{
        "output_key" => "age",
        "impact_key" => "critical-copy",
        "crit" => "immediate"
      })

    project = project(%{"overrides" => [rule]})
    fact = %{@warn | "severity" => "CRIT", "supporters" => [@urgent]}
    assert [%{destinations: ["mail"]}] = decide([fact], project)
    impact = Map.put(fact, "impact_key", "critical-copy")

    scope = %{
      id: @urgent["id"],
      selector: @urgent["selector"],
      open: nil,
      impacts: ["critical-copy"]
    }

    for available <- [@available, MapSet.delete(@available, "pager")] do
      [decision] = NotificationDecision.evaluate(project, project, [impact], available)
      [row] = NotificationRoutingPreview.evaluate(project, [scope], available, 1).rows

      preview =
        Enum.find(row.actions, &(&1.severity == "CRIT" and &1.impact_key == "critical-copy"))

      assert Map.take(decision, Map.keys(preview)) == Map.take(preview, Map.keys(decision))
      assert decision.intended_destinations == ["pager"]
      assert decision.preference.urgency == "immediate"
    end
  end

  test "current policy may narrow authority but cannot reroute or expand pinned facts" do
    restricted = project(%{"mappings" => [@limited]})
    assert [_, reports] = decide([@warn])
    assert [^reports] = NotificationDecision.evaluate(project(), restricted, [@warn], @available)
    assert [^reports] = NotificationDecision.evaluate(restricted, project(), [@warn], @available)
    assert [] == NotificationDecision.evaluate(project(), nil, [@warn], @available)
    assert [] == NotificationDecision.evaluate(nil, project(), [@warn], @available)
    rerouted = project(%{"overrides" => [], "routes" => []})

    assert NotificationDecision.evaluate(project(), rerouted, [@warn], @available) ==
             decide([@warn])

    block = Map.delete(@urgent["selector"], "kind")
    denied = project(%{"intentional_blocks" => [block]})

    assert [%{destinations: ["mail"]}, ^reports] =
             NotificationDecision.evaluate(project(), denied, [@warn], @available)

    moved = put_in(project(), [:endpoints, "pager"], "reports")

    assert [%{status: "blocked", reason: "unavailable_destination", destinations: []}, ^reports] =
             NotificationDecision.evaluate(project(), moved, [@warn], @available)
  end

  test "shared routes resolve once, block cross-supporter ties and ignore input order" do
    a = %{@page | "id" => "a", "match" => %{"kind" => "health", "check_key" => "one"}}
    b = %{@page | "id" => "b", "match" => %{"kind" => "health", "check_key" => "private-db"}}
    rules = project(%{"routes" => [b, a], "overrides" => []})

    assert [%{status: "blocked", reason: "route_tie", conflicts: ["a", "b"]}, _] =
             expected = decide([@warn], rules)

    reversed = %{@warn | "supporters" => Enum.reverse(@warn["supporters"])}
    assert expected == decide([reversed], rules)
    assert [%{rule_id: "b"}, _] = decide([@warn], project(%{"routes" => [b, a]}))
    highest = project(%{"routes" => [a, %{b | "priority" => 11}], "overrides" => []})
    assert [%{rule_id: "b"}, _] = decide([@warn], highest)
  end

  test "loss uses independent grants, block identities and recipient-specific urgency" do
    selector = %{"kind" => "runner", "runner_id" => @runner}
    mapping = %{@grant | "match" => selector}
    page = put_in(@page, ["match", "kind"], "runner")

    loss = %{
      "id" => "lost",
      "priority" => 1,
      "runner_id" => @runner,
      "recipient" => "ops",
      "loss" => "immediate"
    }

    settings = %{
      "mappings" => [mapping, %{@limited | "match" => selector}],
      "routes" => [page],
      "loss_overrides" => [loss]
    }

    fact = %{"id" => "gap", "supporters" => [%{@routine | "selector" => selector}]}
    assert decide([fact]) == []

    assert [
             %{destinations: ["pager"], severity: nil},
             %{destinations: ["inbox"], preference: %{urgency: "unspecified"}}
           ] =
             decide([fact], project(settings))

    assert decide(
             [fact],
             project(Map.put(settings, "intentional_blocks", ["runner:" <> @runner]))
           ) == []
  end
end
