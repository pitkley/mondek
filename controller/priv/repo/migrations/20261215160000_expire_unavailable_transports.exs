# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.ExpireUnavailableTransports do
  use Ecto.Migration

  def change do
    alter table(:occurrences) do
      add :transport_expires_at, :utc_datetime_usec
    end

    alter table(:correlation_batches) do
      add :transport_expires_at, :utc_datetime_usec
    end
  end
end
