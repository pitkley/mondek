# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.IndexFlappingNotifications do
  use Ecto.Migration

  # Several stability episodes can span one unchanged incident revision.
  def change do
    drop unique_index(:occurrences, [:incident_id, :kind, :attention_revision])

    create unique_index(:occurrences, [:incident_id, :kind, :attention_revision],
             where: "kind NOT IN ('flapping_started', 'flapping_ended')"
           )

    create unique_index(
             :occurrences,
             [:incident_id, :kind, :attention_revision, "(payload->'flapping'->>'episode_id')"],
             where: "kind IN ('flapping_started', 'flapping_ended')",
             name: :one_stability_boundary_per_episode_revision
           )
  end
end
