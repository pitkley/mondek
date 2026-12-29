# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationChoicesTest do
  use ExUnit.Case, async: true

  alias Mondek.{
    NotificationCapacity,
    NotificationDecision,
    NotificationProject,
    NotificationRoutingPreview
  }

  @example Path.expand("../../../examples/notification-urgency/choices.json", __DIR__)
  @available MapSet.new(~w(pager inbox mail on-call))
  defp group, do: ["choice_groups", Access.at(0)]
  defp alternative, do: ["alternatives", Access.at(0)]

  setup do
    m = File.read!(@example) |> Jason.decode!() |> Map.fetch!("manifest")

    selector =
      Map.put(get_in(m, group() ++ ["selectable", Access.at(0), "match"]), "output_key", "age")

    s = %{"id" => "output:one", "selector" => selector, "eligible" => true}
    %{m: m, s: s, p: compile(m)}
  end

  defp compile(m), do: NotificationProject.compile_preview!(m)

  defp compare(p, s, opts \\ []) do
    fact = %{
      "id" => "failure",
      "severity" => opts[:severity] || "CRIT",
      "supporters" => List.wrap(s)
    }

    [result] =
      NotificationDecision.compare(p, opts[:current] || p, [fact], opts[:available] || @available)

    result
  end

  test "example compares a complete substitution, delayed page and silence without native fallback for backup",
       %{p: p, s: s} do
    assert %{actions: [%{recipient: "ops"}], choice_groups: [g]} = compare(p, s)
    assert g.decision_required
    assert [%{destination: "pager", protected: true, exact_case_eligible: false}] = g.fallback

    assert [
             %{sends: [mail]},
             %{sends: [], omissions: [%{"seconds" => 1800}]},
             %{sends: [], omissions: [%{"disposition" => "until_change"}]}
           ] = g.alternatives

    assert mail.receiver_text == "Immediate requested · Routine selected"
    refute mail.exact_case_eligible
    refute mail.batch_window_seconds
    assert mail.recipient == "backup"
    assert compare(p, s, severity: "WARN").choice_groups == []
    assert compare(p, %{s | "eligible" => false}).choice_groups == []
  end

  test "missing, denied, changed and blocked supporters cannot supply group authority", %{
    p: p,
    s: s,
    m: m
  } do
    other = put_in(%{s | "id" => "output:two"}, ["selector", "output_key"], "blocked")
    block = Map.take(other["selector"], ~w(runner_id source_id check_key output_key))
    blocked = compile(Map.put(m, "intentional_blocks", [block]))
    assert compare(blocked, [s]).choice_groups == compare(blocked, [s, other]).choice_groups

    assert [%{reason: "scope_restricted", alternatives: []}] =
             compare(p, Map.put(s, "denied", ["backup"])).choice_groups

    assert %{actions: [], choice_groups: []} = compare(p, Map.put(s, "denied", ["ops"]))

    assert [%{reason: "unavailable_destination", decision_required: false}] =
             compare(p, s, available: MapSet.delete(@available, "mail")).choice_groups

    assert [%{reason: "policy_changed"}] = compare(p, s, current: blocked).choice_groups
    assert compare(p, s, available: MapSet.delete(@available, "pager")).choice_groups == []
  end

  test "a disjoint ordinary mapping cannot substitute for group authority", %{m: m, s: s} do
    other = put_in(s, ["selector", "check_key"], "archive")

    grant = %{
      "id" => "outside",
      "recipient" => "backup",
      "match" => Map.delete(other["selector"], "output_key")
    }

    p = compile(Map.update!(m, "mappings", &[grant | &1]))

    assert [%{reason: "scope_restricted", alternatives: [], selectable: []}] =
             compare(p, other).choice_groups

    assert [%{status: "ready"}] = compare(p, s).choice_groups
  end

  test "no choice for unspecified urgency, a losing rule or a single outcome", %{m: m, s: s} do
    unspecified = compile(put_in(m, ["defaults", "crit"], "unspecified"))
    assert %{actions: [%{destinations: ["inbox"]}], choice_groups: []} = compare(unspecified, s)
    stronger = %{hd(m["routes"]) | "id" => "outside", "priority" => 11}
    p = compile(Map.update!(m, "routes", &[stronger | &1]))
    assert compare(p, s).choice_groups == []

    single =
      compile(put_in(m, group(), %{"id" => "only", "routes" => ["page"], "alternatives" => []}))

    assert [%{decision_required: false, alternatives: []}] = compare(single, s).choice_groups
  end

  test "unchanged Routine action keeps grouping while a new action has no inherited window", %{
    m: m,
    s: s
  } do
    ordinary = %{"recipient" => "ops", "destination" => "inbox", "urgency" => "routine"}

    route = %{
      "id" => "routine",
      "priority" => 10,
      "recipient" => "ops",
      "match" => %{"kind" => "health", "urgency" => "routine"},
      "destinations" => ["inbox"],
      "batch" => %{"window_seconds" => 25}
    }

    alt =
      get_in(m, group() ++ alternative())
      |> Map.put("omissions", [])
      |> Map.update!("sends", &[ordinary | &1])

    p =
      m
      |> Map.put("routes", [route])
      |> put_in(group() ++ ["routes"], ["routine"])
      |> put_in(group() ++ ["alternatives"], [alt])
      |> compile()

    assert [%{fallback: [base], alternatives: [%{sends: [retained, added]}]}] =
             compare(p, s, severity: "WARN").choice_groups

    assert retained == base
    assert retained.exact_case_eligible and retained.batch_window_seconds == 25
    refute added.exact_case_eligible
    refute added.batch_window_seconds
  end

  test "reservation covers optional pages and only lost authority requires denial", %{
    s: supporter,
    m: m,
    p: p
  } do
    page = %{"recipient" => "backup", "destination" => "on-call", "urgency" => "immediate"}
    changed = put_in(m, group() ++ alternative() ++ ["sends"], [page])

    assert %{
             actions: [%{recipient: "ops"}],
             choice_groups: [
               %{alternatives: [%{sends: [%{recipient: "backup", urgency: "immediate"}]} | _]}
             ]
           } = compare(compile(changed), supporter)

    assert %{reserve: ["on-call"], deny_first: []} =
             NotificationCapacity.plan(p, compile(changed))

    moved =
      put_in(changed, group() ++ ["selectable", Access.at(0), "match", "check_key"], "archive")

    assert %{deny_first: ["backup"]} = NotificationCapacity.plan(p, compile(moved))
  end

  test "alternative-only drift is visible without inventing a routing miss", %{p: p, s: s} do
    scope = %{id: s["id"], selector: s["selector"], impacts: [], open: nil}
    assert NotificationRoutingPreview.issues(p, [scope], @available) == %{}
    missing = MapSet.delete(@available, "mail")
    assert [false] == Map.values(NotificationRoutingPreview.issues(p, [scope], missing))

    assert %{
             missed_immediate: 0,
             rows: [%{choice_groups: [%{reason: "unavailable_destination"}]}]
           } = NotificationRoutingPreview.evaluate(p, [scope], missing, 1)
  end

  test "matched selectable scope stays distinct from absent inventory", %{p: p, s: s} do
    scope = %{id: s["id"], selector: s["selector"], impacts: [], open: nil}

    for {denied, available} <- [{["backup"], @available}, {[], MapSet.delete(@available, "mail")}] do
      report =
        NotificationRoutingPreview.evaluate(p, [Map.put(scope, :denied, denied)], available, 1)

      assert %{status: "no_authorized_match"} =
               Enum.find(report.rules, &(&1.id == "restore-only"))
    end
  end

  test "one team may be selectable for disjoint urgency or severity scenarios only", %{m: m, s: s} do
    [page] = m["routes"]
    [restore] = m["choice_groups"]

    other =
      %{restore | "id" => "warning", "routes" => ["warn-route"]}
      |> put_in(["selectable", Access.at(0), "id"], "warn-only")

    both = %{m | "choice_groups" => [restore, other]}
    warn = %{page | "id" => "warn-route"}
    assert_raise ArgumentError, fn -> compile(%{both | "routes" => [page, warn]}) end
    routine = put_in(warn, ["match", "urgency"], "routine")
    p = compile(%{both | "routes" => [page, routine]})

    assert [%{id: "warning", selectable: ["backup"]}] =
             compare(p, s, severity: "WARN").choice_groups

    assert [%{id: "restore", selectable: ["backup"]}] = compare(p, s).choice_groups

    routes = [
      put_in(page, ["match", "severity"], "CRIT"),
      put_in(warn, ["match", "severity"], "WARN")
    ]

    p = compile(%{both | "routes" => routes})
    scope = %{id: s["id"], selector: s["selector"], impacts: [], open: nil}
    assert %{rows: [row]} = NotificationRoutingPreview.evaluate(p, [scope], @available, 1)
    assert "restore-only" in row.mapping_ids
    refute "warn-only" in row.mapping_ids

    # Both owners can win on one shared impact with two Immediate supporters,
    # one CRIT and one WARN. They must not compete for the same backup send.
    lead = %{
      "id" => "lead",
      "destinations" => ["lead-page"],
      "fallback" => "lead-page",
      "interrupting" => ["lead-page"]
    }

    grant = %{hd(m["mappings"]) | "id" => "lead-grant", "recipient" => "lead"}

    conflicting =
      both
      |> Map.put("routes", routes)
      |> Map.update!("recipients", &[lead | &1])
      |> Map.update!("mappings", &[grant | &1])
      |> put_in(["routes", Access.at(1), "recipient"], "lead")
      |> put_in(["routes", Access.at(1), "destinations"], ["lead-page"])
      |> update_in(
        ["choice_groups", Access.at(1), "alternatives", Access.all(), "omissions", Access.all()],
        &%{&1 | "recipient" => "lead", "destination" => "lead-page"}
      )

    assert_raise ArgumentError, "Overlapping selectable grants", fn -> compile(conflicting) end
  end

  test "preview never presents a denied baseline as executable", %{p: p, s: s} do
    scope = %{id: s["id"], selector: s["selector"], denied: ["ops"], impacts: [], open: nil}

    assert %{
             blocked: 1,
             missed_immediate: 1,
             rows: [%{status: "blocked", reason: "restricted", actions: [], choice_groups: []}]
           } =
             NotificationRoutingPreview.evaluate(p, [scope], @available, 1)
  end
end
