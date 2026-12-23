# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationComparisonFixture do
  @moduledoc false
  alias Mondek.{
    NotificationPolicyFixture,
    NotificationComparison,
    NotificationPolicy,
    NotificationProjectPreview,
    Repo
  }

  import Ecto.Query

  def install!(protected_warn \\ false) do
    NotificationPolicyFixture.reset!()
    ExUnit.Callbacks.on_exit(&NotificationPolicyFixture.reset!/0)
    runner = Mondek.Fixtures.control()["installation_id"]

    health = %{
      "kind" => "health",
      "runner_id" => runner,
      "source_id" => "controller-fixture-source"
    }

    manifest = %{
      "version" => 1,
      "operator" => %{"recipient" => "ops", "destination" => "a"},
      "recipients" =>
        for(
          {name, id} <- [{"ops", "a"}, {"support", "b"}],
          do: %{"id" => name, "destinations" => [id], "fallback" => id, "interrupting" => [id]}
        ),
      "defaults" => %{"crit" => "immediate"},
      "mappings" => [
        %{"id" => "primary", "recipient" => "ops", "match" => health},
        %{"id" => "secondary", "recipient" => "support", "match" => health},
        %{
          "id" => "runner",
          "recipient" => "ops",
          "match" => %{"kind" => "runner", "runner_id" => runner}
        }
      ],
      "routes" =>
        for(
          {name, id} <- [{"ops", "a"}, {"support", "b"}],
          do: %{
            "id" => name <> "-page",
            "recipient" => name,
            "priority" => 1,
            "match" => %{"kind" => "health", "urgency" => "immediate"},
            "destinations" => [id]
          }
        )
    }

    manifest =
      if protected_warn do
        route = %{
          "id" => "protected-warning",
          "recipient" => "ops",
          "priority" => 2,
          "match" => %{"kind" => "health", "urgency" => "routine", "output_key" => "capacity"},
          "destinations" => ["a"],
          "protected" => true
        }

        manifest
        |> put_in(["defaults", "warn"], "routine")
        |> Map.update!("routes", &[route | &1])
      else
        manifest
      end

    {:ok, %{valid: true} = preview} = NotificationProjectPreview.review(%{"manifest" => manifest})
    {:ok, 1} = NotificationPolicy.install(manifest, preview.review_token, 0, "operator")
  end

  def compare! do
    {:ok, n} = NotificationComparison.tick()
    true = n > 0

    jobs =
      Repo.all(
        from j in Oban.Job,
          where: j.worker == "Mondek.NotificationComparison",
          order_by: [desc: j.id],
          limit: ^n
      )

    for job <- jobs, do: :ok = NotificationComparison.perform(job)
  end
end
