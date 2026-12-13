# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.AddFlappingPolicy do
  use Ecto.Migration

  def change do
    create table(:flapping_policy, primary_key: false) do
      add :id, :integer, primary_key: true
      add :mode, :text, null: false
      add :revision, :bigint, null: false
    end

    create constraint(:flapping_policy, :global_flapping_policy,
             check:
               "id = 1 AND revision > 0 AND mode IN ('suppress_repeats', 'observe', 'notify')"
           )
  end
end
