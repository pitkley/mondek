# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.CoordinateRoutedEnvelopes do
  use Ecto.Migration

  def change do
    alter table(:notification_envelope_members) do
      add :leader_job_id, :bigint
      add :retry_at, :utc_datetime_usec
    end
  end
end
