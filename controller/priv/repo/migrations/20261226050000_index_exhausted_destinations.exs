# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.IndexExhaustedDestinations do
  use Ecto.Migration

  def change do
    create index(:occurrences, ["(projection->>'destination')", :id],
             name: :exhausted_routed_destinations,
             where: "status='exhausted' AND projection IS NOT NULL"
           )
  end
end
