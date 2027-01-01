# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationChoiceGroupTest do
  use ExUnit.Case, async: true
  alias Mondek.NotificationProject

  @scope %{
    "kind" => "health",
    "runner_id" => "9dc1b64b-712b-46c1-8c28-b16f0e2b3543",
    "source_id" => "backups"
  }

  @grant %{"id" => "backup-team", "recipient" => "backup", "match" => @scope}
  @page %{"recipient" => "ops", "destination" => "pager", "urgency" => "immediate"}
  @email %{"recipient" => "backup", "destination" => "mail", "urgency" => "routine"}
  @omit %{"recipient" => "ops", "destination" => "pager", "disposition" => "replaced"}
  @replacement %{"id" => "email", "sends" => [@email], "omissions" => [@omit]}
  @group %{
    "id" => "triage",
    "routes" => ["urgent"],
    "selectable" => [@grant],
    "alternatives" => [@replacement]
  }
  @route %{
    "id" => "urgent",
    "recipient" => "ops",
    "priority" => 1,
    "match" => %{"kind" => "health", "urgency" => "immediate"},
    "destinations" => ["pager"]
  }
  @proposal %{
    "version" => 2,
    "recipients" => [
      %{
        "id" => "ops",
        "fallback" => "pager",
        "destinations" => ["pager", "ops-mail"],
        "interrupting" => ["pager"]
      },
      %{
        "id" => "backup",
        "fallback" => "standby",
        "destinations" => ["mail", "standby"],
        "interrupting" => ["standby"]
      }
    ],
    "operator" => %{"recipient" => "ops", "destination" => "pager"},
    "mappings" => [%{"id" => "operations", "recipient" => "ops", "match" => @scope}],
    "routes" => [@route],
    "choice_groups" => [@group]
  }

  defp compile(manifest), do: NotificationProject.compile_preview!(manifest)
  defp with_group(group), do: %{@proposal | "choice_groups" => [group]}

  test "only one destination can be omitted across alternatives, with fixed sends retained" do
    inbox = %{@page | "destination" => "ops-mail"}
    route = %{@route | "destinations" => ["pager", "ops-mail"]}
    m = %{@proposal | "routes" => [route]}
    email = %{@replacement | "sends" => [inbox, @email]}

    wait = %{
      "id" => "wait",
      "sends" => [inbox],
      "omissions" => [%{@omit | "disposition" => "until_change"}]
    }

    build = fn options ->
      compile(%{m | "choice_groups" => [%{@group | "alternatives" => options}]})
    end

    assert build.([email, wait]).selected == ~w(mail ops-mail pager)
    other = %{@omit | "destination" => "ops-mail"}

    for options <- [
          [%{@replacement | "omissions" => [@omit, other]}],
          [email, %{"id" => "other", "sends" => [@page, @email], "omissions" => [other]}]
        ] do
      assert_raise ArgumentError, ~r/one baseline destination/, fn -> build.(options) end
    end
  end

  test "offline grants cannot leak into ordinary fallback or live compilation" do
    project = compile(@proposal)
    assert project.choice_groups == [@group]
    assert project.selected == ~w(mail pager)
    assert project.mappings == @proposal["mappings"]
    assert_raise ArgumentError, fn -> NotificationProject.compile!(@proposal) end
    v1 = @proposal |> Map.delete("choice_groups") |> Map.put("version", 1)
    assert compile(v1) == NotificationProject.compile!(v1)
    assert_raise ArgumentError, fn -> compile(%{@proposal | "version" => 1}) end
    assert_raise ArgumentError, fn -> compile(Map.delete(@proposal, "choice_groups")) end
  end

  test "one deterministic baseline or up to fifteen complete alternatives" do
    group = Map.delete(@group, "selectable")

    options =
      for n <- 1..15,
          do: %{
            "id" => "later-#{n}",
            "sends" => [],
            "omissions" => [Map.merge(@omit, %{"disposition" => "defer", "seconds" => n})]
          }

    for alternatives <- [[], options] do
      project = compile(with_group(%{group | "alternatives" => alternatives}))
      assert [%{"selectable" => [], "alternatives" => ^alternatives}] = project.choice_groups
    end

    silence = %{
      "id" => "silent",
      "sends" => [],
      "omissions" => [%{@omit | "disposition" => "until_change"}]
    }

    assert compile(with_group(%{group | "alternatives" => [silence]}))

    assert_raise ArgumentError, fn ->
      compile(with_group(%{group | "alternatives" => [silence | options]}))
    end
  end

  test "ungranted, duplicate, unresolved and partially accounted choices fail closed" do
    for option <-
          [
            %{@replacement | "sends" => []},
            %{@replacement | "sends" => [@email, @email]},
            %{@replacement | "sends" => [@email, @page]},
            %{@replacement | "sends" => [@page], "omissions" => []},
            %{@replacement | "sends" => [%{@page | "urgency" => "routine"}], "omissions" => []},
            %{@replacement | "sends" => [%{@email | "destination" => "unknown"}]},
            %{@replacement | "sends" => [%{@email | "recipient" => "ops"}]},
            %{@replacement | "sends" => [%{@email | "urgency" => "immediate"}]},
            %{@replacement | "omissions" => []},
            %{@replacement | "omissions" => [@omit, @omit]},
            %{@replacement | "omissions" => [%{@omit | "disposition" => "defer"}]},
            %{@replacement | "omissions" => [Map.put(@omit, "seconds", 123)]},
            %{@replacement | "id" => "fallback"},
            Map.put(@replacement, "provider", "leak"),
            nil
          ] ++
            for(
              seconds <- [0, 1.5, 86401, nil],
              do: %{
                @replacement
                | "omissions" => [
                    Map.merge(@omit, %{"disposition" => "defer", "seconds" => seconds})
                  ]
              }
            ) do
      assert_raise ArgumentError, fn ->
        compile(with_group(%{@group | "alternatives" => [option]}))
      end
    end

    for options <- [
          [@replacement, %{@replacement | "id" => "alias"}],
          [@replacement, %{@replacement | "sends" => [@email, @page], "omissions" => []}]
        ] do
      assert_raise ArgumentError, fn ->
        compile(with_group(%{@group | "alternatives" => options}))
      end
    end
  end

  test "choice ownership and grants must be unambiguous before inventory exists" do
    for manifest <- [
          with_group(%{@group | "routes" => ["unknown"]}),
          with_group(%{@group | "routes" => ["urgent", "urgent"]}),
          with_group(%{@group | "selectable" => []}),
          with_group(%{@group | "selectable" => [%{@grant | "id" => "urgent"}]}),
          with_group(%{
            @group
            | "selectable" => [put_in(@grant, ["match", "source_id"], "other")]
          }),
          %{
            @proposal
            | "mappings" => [@grant |> Map.put("id", "direct") | @proposal["mappings"]]
          },
          %{
            @proposal
            | "choice_groups" => [@group, %{@group | "id" => "second", "selectable" => []}]
          },
          %{@proposal | "routes" => [%{@route | "destinations" => ["ops-mail"]}]},
          %{@proposal | "routes" => [%{@route | "match" => %{"kind" => "health"}}]},
          %{
            @proposal
            | "routes" => [%{@route | "match" => %{"kind" => "runner", "urgency" => "immediate"}}]
          }
        ] do
      assert_raise ArgumentError, fn -> compile(manifest) end
    end
  end

  test "two baseline owners must share a scope, an urgency and a complete outcome" do
    backup = %{
      @route
      | "recipient" => "backup",
        "id" => "backup-route",
        "destinations" => ["standby"]
    }

    fixed = %{@page | "recipient" => "backup", "destination" => "standby"}
    option = %{@replacement | "sends" => [@email, fixed]}

    group = %{
      @group
      | "routes" => ["urgent", "backup-route"],
        "selectable" => [],
        "alternatives" => [option]
    }

    proposal = %{
      with_group(group)
      | "routes" => [@route, backup],
        "mappings" => [@grant | @proposal["mappings"]]
    }

    assert compile(proposal).selected == ~w(mail pager standby)

    for invalid <- [
          put_in(proposal, ["mappings", Access.at(0), "match", "check_key"], "one")
          |> put_in(["mappings", Access.at(1), "match", "check_key"], "two"),
          put_in(proposal, ["routes", Access.at(1), "match", "urgency"], "routine"),
          put_in(proposal, ["choice_groups", Access.at(0), "alternatives"], [@replacement])
        ] do
      assert_raise ArgumentError, fn -> compile(invalid) end
    end
  end
end
