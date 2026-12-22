# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.RetainNotificationPolicyChoices do
  use Ecto.Migration

  def change do
    alter table(:notification_decision_work) do
      add :policy_choices, :map
    end
  end
end
