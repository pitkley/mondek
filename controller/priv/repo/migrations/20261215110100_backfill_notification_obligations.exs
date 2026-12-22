# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.BackfillNotificationObligations do
  use Ecto.Migration

  # Keep Ecto's migration lock across chunks. Each statement commits both
  # sides of the link. The partial index is the durable remaining work queue.
  @disable_ddl_transaction true

  def up, do: backfill(repo())

  defp backfill(repo) do
    result =
      repo.query!(
        """
        UPDATE occurrences SET obligation_id = id
        WHERE id IN (SELECT id FROM occurrences WHERE obligation_id IS NULL ORDER BY id LIMIT 500)
        """,
        [],
        timeout: :infinity,
        log: false
      )

    if result.num_rows > 0, do: backfill(repo)
  end
end
