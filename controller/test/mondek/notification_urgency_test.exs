# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationUrgencyTest do
  use ExUnit.Case, async: true
  alias Mondek.NotificationUrgency, as: Urgency

  @east "41c9ee22-9179-4ba5-a6c8-d762673b5eda"
  @west "5b360421-0c53-47c9-a39e-11b159d65761"
  @fact %{"source_id" => "backup", "check_key" => "daily.prod", "output_key" => "age"}
  @check %{
    "id" => "daily",
    "source_id" => "backup",
    "check_key" => "daily.prod",
    "priority" => 10,
    "warn" => "routine"
  }
  @output Map.merge(@check, %{
            "id" => "age",
            "output_key" => "age",
            "priority" => 5,
            "warn" => "immediate",
            "crit" => "unspecified"
          })
  @project %{
    "version" => 1,
    "defaults" => %{"crit" => "immediate"},
    "overrides" => [@output, @check]
  }

  test "no project preserves installation selection, empty project has no preference" do
    assert Urgency.health(nil, @fact) == :installation
    assert Urgency.loss(nil, %{"runner_id" => @east}, "ops") == :installation
    empty = Urgency.compile!(%{"version" => 1})

    assert Urgency.health(empty, @fact)["crit"] == %{
             origin: "unspecified",
             urgency: "unspecified"
           }
  end

  test "admitted keys match literally while policy selectors remain strict" do
    policy = Urgency.compile!(@project)

    for field <- ~w(source_id check_key output_key) do
      padded = @fact[field] <> String.duplicate(" ", 600)
      fact = Map.put(@fact, field, padded)

      assert %{urgency: "immediate", origin: "installation_default"} =
               Urgency.health(policy, fact)["crit"]

      assert_raise ArgumentError, ~r/Expected a nonempty/, fn ->
        Urgency.compile!(%{@project | "overrides" => [Map.put(@output, field, padded)]})
      end
    end
  end

  test "resolve fields independently across runners, without prefix expansion" do
    for rules <- [[@check, @output], [@output, @check]], runner <- [@east, @west] do
      policy = Urgency.compile!(%{@project | "overrides" => rules})
      check = %{"warn" => "routine", "crit" => "routine"}
      output = %{"warn" => "immediate", "crit" => "immediate"}

      assert %{
               "warn" => %{
                 origin: "controller_override",
                 rule_id: "daily",
                 urgency: "routine",
                 priority: 10
               },
               "crit" => %{origin: "controller_override", rule_id: "age", urgency: "unspecified"}
             } = Urgency.health(policy, Map.put(@fact, "runner_id", runner), check, output)

      for other <- [
            %{"source_id" => "another"},
            %{"check_key" => "daily"},
            %{"check_key" => "daily.prod.eu"}
          ] do
        fact = Map.merge(@fact, other)

        assert Urgency.health(policy, fact, check, %{"warn" => "immediate"}) == %{
                 "warn" => %{origin: "source_output", urgency: "immediate"},
                 "crit" => %{origin: "source_check", urgency: "routine"}
               }
      end

      assert %{origin: "installation_default", urgency: "immediate"} =
               Urgency.health(policy, %{@fact | "output_key" => "size"})["crit"]
    end
  end

  test "reject only winning ties per field, including overlap with a broader selector" do
    tied = %{@output | "priority" => 10}

    assert_raise ArgumentError, ~r/Tied winning warn/, fn ->
      Urgency.compile!(%{@project | "overrides" => [@check, tied]})
    end

    for third <- [
          %{@check | "id" => "higher", "priority" => 11},
          %{@output | "id" => "higher", "priority" => 11}
        ] do
      project = Urgency.compile!(%{@project | "overrides" => [@check, tied, third]})
      assert Urgency.health(project, @fact)["warn"].rule_id == "higher"
    end

    assert Urgency.compile!(%{@project | "overrides" => [@check, Map.delete(tied, "warn")]})
  end

  test "loss is independent of health, qualified by scope type and recipient" do
    general = %{"id" => "runner", "priority" => 1, "runner_id" => @east, "loss" => "immediate"}

    specific =
      Map.merge(general, %{
        "id" => "ops",
        "priority" => 2,
        "recipient" => "ops",
        "loss" => "unspecified"
      })

    source = %{
      "id" => "source",
      "priority" => 1,
      "coverage_source_id" => @east,
      "loss" => "routine"
    }

    policy =
      Map.merge(@project, %{
        "loss_overrides" => [specific, general, source],
        "defaults" => %{"loss" => "routine", "crit" => "immediate"}
      })

    project = Urgency.compile!(policy)

    for {fact, recipient, rule, level} <- [
          {%{"runner_id" => String.upcase(@east)}, "db", "runner", "immediate"},
          {%{"runner_id" => @east}, "ops", "ops", "unspecified"},
          {%{"coverage_source_id" => @east}, "ops", "source", "routine"}
        ] do
      assert %{rule_id: ^rule, urgency: ^level} = Urgency.loss(project, fact, recipient)
    end

    assert %{origin: "installation_default", urgency: "routine"} =
             Urgency.loss(project, %{"runner_id" => @west}, "ops")

    assert_raise ArgumentError, ~r/Expected an ID/, fn ->
      Urgency.compile!(%{policy | "loss_overrides" => [%{specific | "recipient" => "ops team"}]})
    end

    assert_raise ArgumentError, ~r/Tied winning loss/, fn ->
      Urgency.compile!(%{policy | "loss_overrides" => [general, %{specific | "priority" => 1}]})
    end
  end

  test "malformed policies cannot silently inherit or change scope" do
    for bad <- [
          %{"version" => 2},
          %{"version" => 1.0},
          %{"defaults" => %{"critical" => "routine"}},
          %{"overrides" => [@check, @check]},
          %{"overrides" => [Map.delete(@check, "warn")]},
          %{"overrides" => [%{@check | "warn" => nil}]},
          %{"overrides" => [%{@output | "output_key" => ""}]},
          %{
            "loss_overrides" => [
              %{
                "id" => "loss",
                "priority" => 1,
                "loss" => "routine",
                "runner_id" => "a",
                "coverage_source_id" => "b"
              }
            ]
          }
        ] do
      assert_raise ArgumentError, fn -> Urgency.compile!(Map.merge(@project, bad)) end
    end
  end
end
