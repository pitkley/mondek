# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.VerifyEndpointOwnership do
  use Ecto.Migration

  # Upgrade offline, under Ecto's migration lock. No writes to historical
  # evidence. Only advance the durable keyset cursor after a complete page.
  @disable_ddl_transaction true

  def up do
    db = repo()

    db.query!("""
    CREATE TABLE IF NOT EXISTS notification_ownership_check (
      singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
      cursor_id uuid, messages bigint NOT NULL DEFAULT 0, roots bigint NOT NULL DEFAULT 0
    )
    """)

    db.query!("INSERT INTO notification_ownership_check DEFAULT VALUES ON CONFLICT DO NOTHING")

    # The validated reverse FK ensures every obligation appears as a message
    # ID in the scan. Count roots and validate both directions on each page.
    for {source, column, target} <- [
          {"occurrences", "obligation_id", "notification_obligations"},
          {"notification_obligations", "id", "occurrences"}
        ] do
      unless db.query!(
               """
               SELECT 1 FROM pg_constraint c
               JOIN pg_attribute s ON s.attrelid=c.conrelid AND c.conkey=ARRAY[s.attnum]
               JOIN pg_attribute t ON t.attrelid=c.confrelid AND c.confkey=ARRAY[t.attnum]
               WHERE c.contype='f' AND c.convalidated AND c.conrelid=$1::text::regclass
                 AND s.attname=$2 AND c.confrelid=$3::text::regclass AND t.attname='id'
               """,
               [source, column, target]
             ).num_rows > 0,
             do: raise("missing validated notification ownership foreign key")
    end

    unless db.query!("""
           SELECT 1 FROM pg_index
           WHERE indexrelid='notification_owner_endpoint_once'::regclass
             AND indrelid='notification_obligations'::regclass AND indisvalid AND indisunique
           """).num_rows == 1, do: raise("missing unique notification endpoint ownership index")

    [[cursor]] = db.query!("SELECT cursor_id FROM notification_ownership_check").rows
    verify(db, cursor)
    db.query!("DROP TABLE notification_ownership_check")
  end

  defp verify(db, cursor) do
    {filter, args} = if cursor, do: {"WHERE id > $1", [cursor]}, else: {"", []}

    result =
      db.query!(
        """
        WITH page AS MATERIALIZED (
          SELECT id, obligation_id, message_version, destination, payload, projection,
            incident_id, condition_incident_id, monitoring_incident_id
          FROM occurrences #{filter} ORDER BY id LIMIT 500
        )
        SELECT (array_agg(o.id ORDER BY o.id DESC))[1], count(*), count(root.id),
          count(*) FILTER (WHERE o.message_version=1),
          bool_and(
            n.id IS NOT NULL AND o.message_version >= 1
            AND (o.message_version=1) = (o.id=o.obligation_id)
            AND (o.message_version=1) = (root.id IS NOT NULL)
            AND n.destination_identity IS NOT DISTINCT FROM mondek_recipient(o.destination,o.payload)
            AND n.recipient IS NOT DISTINCT FROM
              CASE WHEN o.projection IS NULL THEN 'default' ELSE o.projection->>'recipient' END
            AND n.owner_kind = CASE WHEN o.condition_incident_id IS NOT NULL THEN 'condition'
              WHEN o.monitoring_incident_id IS NOT NULL THEN 'monitoring' ELSE 'individual' END
            AND n.owner_id IS NOT DISTINCT FROM
              coalesce(o.condition_incident_id,o.monitoring_incident_id,o.incident_id)
          )
        FROM page o
        LEFT JOIN notification_obligations n ON n.id=o.obligation_id
        LEFT JOIN notification_obligations root ON root.id=o.id
        """,
        args,
        log: false
      )

    case result.rows do
      [[nil, 0, 0, 0, nil]] ->
        :ok

      [[last, messages, roots, roots, true]] ->
        db.query!(
          """
          UPDATE notification_ownership_check SET cursor_id=$1, messages=messages+$2, roots=roots+$3
          """,
          [last, messages, roots],
          log: false
        )

        verify(db, last)

      _ ->
        raise "notification endpoint ownership mismatch before admission"
    end
  end
end
