# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationProjectionTest do
  use ExUnit.Case, async: true

  alias Mondek.{
    NotificationDecision,
    NotificationProject,
    NotificationProjection,
    NotificationRestrictions
  }

  @runner "41c9ee22-9179-4ba5-a6c8-d762673b5eda"
  @source %{"kind" => "health", "runner_id" => @runner, "source_id" => "storage"}
  @public Map.merge(@source, %{"check_key" => "one", "output_key" => "age"})
  @private %{@public | "check_key" => "secret-db"}
  @first %{"id" => "output:a", "selector" => @public, "eligible" => true}
  @second %{"id" => "output:b", "selector" => @private, "eligible" => true}
  @fact %{"id" => "fact", "severity" => "WARN", "supporters" => [@first, @second]}

  defp policy(selector \\ @source, blocks \\ []) do
    NotificationProject.compile!(%{
      "version" => 1,
      "operator" => %{"recipient" => "ops", "destination" => "mail"},
      "recipients" => [%{"id" => "ops", "destinations" => ["mail"], "fallback" => "mail"}],
      "mappings" => [%{"id" => "grant", "recipient" => "ops", "match" => selector}],
      "routes" => [],
      "intentional_blocks" => blocks
    })
  end

  defp action(fact, project) do
    [choice] = NotificationDecision.evaluate(project, project, [fact], MapSet.new(["mail"]))
    Jason.decode!(Jason.encode!(choice))
  end

  defp project(fact, project \\ policy()) do
    evidence = %{
      "facts" => [fact],
      "purpose" => "support",
      "label" => "secret-label",
      "link" => "secret-url"
    }

    assert {:ok, payload, manifest} =
             NotificationProjection.project(evidence, action(fact, project))

    assert NotificationProjection.permitted?(manifest, project, "ops", %{})
    assert NotificationProjection.matches?(manifest, NotificationProjection.body(payload))
    {payload, manifest}
  end

  test "a second publisher, hidden check and held contributor cannot influence the projected body" do
    {only, _} = project(%{@fact | "supporters" => [@first]})

    for change <- [%{"runner_id" => Ecto.UUID.generate()}, %{"source_id" => "secret-source"}] do
      hidden = Map.update!(@second, "selector", &Map.merge(&1, change))
      {^only, _} = project(%{@fact | "supporters" => [@first, hidden]})
    end

    {^only, _} = project(@fact, policy(@public))
    {^only, _} = project(%{@fact | "supporters" => [@first, %{@second | "eligible" => false}]})
    assert only["count"] == 1
    refute NotificationProjection.body(only) =~ "secret"
  end

  test "every dependency of the frozen count must still be authorized, even when one member remains" do
    {payload, manifest} = project(@fact)
    assert payload["count"] == 2
    assert payload["summary"] == "2 contributors"
    blocked = Map.take(@private, ~w(runner_id source_id check_key output_key))
    denied = %{NotificationRestrictions.scope_key("output:b", @private) => ["ops"]}

    for {current, restrictions} <- [
          {policy(@public), %{}},
          {policy(@source, [blocked]), %{}},
          {policy(), denied}
        ] do
      refute NotificationProjection.permitted?(manifest, current, "ops", restrictions)

      assert {:ok, terminal, recovery} =
               NotificationProjection.recovery(manifest, current, "ops", restrictions)

      assert NotificationProjection.permitted?(recovery, current, "ops", restrictions)
      assert terminal["contributors"] == [@public]
      assert terminal["summary"] == "1 contributor"
      refute NotificationProjection.body(terminal) =~ "secret"
      refute NotificationProjection.matches?(manifest, terminal)
    end

    for current <- [nil, policy()] do
      assert {:error, :no_current_grant} =
               NotificationProjection.recovery(manifest, current, "ops", %{"*" => ["ops"]})
    end

    assert {:error, :unknown_provenance} =
             NotificationProjection.recovery(manifest, policy(), "other", %{})
  end

  test "terminal scope unites attempted contributors and never borrows a revoked fact ID" do
    {_, private} = project(%{@fact | "id" => "secret-fact", "supporters" => [@second]})
    {_, public} = project(%{@fact | "supporters" => [@first]})
    attempts = [private, public, public]

    assert {:ok, %{"count" => 2}, _} =
             NotificationProjection.recovery(attempts, policy(), "ops", %{})

    assert {:ok, visible, manifest} =
             NotificationProjection.recovery(attempts, policy(@public), "ops", %{})

    assert visible["count"] == 1
    refute NotificationProjection.body(visible) =~ "secret"
    assert NotificationProjection.permitted?(manifest, policy(@public), "ops", %{})

    assert {:error, :unknown_provenance} =
             NotificationProjection.recovery([public, %{}], policy(), "ops", %{})
  end

  test "an impact and a severity change are visible once per actual contributor at the flap boundary" do
    fact = %{
      @fact
      | "severity" => "CRIT",
        "supporters" => [@first, Map.put(@first, "impact_key", "no-copy")]
    }

    boundary = %{
      "kind" => "flapping_started",
      "flap_event" => "started",
      "deferred_event_id" => "secret"
    }

    evidence = %{"facts" => [fact], "purpose" => "mixed_boundary", "boundary" => boundary}

    assert {:ok, payload, manifest} =
             NotificationProjection.project(evidence, action(fact, policy()))

    assert %{
             "count" => 1,
             "health" => "CRIT",
             "kind" => "flapping_started",
             "impacts" => [%{"key" => "no-copy"}]
           } = payload

    refute NotificationProjection.body(payload) =~ "secret"

    assert {:ok, %{"health" => "OK", "kind" => "flapping_recovery", "impacts" => []}, _} =
             NotificationProjection.recovery(manifest, policy(), "ops", %{}, "flapping_recovery")
  end

  test "runner and coverage scopes do not imply target health or grant one another" do
    runner = %{"kind" => "runner", "runner_id" => @runner}
    coverage = %{"kind" => "coverage", "coverage_source_id" => "inventory"}

    for {id, scope, other} <- [
          {"runner:" <> @runner, runner, coverage},
          {"coverage:inventory", coverage, runner}
        ] do
      fact = %{
        "id" => "interruption",
        "supporters" => [%{"id" => id, "selector" => scope, "eligible" => true}]
      }

      project = policy(scope)

      assert {:ok, %{"incident_type" => "monitoring_loss", "health" => nil}, manifest} =
               NotificationProjection.project(
                 %{"facts" => [fact], "purpose" => "interruption"},
                 action(fact, project)
               )

      assert NotificationProjection.permitted?(manifest, project, "ops", %{})
      refute NotificationProjection.permitted?(manifest, policy(other), "ops", %{})
      refute NotificationProjection.permitted?(manifest, project, "ops", %{id => ["ops"]})

      assert {:ok, %{"health" => nil}, _} =
               NotificationProjection.recovery(
                 manifest,
                 project,
                 "ops",
                 %{},
                 "monitoring_restored"
               )
    end
  end

  test "unknown provenance, byte drift and excessive evidence fail closed" do
    {payload, manifest} = project(@fact)
    refute NotificationProjection.matches?(manifest, Map.put(payload, "link", "secret-url"))

    for broken <- [
          nil,
          %{},
          Map.delete(manifest, "version"),
          Map.put(manifest, "contributors", []),
          Map.put(manifest, "body_sha256", "stale"),
          Map.put(manifest, "supporter_ids", ["output:a"])
        ] do
      refute NotificationProjection.permitted?(broken, policy(), "ops", %{})

      assert {:error, :unknown_provenance} =
               NotificationProjection.recovery(broken, policy(), "ops", %{})
    end

    many =
      for i <- 1..2500,
          do: %{
            @first
            | "id" => "output:#{i}",
              "selector" => %{@public | "check_key" => "volume-#{i}"}
          }

    oversized = %{@fact | "supporters" => many}

    assert {:error, :projection_too_large} =
             NotificationProjection.project(
               %{"facts" => [oversized], "purpose" => "support"},
               action(oversized, policy())
             )
  end
end
