# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationPartitionsTest do
  use ExUnit.Case, async: true
  alias Mondek.{NotificationPartitions, NotificationProject}

  @example Path.expand("../../../examples/notification-urgency/choices.json", __DIR__)
  @available MapSet.new(~w(pager inbox mail on-call audit))
  setup do
    m = File.read!(@example) |> Jason.decode!() |> Map.fetch!("manifest")
    selector = hd(hd(m["choice_groups"])["selectable"])["match"] |> Map.put("output_key", "age")
    s = %{"id" => "output:a", "selector" => selector, "eligible" => true}
    warn = %{"id" => "w", "severity" => "WARN", "supporters" => [s]}
    crit = %{"id" => "c", "severity" => "CRIT", "supporters" => [%{s | "id" => "output:b"}]}
    %{m: m, w: warn, c: crit}
  end

  defp set(facts),
    do: %{episode_id: "incident", event_ids: ["two", "one"], kind: :condition, facts: facts}

  defp plan(m, sets, rev \\ 1) do
    p = NotificationProject.compile_preview!(m)
    NotificationPartitions.plan(rev, p, p, sets, @available)
  end

  test "one vote accounts for every shared fact once, including covered warnings", %{
    m: m,
    w: w,
    c: c
  } do
    m = put_in(m, ["defaults", "warn"], "immediate")
    impact = Map.put(%{c | "id" => "i"}, "impact_key", "copies")
    event = set([w, c, impact])
    assert [plan] = plans = plan(m, [event, %{event | event_ids: ["one", "two"], facts: [c, w]}])
    assert [d] = plan.decisions
    assert d.fact_ids == ~w(c i w)
    assert d.covered_warning_ids == ["w"]
    assert plan.direct == []

    for {vote, expected} <- [{"email", "mail"}, {"bogus", "pager"}, {nil, "pager"}] do
      assert [%{sends: [%{destination: ^expected}]}] =
               NotificationPartitions.resolve(plans, %{d.key => vote})
    end

    assert [%{sends: [], selections: [%{omissions: [%{"seconds" => 1800}]}]}] =
             NotificationPartitions.resolve(plans, %{d.key => "wait"})

    assert [%{sends: [], selections: [%{omissions: [%{"disposition" => "until_change"}]}]}] =
             NotificationPartitions.resolve(plans, %{d.key => "silent"})
  end

  test "urgent warning survives routine critical, held critical and unrelated direct work", %{
    m: m,
    w: w,
    c: c
  } do
    m = Map.put(m, "defaults", %{"warn" => "immediate", "crit" => "routine"})

    assert [%{decisions: [d], direct: [%{destination: "inbox", fact_ids: ["c"]}]}] =
             plan(m, [set([w, c])])

    assert d.fact_ids == ["w"]
    assert d.covered_warning_ids == []
    held = put_in(c, ["supporters", Access.at(0), "eligible"], false)
    assert [%{decisions: [^d], direct: []}] = plan(m, [set([w, held])])
  end

  test "event, episode and generation fence votes and conflicting replays", %{m: m, c: c} do
    a = set([c])
    [first] = plan(m, [a])
    votes = %{hd(first.decisions).key => "silent"}
    sets = [a, %{a | event_ids: ["three"]}, %{a | episode_id: "later"}]
    results = NotificationPartitions.resolve(plan(m, sets), votes)
    assert length(results) == 3
    assert Enum.count(results, &(hd(&1.selections).id == "silent")) == 1

    assert [%{selections: [%{id: "fallback"}]}] =
             NotificationPartitions.resolve(plan(m, [a], 2), votes)

    assert_raise ArgumentError, fn -> plan(m, [a, set([%{c | "severity" => "WARN"}])]) end
  end

  test "withdrawing a selectable grant leaves the baseline outside the remaining menu", %{
    m: m,
    c: c
  } do
    other = %{c | "id" => "private"} |> put_in(["supporters", Access.at(0), "denied"], ["backup"])
    [plan] = plans = plan(m, [set([c, other])])
    assert [%{fact_ids: ["c"]} = choice] = plan.decisions
    assert [%{destination: "pager", fact_ids: ["private"]}] = plan.direct

    assert length(plan.actions) == 2

    assert [%{sends: [%{destination: "pager", fact_ids: ["c", "private"]}]}] =
             NotificationPartitions.resolve(plans, %{})

    assert [%{sends: [%{destination: "pager", fact_ids: ["private"]}]}] =
             NotificationPartitions.resolve(plans, %{choice.key => "silent"})
  end

  test "equivalent shared menus cannot bypass a deferred critical with a warning fallback", %{
    m: m,
    c: c,
    w: w
  } do
    [page] = m["routes"]
    [group] = m["choice_groups"]
    warn = %{page | "id" => "warning"} |> put_in(["match", "severity"], "WARN")

    other =
      %{group | "id" => "warn-group", "routes" => ["warning"]}
      |> put_in(["selectable", Access.at(0), "id"], "warn-backup")
      |> put_in(["alternatives", Access.at(1), "id"], "warn-wait")
      |> Map.update!("alternatives", &Enum.reverse/1)

    m =
      %{
        m
        | "routes" => [put_in(page, ["match", "severity"], "CRIT"), warn],
          "choice_groups" => [group, other]
      }
      |> put_in(["defaults", "warn"], "immediate")

    [p] = plans = plan(m, [set([c, w])])
    assert [choice] = p.decisions
    assert choice.group_ids == ~w(restore warn-group)
    assert choice.covered_warning_ids == ["w"]

    assert [%{sends: [], selections: [%{id: "wait", fact_ids: ["c", "w"]}]}] =
             NotificationPartitions.resolve(plans, %{choice.key => "wait"})

    votes = Map.new(p.decisions, &{&1.key, "email"})

    assert [%{sends: [%{destination: "mail", fact_ids: ["c", "w"]}]}] =
             NotificationPartitions.resolve(plans, votes)
  end

  test "disjoint team menus for a shared fact see only their own supporters", %{m: m, c: c} do
    [page] = m["routes"]
    [group] = m["choice_groups"]
    [ops, runner] = m["mappings"]
    [s] = c["supporters"]
    second = put_in(%{s | "id" => "output:other"}, ["selector", "source_id"], "other")
    other = %{page | "id" => "outside", "recipient" => "audit", "destinations" => ["audit"]}

    owner = %{
      "id" => "audit",
      "destinations" => ["audit"],
      "fallback" => "audit",
      "interrupting" => ["audit"]
    }

    grant =
      %{ops | "recipient" => "audit", "id" => "auditor"}
      |> put_in(["match", "source_id"], "other")

    quiet = %{
      "id" => "quiet",
      "sends" => [],
      "omissions" => [
        %{"recipient" => "audit", "destination" => "audit", "disposition" => "until_change"}
      ]
    }

    audit = %{"id" => "audit-choice", "routes" => ["outside"], "alternatives" => [quiet]}

    m = %{
      m
      | "recipients" => [owner | m["recipients"]],
        "routes" => [page, other],
        "mappings" => [ops, runner, grant],
        "choice_groups" => [group, audit]
    }

    [alone] = plan(m, [set([c])])
    [p] = plans = plan(m, [set([%{c | "supporters" => [s, second]}])])
    assert length(p.decisions) == 2
    [restore] = alone.decisions
    assert restore in p.decisions

    [result] = NotificationPartitions.resolve(plans, %{restore.key => "email"})
    assert Enum.sort(Enum.map(result.sends, & &1.destination)) == ~w(audit mail)
  end

  test "one complete vote replaces a page while retaining the other baseline", %{m: m, c: c} do
    [group] = m["choice_groups"]
    [ops] = m["routes"]

    second = %{
      ops
      | "recipient" => "backup",
        "id" => "backup-page",
        "destinations" => ["on-call"]
    }

    [grant] = group["selectable"]
    fixed = %{"recipient" => "backup", "destination" => "on-call", "urgency" => "immediate"}
    email = hd(group["alternatives"]) |> Map.update!("sends", &[fixed | &1])

    joint = %{
      group
      | "routes" => ["page", "backup-page"],
        "selectable" => [],
        "alternatives" => [email]
    }

    m = %{
      m
      | "routes" => [ops, second],
        "choice_groups" => [joint],
        "mappings" => [grant | m["mappings"]]
    }

    [p] = plans = plan(m, [set([c])])
    assert [choice] = p.decisions

    assert [%{sends: sends, selections: [%{omissions: [_]}]}] =
             NotificationPartitions.resolve(plans, %{choice.key => "email"})

    assert Enum.sort(Enum.map(sends, & &1.destination)) == ~w(mail on-call)

    assert [%{sends: [_, _]}] = NotificationPartitions.resolve(plans, %{choice.key => "invalid"})
    denied = put_in(c, ["supporters", Access.at(0), "denied"], ["backup"])
    assert [%{decisions: [], direct: [%{recipient: "ops"}]}] = plan(m, [set([denied])])
  end

  test "changing a visible contribution fences a previous vote", %{m: m, c: c} do
    [p] = plan(m, [set([c])])
    votes = %{hd(p.decisions).key => "silent"}
    next = put_in(c, ["supporters", Access.at(0), "incident_id"], "replacement")

    assert [%{sends: [%{destination: "pager"}]}] =
             NotificationPartitions.resolve(plan(m, [set([next])]), votes)
  end

  test "a stale silence cannot cross escalation or a fact-level impact", %{m: m, w: w} do
    m = put_in(m, ["defaults", "warn"], "immediate")
    [first] = plan(m, [set([w])])
    votes = %{hd(first.decisions).key => "silent"}

    for changed <- [%{w | "severity" => "CRIT"}, Map.put(w, "impact_key", "copies")] do
      assert [%{sends: [%{destination: "pager"}]}] =
               NotificationPartitions.resolve(plan(m, [set([changed])]), votes)
    end
  end

  test "unrelated held direct supporter cannot withdraw a team's option", %{m: m, c: c} do
    [s] = c["supporters"]

    hidden =
      put_in(%{s | "id" => "hidden", "eligible" => false}, ["selector", "source_id"], "other")

    mapping =
      %{hd(m["mappings"]) | "recipient" => "backup", "id" => "other-team"}
      |> put_in(["match", "source_id"], "other")

    m = Map.update!(m, "mappings", &[mapping | &1])
    [before] = plan(m, [set([c])])
    [after_plan] = plan(m, [set([%{c | "supporters" => [s, hidden]}])])
    assert before.decisions == after_plan.decisions

    assert NotificationPartitions.resolve([before], %{}) ==
             NotificationPartitions.resolve([after_plan], %{})
  end

  test "reject held or denied duplicates of a qualified supporter", %{m: m, c: c} do
    [s] = c["supporters"]

    for duplicate <- [%{s | "eligible" => false}, Map.put(s, "denied", ["ops"])] do
      assert_raise ArgumentError, "Conflicting snapshots for one supporter", fn ->
        plan(m, [set([%{c | "supporters" => [s, duplicate]}])])
      end
    end
  end

  test "direct and replacement mail for the same fact bypass collection together", %{m: m, w: w} do
    [s] = w["supporters"]
    second = put_in(%{s | "id" => "outside"}, ["selector", "source_id"], "other")

    mapping =
      %{hd(m["mappings"]) | "recipient" => "backup", "id" => "other-team"}
      |> put_in(["match", "source_id"], "other")

    m =
      m
      |> Map.update!("mappings", &[mapping | &1])
      |> put_in(["routes", Access.at(0), "match", "urgency"], "routine")

    [p] = plans = plan(m, [set([%{w | "supporters" => [s, second]}])])
    assert [%{sends: [_, _]}] = NotificationPartitions.resolve(plans, %{})

    assert [
             %{
               sends: [
                 %{
                   destination: "mail",
                   sources: [_, _],
                   exact_case_eligible: false,
                   fact_ids: ["w"]
                 }
               ]
             }
           ] = NotificationPartitions.resolve(plans, %{hd(p.decisions).key => "email"})
  end

  test "a shared selected email keeps both requests and covers the warning", %{m: m, c: c, w: w} do
    [page] = m["routes"]
    [group] = m["choice_groups"]
    warn = %{page | "id" => "warning"} |> put_in(["match", "urgency"], "routine")

    other =
      %{group | "id" => "warn-group", "routes" => ["warning"]}
      |> put_in(["selectable", Access.at(0), "id"], "warn-backup")

    [p] =
      plans =
      plan(%{m | "routes" => [page, warn], "choice_groups" => [group, other]}, [set([w, c])])

    assert [%{sends: [_, _]}] = NotificationPartitions.resolve(plans, %{})
    votes = Map.new(p.decisions, &{&1.key, "email"})

    assert [%{sends: [%{destination: "mail", covered_warning_ids: ["w"], sources: sources}]}] =
             NotificationPartitions.resolve(plans, votes)

    assert Enum.sort(Enum.map(sources, & &1.requested_urgency)) == ~w(immediate routine)
  end
end
