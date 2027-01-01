# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationRoutingPreviewTest do
  use ExUnit.Case, async: true
  alias Mondek.{NotificationProject, NotificationRoutingPreview}

  @runner "41c9ee22-9179-4ba5-a6c8-d762673b5eda"
  @pair %{"kind" => "health", "runner_id" => @runner, "source_id" => "database"}
  @selector Map.merge(@pair, %{
              "check_key" => "backup.prod",
              "output_key" => "restore",
              "condition_namespace" => "infra",
              "condition_key" => "risk",
              "environment" => "prod",
              "target_kind" => "host",
              "target_key" => "server"
            })
  @scope %{id: "output:example", selector: @selector, open: nil, impacts: []}
  @page %{
    "id" => "page",
    "priority" => 1,
    "recipient" => "ops",
    "match" => %{"kind" => "health", "urgency" => "immediate"},
    "destinations" => ["pager"]
  }
  @mapping %{"id" => "database", "recipient" => "ops", "match" => @pair}
  @manifest %{
    "version" => 1,
    "defaults" => %{"warn" => "routine", "crit" => "immediate"},
    "recipients" => [
      %{
        "id" => "ops",
        "fallback" => "mail",
        "destinations" => ~w(mail pager),
        "interrupting" => ["pager"]
      },
      %{"id" => "other", "fallback" => "other", "destinations" => ["other"]}
    ],
    "operator" => %{"recipient" => "ops", "destination" => "mail"},
    "mappings" => [@mapping],
    "routes" => [@page]
  }

  defp review(changes, scopes \\ [@scope], page \\ 1) do
    project = NotificationProject.compile!(Map.merge(@manifest, changes))
    NotificationRoutingPreview.evaluate(project, scopes, MapSet.new(~w(mail pager other)), page)
  end

  test "aggregate routing keeps each visible row and each failure identity across pages" do
    scopes =
      for n <- 1..35 do
        scope = %{
          @scope
          | id: "output:#{n}",
            selector: %{@selector | "check_key" => "check-#{n}"}
        }

        case n do
          6 -> Map.put(scope, :denied, ["ops"])
          7 -> %{scope | selector: %{@selector | "source_id" => "other"}}
          8 -> Map.put(scope, :source_urgency, %{current: %{"check" => %{"warn" => "immediate"}}})
          9 -> %{scope | impacts: ["disk"]}
          _ -> scope
        end
      end

    project = NotificationProject.compile!(@manifest)
    # An unrelated block forces individual evaluation of every scope.
    individual = %{project | blocks: MapSet.new(["runner:" <> @runner])}

    for available <- [MapSet.new(~w(mail pager)), MapSet.new(~w(mail))] do
      for page <- 1..4 do
        expected = NotificationRoutingPreview.evaluate(individual, scopes, available, page)

        assert NotificationRoutingPreview.evaluate(project, scopes, available, page) ==
                 %{expected | unknown_blocks: []}
      end

      assert NotificationRoutingPreview.issues(project, scopes, available) ==
               NotificationRoutingPreview.issues(individual, scopes, available)
    end
  end

  test "repeated issue selectors preserve the last urgency across groups" do
    project = NotificationProject.compile!(@manifest)
    unmapped = put_in(@scope, [:selector, "source_id"], "unknown")

    routine =
      Map.merge(unmapped, %{
        id: "output:other",
        source_urgency: %{current: %{"check" => %{"crit" => "routine"}}}
      })

    loss = %{
      id: "runner:" <> @runner,
      selector: %{"kind" => "runner", "runner_id" => @runner},
      open: nil,
      impacts: []
    }

    available = MapSet.new(~w(mail pager other))
    issues = fn scopes -> NotificationRoutingPreview.issues(project, scopes, available) end
    refute issues.([unmapped]) == issues.([routine])

    for {first, last} <- [{routine, unmapped}, {unmapped, routine}] do
      assert issues.([first, first, loss, last, last]) == issues.([loss, last])
    end
  end

  test "off-page groups count every action toward the scenario limit" do
    assert_raise ArgumentError, ~r/100000 action scenarios/, fn ->
      review(%{}, List.duplicate(@scope, 50_001))
    end
  end

  test "batch preview distinguishes shared targets, slow publishers and unmapped outputs" do
    selector = Map.drop(@selector, ~w(condition_key condition_namespace))
    runner = Ecto.UUID.generate()
    first = Map.merge(@scope, %{selector: selector, interval_seconds: 30})

    second = %{
      first
      | id: "output:second",
        selector: %{selector | "runner_id" => runner},
        interval_seconds: 60
    }

    missing = %{first | id: "output:missing", selector: %{selector | "target_key" => "elsewhere"}}
    scopes = [first, second, missing]

    route =
      Map.merge(@page, %{
        "match" => %{"kind" => "health", "urgency" => "routine"},
        "destinations" => ["mail"],
        "batch" => %{}
      })

    grant = %{@mapping | "id" => "second", "match" => %{@pair | "runner_id" => runner}}
    host = Map.take(selector, ~w(environment target_kind target_key)) |> Map.put("host", "web-1")
    changes = %{"batch_hosts" => [host], "routes" => [route], "mappings" => [@mapping, grant]}
    project = NotificationProject.compile!(Map.merge(@manifest, changes))

    file = %{
      destinations: %{"mail" => %{type: :webhook}},
      webhook: %{destinations: %{"mail" => %{batch_renderer: "json", timeout_ms: 30000}}}
    }

    result =
      Mondek.NotificationBatchPolicy.preview(review(changes, scopes), project, scopes, file)

    assert result.batching.unmapped_targets == 1
    assert [a, b, c] = result.rows
    assert a.shared_target and b.shared_target
    refute c.shared_target
    batch = fn row -> Enum.find(row.actions, &(&1.rule_id == "page")).batch end
    refute batch.(a)["interval_exceeds_window"]
    assert batch.(b)["interval_exceeds_window"]
    assert batch.(b)["host"] == "web-1"

    assert %{bypass: nil, byte_limit: 262_144, retry_may_not_fit: true} =
             batch.(a)["paths"]["mail"]

    assert batch.(c)["paths"]["mail"].bypass == "missing_host"
  end

  test "copying source, target or condition grants no visibility to a new publisher" do
    other = %{
      @scope
      | id: "output:other",
        selector: %{@selector | "source_id" => "private-source"},
        impacts: ["private-impact"]
    }

    impersonator = %{
      @scope
      | id: "output:new",
        selector: %{@selector | "runner_id" => Ecto.UUID.generate()}
    }

    result = review(%{}, [other, @scope, impersonator])
    assert result.blocked == 2
    assert result.missed_immediate == 2

    assert [%{actions: []}, %{actions: allowed, excluded_recipients: ["other"]}, %{actions: []}] =
             result.rows

    assert allowed == hd(review(%{}).rows).actions
    assert Enum.all?(allowed, &(&1.evidence_scope == @scope.id))
    refute Jason.encode!(allowed) =~ "private"
    assert Enum.all?(allowed, &(&1.recipient == "ops"))
  end

  test "overlapping mappings select one action per recipient and no global fallback" do
    second = %{@mapping | "id" => "second", "recipient" => "other"}
    repeat = %{@mapping | "id" => "narrow", "match" => Map.put(@pair, "check_key", "backup.prod")}
    route = %{@page | "match" => %{"kind" => "health"}}

    result =
      review(%{"mappings" => [second, repeat, @mapping], "routes" => [route], "defaults" => %{}})

    assert [row] = result.rows
    assert length(row.actions) == 4

    for action <- row.actions do
      assert action.destinations == if(action.recipient == "ops", do: ["mail"], else: ["other"])
      assert action.held_destinations == []
      assert action.recovery_if_attempted == action.destinations
      assert action.exact_case_eligible
      assert is_nil(action.rule_id)
    end
  end

  test "inventory diagnostics separate future, qualified impact, shadowed and winning rules across pages" do
    future = %{@mapping | "id" => "later", "match" => Map.put(@pair, "check_key", "later")}

    impact = %{
      @page
      | "id" => "impact",
        "priority" => 5,
        "match" => Map.merge(@selector, %{"impact_key" => "last-copy", "severity" => "WARN"})
    }

    lower = %{@page | "priority" => 0, "id" => "low"}

    absent = %{
      @page
      | "id" => "absent",
        "priority" => 20,
        "match" => %{"kind" => "health", "check_key" => "later"}
    }

    override = %{
      "id" => "typo",
      "source_id" => "database",
      "check_key" => "backup.prod",
      "output_key" => "restor",
      "priority" => 1,
      "crit" => "routine"
    }

    policy = %{
      "mappings" => [future, @mapping],
      "routes" => [impact, lower, @page, absent],
      "overrides" => [override]
    }

    result = review(policy)

    assert %{
             "later" => "no_inventory",
             "absent" => "no_inventory",
             "typo" => "no_inventory",
             "impact" => "pending_impact",
             "low" => "lower_priority",
             "page" => "matched"
           } =
             Map.new(result.rules, &{&1.id, &1.status})

    assert Enum.any?(
             hd(result.rows).actions,
             &(&1.hypothetical_impact and &1.rule_id == "impact" and &1.destinations == ["pager"])
           )

    later = %{@scope | id: "output:later", selector: %{@selector | "check_key" => "later"}}
    scopes = for(i <- 1..10, do: %{@scope | id: "output:#{i}", impacts: ["last-copy"]}) ++ [later]
    second = review(policy, scopes, 2)
    assert [%{scope: "output:later"}] = second.rows

    assert Enum.all?(
             Enum.filter(second.rules, &(&1.id in ~w(later absent impact))),
             &(&1.status == "matched")
           )

    assert second.rules == review(policy, scopes, 1).rules
  end

  test "escalation that drops the page warns in inventory review" do
    assert [%{warnings: [warning]}] = review(%{"defaults" => %{"warn" => "immediate"}}).rows
    assert warning =~ "CRIT is unspecified"
  end

  test "ordinary and observed impact actions use admitted declarations beneath overrides" do
    declarations = %{
      "check" => %{"warn" => "immediate", "crit" => "immediate"},
      "output" => %{"crit" => "routine"}
    }

    scope = Map.merge(@scope, %{impacts: ["last-copy"], source_urgency: %{current: declarations}})

    rule = %{
      "id" => "risk",
      "source_id" => "database",
      "check_key" => "backup.prod",
      "output_key" => "restore",
      "impact_key" => "last-copy",
      "priority" => 2,
      "crit" => "immediate"
    }

    assert [row] = review(%{"overrides" => [rule]}, [scope]).rows
    assert row.source_urgency.current == declarations
    assert [warning] = row.warnings
    assert warning =~ "CRIT"

    assert [
             %{destinations: ["pager"], preference: %{origin: "source_check"}},
             %{destinations: ["pager"], preference: %{origin: "source_check"}},
             %{destinations: ["mail"], preference: %{origin: "source_output"}},
             %{
               destinations: ["pager"],
               preference: %{origin: "controller_override", rule_id: "risk"}
             }
           ] = row.actions
  end

  test "qualified impact changes urgency before route selection and counts actual missed pages" do
    rule = %{
      "id" => "risk",
      "source_id" => "database",
      "check_key" => "backup.prod",
      "output_key" => "restore",
      "impact_key" => "last-copy",
      "priority" => 2,
      "crit" => "immediate"
    }

    broad =
      Map.delete(rule, "impact_key")
      |> Map.merge(%{"id" => "normal", "priority" => 1, "crit" => "routine"})

    policy = %{"overrides" => [broad, rule]}
    forecast = review(policy)
    assert List.last(forecast.rules).status == "pending_impact"

    assert [
             _,
             _,
             %{destinations: ["mail"], preference: %{urgency: "routine"}},
             %{
               destinations: ["pager"],
               preference: %{urgency: "immediate"},
               hypothetical_impact: true,
               exact_case_eligible: false
             }
           ] = hd(forecast.rows).actions

    scope = %{@scope | impacts: ["last-copy"]}
    assert List.last(review(policy, [scope]).rules).status == "matched"
    bad = Map.put(policy, "routes", [%{@page | "destinations" => ["mail"]}])
    assert List.last(hd(review(bad, [scope]).rows).actions).reason == "not_interrupting"
    project = NotificationProject.compile!(Map.merge(@manifest, policy))
    missing = NotificationRoutingPreview.evaluate(project, [scope], MapSet.new(["mail"]), 1)
    assert missing.missed_immediate == 1
    assert List.last(hd(missing.rows).actions).reason == "unavailable_destination"
    assert review(Map.put(policy, "mappings", []), [scope]).missed_immediate == 1

    assert_raise ArgumentError, ~r/Tied/, fn ->
      review(%{"overrides" => [rule, %{broad | "priority" => 2}]})
    end

    assert_raise ArgumentError, ~r/output_key/, fn ->
      review(%{"overrides" => [Map.delete(rule, "output_key")]})
    end
  end

  test "an intentional exclusion follows only its exact publisher and output across stream replacement" do
    selector = hd(review(%{}).rows).block_selector
    policy = %{"intentional_blocks" => [selector]}

    replacement = %{
      @scope
      | id: "output:replacement",
        selector: %{@selector | "environment" => "new", "target_key" => "new"}
    }

    assert [%{status: "intentionally_blocked", actions: []}] = review(policy, [replacement]).rows

    for field <- Map.keys(selector) do
      other = %{replacement | selector: Map.put(@selector, field, "other")}
      assert %{excluded: 0, unknown_blocks: [^selector]} = review(policy, [other])
    end
  end

  test "winning ties block, including future overlap, but fully shadowed ties do not" do
    tied = %{@page | "id" => "tied", "match" => Map.put(@page["match"], "environment", "prod")}
    conflict = review(%{"routes" => [tied, @page]})
    assert conflict.conflicts == [["page", "tied"]]
    assert [%{actions: [_, %{status: "blocked", reason: "route_tie"}]}] = conflict.rows
    assert review(%{"routes" => [tied, @page]}, []).conflicts == conflict.conflicts
    higher = %{@page | "id" => "first", "priority" => 5}
    assert review(%{"routes" => [tied, @page, higher]}).conflicts == []
    disjoint = put_in(tied, ["match", "urgency"], "routine")
    assert review(%{"routes" => [disjoint, @page]}).conflicts == []
  end

  test "loss scopes do not inherit health authority or health urgency" do
    loss = %{"kind" => "coverage", "coverage_source_id" => "database"}
    scope = %{@scope | selector: loss, id: "coverage:database"}
    assert [%{reason: "unmapped"}] = review(%{}, [scope]).rows

    override = %{
      "id" => "coverage-rule",
      "coverage_source_id" => "database",
      "priority" => 1,
      "recipient" => "other",
      "loss" => "routine"
    }

    report = review(%{"loss_overrides" => [override]}, [scope])
    assert List.last(report.rules).status == "no_authorized_match"
    mapping = %{@mapping | "match" => loss}

    assert [
             %{
               actions: [
                 %{
                   preference: %{urgency: "unspecified"},
                   destinations: ["mail"],
                   exact_case_eligible: false
                 }
               ]
             }
           ] =
             review(%{"mappings" => [mapping]}, [scope]).rows
  end

  test "missing interrupt paths block and bounded destination ownership prevents expansion" do
    for routes <- [[], [%{@page | "destinations" => ["mail"]}]] do
      result = review(%{"routes" => routes})
      assert result.missed_immediate == 1
      assert [%{actions: [_, %{destinations: [], status: "blocked"}]}] = result.rows
    end

    destinations = ["mail", "pager" | Enum.map(1..14, &to_string/1)]
    oversized = put_in(@manifest, ["recipients", Access.at(0), "destinations"], destinations)
    assert_raise ArgumentError, ~r/exceeds 16/, fn -> review(oversized) end
  end
end
