# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.FenceNotificationActivation do
  use Ecto.Migration

  def change do
    create table(:notification_activation, primary_key: false) do
      add :singleton, :boolean, primary_key: true, default: true
      add :generation, :bigint, null: false, default: 0
      add :file_revision, :bigint
      add :routing, :map, null: false, default: %{}
      add :mailboxes, :map, null: false, default: %{}
    end

    create constraint(:notification_activation, :singleton_activation, check: "singleton")

    execute "INSERT INTO notification_activation DEFAULT VALUES",
            "DELETE FROM notification_activation"
  end
end
