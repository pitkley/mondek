# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.ActivateNotificationPolicy do
  use Ecto.Migration

  def change do
    alter table(:notification_policy_snapshots) do
      add :live, :boolean, null: false, default: false
    end

    create index(:occurrences, ["(projection->>'destination')"],
             name: :outstanding_immediate_destinations,
             where:
               "projection->>'delivery_class'='immediate' AND status IN ('pending','retrying','delivering')"
           )
  end
end
