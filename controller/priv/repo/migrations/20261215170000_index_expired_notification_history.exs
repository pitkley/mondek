# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.IndexExpiredNotificationHistory do
  use Ecto.Migration

  # Expired failures remain outstanding while their owner is open, so both
  # partial indexes must include expired candidates.
  def up, do: replace_history_index("'delivered','superseded','suppressed','expired'")
  def down, do: replace_history_index("'delivered','superseded','suppressed'")

  defp replace_history_index(statuses) do
    drop index(:occurrences, [:inserted_at], name: :occurrences_terminal_order)

    create index(:occurrences, [:inserted_at],
             name: :occurrences_terminal_order,
             where: "status IN (#{statuses})"
           )
  end
end
