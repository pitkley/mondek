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

    oversized = %{@fact | "supporters" => contributors(5001)}

    assert {:error, :projection_too_large} =
             NotificationProjection.project(
               %{"facts" => [oversized], "purpose" => "support"},
               action(oversized, policy())
             )
  end

  defp contributors(count) do
    for i <- 1..count do
      suffix = String.pad_leading(to_string(i), 12, "0")

      %{
        @first
        | "id" => "output:41c9ee22-9179-4ba5-a6c8-" <> suffix,
          "selector" => %{
            @public
            | "check_key" => "production/datastore/replica-" <> suffix,
              "output_key" => "replication-lag"
          }
      }
    end
  end

  test "a large shared condition counts only authorized contributors and rechecks every hidden dependency" do
    sources = contributors(5000)
    hidden = put_in(@second, ["selector", "source_id"], "secret")
    {payload, manifest} = project(%{@fact | "supporters" => [hidden | sources]})
    assert %{"count" => 5000, "summary" => "5000 contributors (20 shown)"} = payload
    assert payload["contributors"] == Enum.map(Enum.take(sources, 20), & &1["selector"])
    assert length(manifest["contributors"]) == 5000
    assert manifest["supporter_ids"] == Enum.map(sources, & &1["id"])
    assert byte_size(NotificationProjection.body(payload)) < 8192
    encoded = NotificationProjection.body(manifest)
    refute encoded =~ "secret"
    manifest = Jason.decode!(encoded)
    assert NotificationProjection.permitted?(manifest, policy(), "ops", %{})

    last = List.last(sources)
    denied = %{NotificationRestrictions.scope_key(last["id"], last["selector"]) => ["ops"]}
    refute NotificationProjection.permitted?(manifest, policy(), "ops", denied)

    assert {:ok, terminal, remaining} =
             NotificationProjection.recovery(manifest, policy(), "ops", denied)

    assert terminal["contributors"] == payload["contributors"]
    assert terminal["count"] == 4999
    refute last["id"] in remaining["supporter_ids"]
    assert NotificationProjection.permitted?(remaining, policy(), "ops", denied)
    assert NotificationProjection.matches?(remaining, terminal)
  end

  test "an equal-sized change outside the excerpt changes the private scope binding only" do
    sources = contributors(21)
    {payload, manifest} = project(%{@fact | "supporters" => sources})
    changed = put_in(sources, [Access.at(-1), "selector", "check_key"], "changed")
    {^payload, replacement} = project(%{@fact | "supporters" => changed})
    assert manifest["body_sha256"] == replacement["body_sha256"]
    refute manifest["manifest_sha256"] == replacement["manifest_sha256"]
    invalid = Map.put(manifest, "contributors", replacement["contributors"])
    refute NotificationProjection.permitted?(invalid, policy(), "ops", %{})

    assert {:error, :unknown_provenance} =
             NotificationProjection.recovery(invalid, policy(), "ops", %{})
  end

  test "older complete lists still verify and may settle through a bounded recovery" do
    {payload, manifest} = project(%{@fact | "supporters" => contributors(21)})
    selectors = Enum.map(manifest["contributors"], & &1["selector"])
    full = %{payload | "contributors" => selectors, "summary" => "21 contributors"}
    digest = Base.encode16(:crypto.hash(:sha256, NotificationProjection.body(full)), case: :lower)

    prior =
      manifest
      |> Map.delete("manifest_sha256")
      |> Map.merge(%{"version" => 1, "body_sha256" => digest})

    assert NotificationProjection.permitted?(prior, policy(), "ops", %{})
    assert NotificationProjection.matches?(prior, full)
    assert {:ok, recovery, _} = NotificationProjection.recovery(prior, policy(), "ops", %{})
    assert recovery["count"] == 21
    assert length(recovery["contributors"]) == 20
  end

  test "a recovery never borrows a different origin's disclosure grant" do
    {_, first} = project(%{@fact | "supporters" => [@first]})
    {_, second} = project(%{@fact | "supporters" => [@second]})

    assert {:ok, body, _} =
             NotificationProjection.recovery(
               [first, second],
               {:origins, [policy(), nil]},
               "ops",
               %{}
             )

    assert body["contributors"] == [@public]

    assert {:error, :no_current_grant} =
             NotificationProjection.recovery(
               [first, second],
               {:origins, [policy(@private), policy(@public)]},
               "ops",
               %{}
             )
  end
end
