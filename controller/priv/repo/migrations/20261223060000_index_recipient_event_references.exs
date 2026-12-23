# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.IndexRecipientEventReferences do
  use Ecto.Migration

  def change do
    create index(:occurrences, ["(projection->>'event')"],
             name: :occurrence_projection_event,
             where: "projection IS NOT NULL"
           )
  end
end
